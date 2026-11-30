import Accelerate
import AVFoundation
import Foundation

/// What audio sync found for one angle.
struct MulticamSyncResult: Equatable {
    /// Seconds to add to the common timeline to get this angle's media time:
    /// `mediaTime = commonTime + offset`.
    var offset: Double
    /// 0 (no idea) to 1 (certain).
    var confidence: Double
    /// False when the file has no audio track (or its audio couldn't be read).
    var hasAudio: Bool

    static let none = MulticamSyncResult(offset: 0, confidence: 0, hasAudio: false)
}

/// Finds how to line up a set of camera angles by matching their sound.
///
/// Two passes: a loudness envelope over the whole file (100 Hz) is cross-correlated with
/// vDSP's FFT to find the rough lag anywhere in the files, then the 8 kHz audio is
/// correlated in a ±50 ms window around that lag. Angle 0 is the reference unless it has
/// no audio, in which case the first angle that does is used.
enum MulticamSync {
    /// Sample rate kept for the fine pass.
    static let rate: Double = 8000
    /// Samples per envelope value (100 values a second).
    static let blockSize = 80
    /// How much of each file to listen to.
    static let maxSeconds: Double = 15 * 60
    /// Width of the fine search around the envelope's answer.
    static let searchSeconds: Double = 0.05
    /// Below this the UI should warn and suggest nudging.
    static let goodConfidence: Double = 0.35

    private struct Signal {
        var samples: [Float]
        var envelope: [Float]
    }

    // MARK: Public

    /// Returns per-angle offsets (seconds) relative to the common timeline. Angle 0 is
    /// always 0 when it has audio.
    static func offsets(for urls: [URL]) async -> [Double] {
        await results(for: urls).map(\.offset)
    }

    /// Like `offsets(for:)`, with a confidence and an audio-presence flag per angle.
    /// `progress` is called with 0...1 as each file is read and matched.
    static func results(for urls: [URL],
                        progress: (@Sendable (Double) -> Void)? = nil) async -> [MulticamSyncResult] {
        guard !urls.isEmpty else { return [] }
        var signals: [Signal] = []
        signals.reserveCapacity(urls.count)
        for (i, url) in urls.enumerated() {
            signals.append(await read(url))
            progress?(Double(i + 1) / Double(urls.count * 2))
        }

        var out = [MulticamSyncResult](repeating: .none, count: urls.count)
        guard let refIndex = signals.indices.first(where: { signals[$0].envelope.count >= 200 }) else {
            // Nobody has usable sound; everyone needs syncing by hand.
            return out
        }
        out[refIndex] = MulticamSyncResult(offset: 0, confidence: 1, hasAudio: true)
        let ref = signals[refIndex]

        for i in signals.indices where i != refIndex {
            guard signals[i].envelope.count >= 100 else { continue }
            guard let coarse = coarseLag(reference: ref.envelope, candidate: signals[i].envelope) else { continue }
            let lag = refine(reference: ref.samples, candidate: signals[i].samples,
                             around: coarse.lag * blockSize)
            let confidence = min(1, max(0, (coarse.score - 0.25) / 0.5))
            out[i] = MulticamSyncResult(offset: Double(lag) / rate,
                                        confidence: confidence,
                                        hasAudio: true)
            progress?(Double(urls.count + i + 1) / Double(urls.count * 2))
        }
        return out
    }

    // MARK: Timecode

    /// When a camera started recording, in seconds since its timecode clock's midnight, read from
    /// the file's timecode track. nil when the file has no timecode track.
    static func timecodeStart(_ url: URL, fps: Double) async -> Double? {
        guard fps > 0 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .timecode).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        // The first sample is the frame count at the start of the recording, big-endian.
        guard let sample = output.copyNextSampleBuffer(),
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
              let p = pointer, length >= 4 else { return nil }
        let frame = UInt32(bigEndian: UnsafeRawPointer(p).loadUnaligned(as: UInt32.self))
        return Double(frame) / fps
    }

    /// Offsets that line up cameras by their timecode starts, in the same convention as audio sync
    /// (`mediaTime = commonTime + offset`): angle 0 is the reference. nil unless every angle has a start.
    static func timecodeOffsets(starts: [Double?]) -> [Double]? {
        let known = starts.compactMap { $0 }
        guard known.count == starts.count, let reference = known.first else { return nil }
        return known.map { reference - $0 }
    }

    // MARK: Reading

    /// Reads mono 8 kHz float audio up to `maxSeconds` and builds its loudness envelope.
    private static func read(_ url: URL) async -> Signal {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            return Signal(samples: [], envelope: [])
        }
        guard let reader = try? AVAssetReader(asset: asset) else { return Signal(samples: [], envelope: []) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return Signal(samples: [], envelope: []) }
        reader.add(output)
        guard reader.startReading() else { return Signal(samples: [], envelope: []) }

        let maxSamples = Int(maxSeconds * rate)
        var collected: [Float] = []
        let duration = asset.duration.seconds
        let estimate = duration.isFinite ? Int(duration * rate) : maxSamples
        collected.reserveCapacity(max(0, min(maxSamples, estimate)))
        while collected.count < maxSamples {
            guard let sample = output.copyNextSampleBuffer() else { break }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                                     totalLengthOut: &length, dataPointerOut: &pointer)
            guard status == kCMBlockBufferNoErr, let p = pointer else { continue }
            let count = length / MemoryLayout<Float>.size
            p.withMemoryRebound(to: Float.self, capacity: count) { ptr in
                collected.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
            }
        }
        reader.cancelReading()
        if collected.count > maxSamples { collected.removeLast(collected.count - maxSamples) }
        return Signal(samples: collected, envelope: envelope(of: collected))
    }

    /// RMS loudness, one value per `blockSize` samples.
    private static func envelope(of samples: [Float]) -> [Float] {
        let blocks = samples.count / blockSize
        guard blocks > 0 else { return [] }
        var out = [Float](repeating: 0, count: blocks)
        samples.withUnsafeBufferPointer { p in
            for i in 0..<blocks {
                var sum: Float = 0
                vDSP_svesq(p.baseAddress! + i * blockSize, 1, &sum, vDSP_Length(blockSize))
                out[i] = sqrt(sum / Float(blockSize))
            }
        }
        return out
    }

    // MARK: Matching

    /// FFT cross-correlation of the two loudness envelopes over their whole length.
    /// Returns the lag in envelope samples (positive: candidate's sound is later) and a
    /// normalised score, 1 meaning the envelopes are identical.
    private static func coarseLag(reference: [Float], candidate: [Float]) -> (lag: Int, score: Double)? {
        var a = reference
        var b = candidate
        removeMeanAndNormalise(&a)
        removeMeanAndNormalise(&b)
        guard a.count > 50, b.count > 50 else { return nil }

        let n = nextPowerOfTwo(a.count + b.count)
        let log2n = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }

        guard let sa = spectrum(a, n: n, setup: setup, log2n: log2n),
              let sb = spectrum(b, n: n, setup: setup, log2n: log2n) else { return nil }

        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)
        for k in 1..<(n / 2) {
            // a * conj(b)
            real[k] = sa.real[k] * sb.real[k] + sa.imag[k] * sb.imag[k]
            imag[k] = sa.imag[k] * sb.real[k] - sa.real[k] * sb.imag[k]
        }
        // Bin 0 packs DC (real) and Nyquist (imag), which are each real, so multiply them separately.
        real[0] = sa.real[0] * sb.real[0]
        imag[0] = sa.imag[0] * sb.imag[0]

        var split = DSPSplitComplex(realp: &real, imagp: &imag)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
        var correlation = [Float](repeating: 0, count: n)
        correlation.withUnsafeMutableBufferPointer { p in
            p.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cp in
                vDSP_ztoc(&split, 1, cp, 2, vDSP_Length(n / 2))
            }
        }

        // vDSP's inverse real FFT is scaled; work out the factor from lag 0, whose value
        // we can compute directly, so the scores are real correlation coefficients.
        var dotZero: Float = 0
        a.withUnsafeBufferPointer { ap in
            b.withUnsafeBufferPointer { bp in
                vDSP_dotpr(ap.baseAddress!, 1, bp.baseAddress!, 1, &dotZero,
                           vDSP_Length(min(a.count, b.count)))
            }
        }
        let scale: Float = abs(correlation[0]) > 1e-9 ? dotZero / correlation[0] : 1

        // Only lags with a real overlap count, and at least ten seconds of it, so a
        // near-empty tail can't win by accident.
        // Index m in 0... (and n-k, stored as -k) is the FFT's correlation; the lag of
        // `candidate` behind the reference is -m.
        let minOverlap = max(50, Int(10 * rate / Double(blockSize)))
        // Any lag where the two files overlap, including one file starting long after the other.
        let maxLag = max(a.count, b.count) - 1
        guard maxLag > 0 else { return nil }
        // Each lag is scored as a Pearson correlation over its own overlap. Removing each overlap's
        // mean matters: the quiet parts of a recording are flat, and flat parts would otherwise
        // match each other perfectly.
        let (sumA, squaresA) = prefixSums(a)
        let (sumB, squaresB) = prefixSums(b)
        var bestLag = 0
        var bestScore = -Double.infinity
        for m in 0...maxLag {
            let overlap = min(a.count - m, b.count)
            guard overlap >= minOverlap else { continue }
            let value = overlapWeight(overlap) * pearson(dot: Double(correlation[m] * scale), count: overlap,
                                sumA: sumA[m + overlap] - sumA[m], squaresA: squaresA[m + overlap] - squaresA[m],
                                sumB: sumB[overlap], squaresB: squaresB[overlap])
            if value > bestScore {
                bestScore = value
                bestLag = -m
            }
        }
        for k in 1...maxLag {
            let overlap = min(a.count, b.count - k)
            guard overlap >= minOverlap else { continue }
            let value = overlapWeight(overlap) * pearson(dot: Double(correlation[n - k] * scale), count: overlap,
                                sumA: sumA[overlap], squaresA: squaresA[overlap],
                                sumB: sumB[k + overlap] - sumB[k], squaresB: squaresB[k + overlap] - squaresB[k])
            if value > bestScore {
                bestScore = value
                bestLag = k
            }
        }
        guard bestScore.isFinite else { return nil }
        return (bestLag, min(1, max(-1, bestScore)))
    }

    /// Re-correlates the 8 kHz audio in a narrow window around `approx`, so the answer is
    /// sample-accurate instead of as coarse as the envelope.
    private static func refine(reference: [Float], candidate: [Float], around approx: Int) -> Int {
        guard !reference.isEmpty, !candidate.isEmpty else { return 0 }
        let radius = Int(searchSeconds * rate) + blockSize
        let window = Int(30 * rate)
        var bestLag = approx
        var bestScore = -Double.infinity
        reference.withUnsafeBufferPointer { rp in
            candidate.withUnsafeBufferPointer { cp in
                for m in (approx - radius)...(approx + radius) {
                    var i0 = 0, j0 = 0, count = 0
                    if m >= 0 {
                        count = min(reference.count, candidate.count - m)
                        j0 = m
                    } else {
                        count = min(candidate.count, reference.count + m)
                        i0 = -m
                    }
                    guard count > Int(0.25 * rate) else { continue }
                    if count > window {
                        let shift = (count - window) / 2
                        i0 += shift
                        j0 += shift
                        count = window
                    }
                    guard i0 + count <= reference.count, j0 + count <= candidate.count else { continue }
                    var dot: Float = 0
                    var er: Float = 0
                    var ec: Float = 0
                    vDSP_dotpr(rp.baseAddress! + i0, 1, cp.baseAddress! + j0, 1, &dot, vDSP_Length(count))
                    vDSP_svesq(rp.baseAddress! + i0, 1, &er, vDSP_Length(count))
                    vDSP_svesq(cp.baseAddress! + j0, 1, &ec, vDSP_Length(count))
                    let denominator = sqrt(Double(er) * Double(ec))
                    guard denominator > 0 else { continue }
                    let score = Double(dot) / denominator
                    if score > bestScore {
                        bestScore = score
                        bestLag = m
                    }
                }
            }
        }
        // Stay inside the media: a negative source time isn't playable.
        return bestLag
    }

    // MARK: Helpers

    private static func removeMeanAndNormalise(_ x: inout [Float]) {
        guard !x.isEmpty else { return }
        var mean: Float = 0
        vDSP_meanv(x, 1, &mean, vDSP_Length(x.count))
        var negative = -mean
        vDSP_vsadd(x, 1, &negative, &x, 1, vDSP_Length(x.count))
        var energy: Float = 0
        vDSP_svesq(x, 1, &energy, vDSP_Length(x.count))
        let norm = sqrt(energy)
        guard norm > 0 else { return }
        var scale = 1 / norm
        vDSP_vsmul(x, 1, &scale, &x, 1, vDSP_Length(x.count))
    }

    private static func spectrum(_ x: [Float], n: Int, setup: FFTSetup,
                                 log2n: vDSP_Length) -> (real: [Float], imag: [Float])? {
        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)
        var padded = x
        padded.append(contentsOf: repeatElement(0, count: n - x.count))
        var split = DSPSplitComplex(realp: &real, imagp: &imag)
        padded.withUnsafeBufferPointer { p in
            p.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cp in
                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(n / 2))
            }
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        return (real, imag)
    }

    /// Running sums: `sum[i]` is the total of the first `i` samples, `squares[i]` of their squares.
    private static func prefixSums(_ x: [Float]) -> (sum: [Double], squares: [Double]) {
        var sum = [Double](repeating: 0, count: x.count + 1)
        var squares = [Double](repeating: 0, count: x.count + 1)
        for i in x.indices {
            let v = Double(x[i])
            sum[i + 1] = sum[i] + v
            squares[i + 1] = squares[i] + v * v
        }
        return (sum, squares)
    }

    /// A short overlap can match by chance (a couple of shared bursts), so it counts for less:
    /// full weight from 30 s of overlap, proportionally less below that.
    private static func overlapWeight(_ count: Int) -> Double {
        min(1, Double(count) * Double(blockSize) / rate / 30)
    }

    /// Pearson correlation of two windows of `count` samples, from their dot product and sums.
    /// Flat windows (no variation) score 0.
    private static func pearson(dot: Double, count: Int, sumA: Double, squaresA: Double,
                                sumB: Double, squaresB: Double) -> Double {
        let n = Double(count)
        let varianceA = squaresA - sumA * sumA / n
        let varianceB = squaresB - sumB * sumB / n
        guard varianceA > 1e-9, varianceB > 1e-9 else { return 0 }
        return (dot - sumA * sumB / n) / sqrt(varianceA * varianceB)
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var n = 1
        while n < value { n <<= 1 }
        return n
    }
}
