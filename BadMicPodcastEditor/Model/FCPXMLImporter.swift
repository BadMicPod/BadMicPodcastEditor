import Foundation

/// Imports an FCPXML (Final Cut Pro) edit into a project: media, cuts, connected clips, titles,
/// and compound or multicam clips flattened to what they show.
///
/// Times follow FCPXML: a child's `offset` is in its parent's local time, so a connected clip
/// lands at `parent.timeline + (child.offset - parent.start)`, applied at every level.
@MainActor
enum FCPXMLImporter {
    static var lastError: String?
    /// Names of media that couldn't be found. Their clips still land, as placeholders.
    static var missingFiles: [String] = []

    static func importProject(from url: URL, model: EditorModel) async -> Bool {
        lastError = nil
        missingFiles = []
        guard let xmlURL = documentURL(for: url) else {
            lastError = "Couldn't find an Info.fcpxml inside that folder."
            return false
        }
        guard let data = try? Data(contentsOf: xmlURL) else { lastError = "Couldn't read the file."; return false }
        let root: XMLElement
        do {
            let doc = try XMLDocument(data: data, options: [])
            guard let r = doc.rootElement(), r.name == "fcpxml" else {
                lastError = "This isn't an FCPXML file."
                return false
            }
            root = r
        } catch {
            lastError = "The XML couldn't be parsed: \(error.localizedDescription)"
            return false
        }
        guard let sequence = findSequence(in: root) else {
            lastError = "There's no sequence in this file."
            return false
        }

        let resources = Resources(root: root, base: xmlURL)
        let format = resources.formats[sequence.attr("format") ?? ""]
        let walker = Walker(resources: resources)
        let tcStart = sequence.time("tcStart") ?? 0
        walker.walk(sequence, pos: -tcStart, source: 0, lane: 0, window: (-.infinity, .infinity), mode: .both)

        var project = Project()
        project.width = max(1, format?.width ?? 1920)
        project.height = max(1, format?.height ?? 1080)
        project.fps = EditorModel.standardFPS(1 / (format?.frameDuration ?? 1.0 / 30))

        // Probe each referenced file once, so the project has real media (size, duration, audio).
        var missing: [String] = []
        var assetFor: [String: MediaAsset] = [:]
        var probed: [String: MediaAsset] = [:]
        for ref in walker.usedRefs {
            guard let info = resources.assets[ref] else { continue }
            let need = max(info.duration, walker.need[ref] ?? 0)
            guard let fileURL = info.url else {
                missing.append(info.name)
                continue
            }
            if let known = probed[fileURL.path] {
                assetFor[ref] = known
            } else if let asset = await model.media.importFile(fileURL) {
                probed[fileURL.path] = asset
                assetFor[ref] = asset
            } else {
                // A placeholder so the clip still lands even though the file is offline.
                let asset = MediaAsset(id: UUID(), path: fileURL.path, name: info.name,
                                       kind: info.hasVideo ? .video : .audio, duration: need,
                                       width: project.width, height: project.height, fps: project.fps,
                                       hasAudio: info.hasAudio)
                assetFor[ref] = asset
                if !missing.contains(fileURL.lastPathComponent) { missing.append(fileURL.lastPathComponent) }
            }
        }
        for ref in walker.unresolved where !missing.contains("reference \(ref)") {
            missing.append("reference \(ref)")
        }
        project.assets = Array(Dictionary(assetFor.values.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }).values)

        func videoTrack(_ index: Int) -> UUID {
            while project.videoTracks.count <= index { project.videoTracks.append(Track(kind: .video)) }
            return project.videoTracks[index].id
        }
        func audioTrack(_ index: Int) -> UUID {
            while project.audioTracks.count <= index { project.audioTracks.append(Track(kind: .audio)) }
            return project.audioTracks[index].id
        }
        // Lane 0 is the main storyline (V1/A1). Positive lanes are video tracks above it; their
        // sound goes on the audio track of the same number. Negative lanes are audio tracks below.
        let audioIndex = { (lane: Int) in abs(lane) }

        for leaf in walker.leaves {
            guard leaf.duration > 1e-6 else { continue }
            switch leaf.content {
            case .media(let ref):
                guard let asset = assetFor[ref] else { continue }
                if leaf.video {
                    var v = Clip(trackID: videoTrack(max(0, leaf.lane)), kind: .video, assetID: asset.id,
                                 start: leaf.start, duration: leaf.duration)
                    v.sourceStart = leaf.source
                    v.transitionIn = leaf.transition
                    if leaf.audio {
                        let link = UUID()
                        v.linkID = link
                        var a = Clip(trackID: audioTrack(audioIndex(leaf.lane)), kind: .audio, assetID: asset.id,
                                     start: leaf.start, duration: leaf.duration)
                        a.linkID = link
                        a.sourceStart = leaf.source
                        project.clips.append(v)
                        project.clips.append(a)
                    } else {
                        project.clips.append(v)
                    }
                } else if leaf.audio {
                    var a = Clip(trackID: audioTrack(audioIndex(leaf.lane)), kind: .audio, assetID: asset.id,
                                 start: leaf.start, duration: leaf.duration)
                    a.sourceStart = leaf.source
                    project.clips.append(a)
                }
            case .title(let text):
                var t = Clip(trackID: videoTrack(max(1, leaf.lane)), kind: .text, start: leaf.start, duration: leaf.duration)
                t.text.string = text.isEmpty ? "Title" : text
                project.clips.append(t)
            }
        }

        model.load(project, url: nil)
        model.markDirty()
        missingFiles = missing
        return true
    }

    /// The XML itself: a `.fcpxml` file, or the `Info.fcpxml` inside a `.fcpxmld` bundle.
    private static func documentURL(for url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        guard isDirectory.boolValue else { return url }
        let info = url.appendingPathComponent("Info.fcpxml")
        return FileManager.default.fileExists(atPath: info.path) ? info : nil
    }

    /// The first sequence in the library (not the ones inside compound media).
    private static func findSequence(in element: XMLElement) -> XMLElement? {
        for child in element.kids where child.name != "resources" && child.name != "media" {
            if child.name == "sequence" { return child }
            if let found = findSequence(in: child) { return found }
        }
        return nil
    }

    nonisolated fileprivate static func transitionKind(_ name: String) -> TransitionKind {
        let n = name.lowercased()
        if n.contains("dip") { return .dipToBlack }
        if n.contains("wipe") { return .wipe }
        if n.contains("slide") || n.contains("push") { return .slideLeft }
        if n.contains("zoom") { return .zoomIn }
        if n.contains("blur") { return .blur }
        if n.contains("spin") { return .spin }
        if n.contains("glitch") { return .glitch }
        return .dissolve
    }
}

// MARK: - Parsing helpers

/// FCPXML times are rationals in seconds, like "1001/60000s" or "5s".
private enum FCPTime {
    static func seconds(_ text: String?) -> Double? {
        guard var body = text?.trimmingCharacters(in: .whitespaces), body.hasSuffix("s") else { return nil }
        body.removeLast()
        if let slash = body.firstIndex(of: "/") {
            guard let a = Double(body[..<slash]), let b = Double(body[body.index(after: slash)...]), b != 0 else { return nil }
            return a / b
        }
        return Double(body)
    }
}

private extension XMLElement {
    var kids: [XMLElement] { children?.compactMap { $0 as? XMLElement } ?? [] }
    func attr(_ name: String) -> String? { attribute(forName: name)?.stringValue }
    func time(_ name: String) -> Double? { FCPTime.seconds(attr(name)) }
    var lane: Int { Int(attr("lane") ?? "") ?? 0 }
}

/// The formats, assets and media (compound and multicam) that clips refer to, by id.
private struct Resources {
    struct Format { var width: Int; var height: Int; var frameDuration: Double }
    struct Asset {
        var name: String
        var url: URL?
        var duration: Double
        var hasVideo: Bool
        var hasAudio: Bool
    }

    var formats: [String: Format] = [:]
    var assets: [String: Asset] = [:]
    var media: [String: XMLElement] = [:]

    init(root: XMLElement, base: URL) {
        for resources in root.kids where resources.name == "resources" {
            for item in resources.kids {
                guard let id = item.attr("id") else { continue }
                switch item.name ?? "" {
                case "format":
                    formats[id] = Format(width: Int(item.attr("width") ?? "") ?? 1920,
                                         height: Int(item.attr("height") ?? "") ?? 1080,
                                         frameDuration: item.time("frameDuration") ?? 1.0 / 30)
                case "asset":
                    assets[id] = Asset(name: item.attr("name") ?? "Media",
                                       url: Resources.mediaURL(for: item, base: base),
                                       duration: item.time("duration") ?? 0,
                                       hasVideo: item.attr("hasVideo") != "0",
                                       hasAudio: item.attr("hasAudio") == "1")
                case "media":
                    media[id] = item
                default:
                    break
                }
            }
        }
    }

    /// FCPXML 1.9+ puts the file in `<media-rep kind="original-media">`; older files use `src` on the asset.
    private static func mediaURL(for asset: XMLElement, base: URL) -> URL? {
        let reps = asset.kids.filter { $0.name == "media-rep" }
        let rep = reps.first { $0.attr("kind") == "original-media" } ?? reps.first
        guard let src = rep?.attr("src") ?? asset.attr("src") else { return nil }
        return URL(string: src, relativeTo: base)?.absoluteURL ?? URL(fileURLWithPath: src, relativeTo: base).absoluteURL
    }
}

/// Walks the spine and its connected clips, producing what is on the timeline.
private final class Walker {
    /// Which parts of a clip are wanted: a multicam angle may supply the picture and another the sound.
    struct Mode {
        var video = true
        var audio = true
        static let both = Mode()
        static let videoOnly = Mode(video: true, audio: false)
        static let audioOnly = Mode(video: false, audio: true)
    }

    struct Leaf {
        enum Content { case media(ref: String), title(String) }
        var content: Content
        var lane: Int
        var start: Double
        var duration: Double
        var source: Double
        var video: Bool
        var audio: Bool
        var transition: Transition?
    }

    let resources: Resources
    private(set) var leaves: [Leaf] = []
    /// Asset ids in the order they were first used.
    private(set) var usedRefs: [String] = []
    /// References that don't resolve to any asset or media.
    private(set) var unresolved: [String] = []
    /// How far into each asset the timeline reaches, so placeholders get a real length.
    private(set) var need: [String: Double] = [:]

    init(resources: Resources) { self.resources = resources }

    /// Walks the children of a container. `pos` and `source` are the container's timeline position and
    /// its start (source in) point; `window` is the timeline span the content is shown in.
    func walk(_ container: XMLElement, pos: Double, source: Double, lane: Int,
              window: (Double, Double), mode: Mode) {
        var pending: Transition?
        for child in container.kids {
            let kind = child.name ?? ""
            if kind == "spine" {
                walk(child, pos: pos, source: source, lane: lane, window: window, mode: mode)
                continue
            }
            if kind == "transition" {
                let name = child.attr("name") ?? ""
                pending = Transition(kind: FCPXMLImporter.transitionKind(name), duration: child.time("duration") ?? 0.5)
                continue
            }
            let offset = child.time("offset") ?? 0
            let duration = child.time("duration") ?? 0
            let start = child.time("start") ?? 0
            // The child's offset is in the container's local time.
            let p = pos + (offset - source)
            let childLane = lane + child.lane

            switch kind {
            case "asset-clip", "video", "audio":
                let ref = child.attr("ref") ?? ""
                // What the element shows at all: a <video> element is picture only, <audio> sound
                // only, and an asset-clip's srcEnable narrows either further — picture-only clips
                // keep their sound off the clip so it isn't played twice from its own lane.
                var m = mode
                if kind == "video" { m.audio = false }
                if kind == "audio" { m.video = false }
                switch child.attr("srcEnable") ?? "all" {
                case "video": m.audio = false
                case "audio": m.video = false
                case "none": m = Mode(video: false, audio: false)
                default: break
                }
                if resources.assets[ref] != nil {
                    addMedia(ref, pos: p, duration: duration, source: start, lane: childLane,
                             window: window, mode: m, transition: pending)
                } else {
                    unresolved.append(ref)
                }
                pending = nil
                walk(child, pos: p, source: start, lane: childLane, window: window, mode: m)

            case "clip", "sync-clip", "gap":
                pending = nil
                walk(child, pos: p, source: start, lane: childLane, window: window, mode: mode)

            case "title":
                let text = child.kids.first { $0.name == "text" }?.stringValue ?? ""
                if mode.video, let shown = visible(pos: p, duration: duration, source: start, window: window) {
                    leaves.append(Leaf(content: .title(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                                       lane: childLane, start: shown.start, duration: shown.duration,
                                       source: shown.source, video: true, audio: false, transition: nil))
                }
                pending = nil

            case "ref-clip":
                let ref = child.attr("ref") ?? ""
                let shownWindow = (max(window.0, p), min(window.1, p + duration))
                if let sequence = resources.media[ref]?.kids.first(where: { $0.name == "sequence" }) {
                    // Compound clip: its own timeline, shown from `start` for `duration`.
                    let tcStart = sequence.time("tcStart") ?? 0
                    walk(sequence, pos: p - tcStart, source: start, lane: childLane,
                         window: shownWindow, mode: mode)
                } else if resources.assets[ref] != nil {
                    addMedia(ref, pos: p, duration: duration, source: start, lane: childLane,
                             window: window, mode: mode, transition: pending)
                } else {
                    unresolved.append(ref)
                }
                pending = nil
                walk(child, pos: p, source: start, lane: childLane, window: window, mode: mode)

            case "mc-clip":
                let ref = child.attr("ref") ?? ""
                let shownWindow = (max(window.0, p), min(window.1, p + duration))
                if let multicam = resources.media[ref]?.kids.first(where: { $0.name == "multicam" }) {
                    walkMulticam(child, multicam: multicam, pos: p, start: start, lane: childLane, window: shownWindow)
                } else {
                    unresolved.append(ref)
                }
                pending = nil
                walk(child, pos: p, source: start, lane: childLane, window: window, mode: mode)

            default:
                break
            }
        }
    }

    /// A multicam clip becomes the angle its `mc-source` elements pick: the video angle for the
    /// picture and the audio angle for the sound. If they're the same angle, it's one clip. The
    /// clip's own `srcEnable` says which parts it takes at all — a picture-only mc-clip carries its
    /// sound on separate lanes, so nothing may be pulled back from the angle here.
    private func walkMulticam(_ clip: XMLElement, multicam: XMLElement, pos: Double, start: Double,
                              lane: Int, window: (Double, Double)) {
        let angles = multicam.kids.filter { $0.name == "mc-angle" }
        let sources = clip.kids.filter { $0.name == "mc-source" }
        func angle(_ id: String?) -> XMLElement? { angles.first { $0.attr("angleID") == id } }
        let clipEnable = clip.attr("srcEnable") ?? "all"
        var videoID = sources.first { ["all", "video"].contains($0.attr("srcEnable") ?? "all") }?.attr("angleID")
        var audioID = sources.first { ["all", "audio"].contains($0.attr("srcEnable") ?? "all") }?.attr("angleID")
        if clipEnable == "video" || clipEnable == "none" { audioID = nil }
        if clipEnable == "audio" || clipEnable == "none" { videoID = nil }
        if sources.isEmpty {
            // No picks of its own: the first angle supplies whatever the clip allows, as Final Cut does.
            if clipEnable != "audio" && clipEnable != "none" { videoID = videoID ?? angles.first?.attr("angleID") }
            if clipEnable != "video" && clipEnable != "none" { audioID = audioID ?? angles.first?.attr("angleID") }
        } else {
            // One side named and not the other: the named angle stands in for it, unless the clip
            // itself has that part turned off.
            if clipEnable != "audio" && clipEnable != "none" { videoID = videoID ?? audioID }
            if clipEnable != "video" && clipEnable != "none" { audioID = audioID ?? videoID }
        }
        let videoAngle = angle(videoID)
        let audioAngle = angle(audioID)

        if let videoAngle, videoAngle === audioAngle {
            walk(videoAngle, pos: pos, source: start, lane: lane, window: window, mode: .both)
        } else {
            if let videoAngle {
                walk(videoAngle, pos: pos, source: start, lane: lane, window: window, mode: .videoOnly)
            }
            if let audioAngle {
                walk(audioAngle, pos: pos, source: start, lane: lane, window: window, mode: .audioOnly)
            }
        }
    }

    private func addMedia(_ ref: String, pos: Double, duration: Double, source: Double, lane: Int,
                          window: (Double, Double), mode: Mode, transition: Transition?) {
        guard let info = resources.assets[ref] else { return }
        need[ref] = max(need[ref] ?? 0, source + duration)
        let video = mode.video && info.hasVideo
        let audio = mode.audio && (info.hasAudio || !info.hasVideo)
        guard video || audio, let shown = visible(pos: pos, duration: duration, source: source, window: window) else { return }
        if !usedRefs.contains(ref) { usedRefs.append(ref) }
        leaves.append(Leaf(content: .media(ref: ref), lane: lane, start: shown.start, duration: shown.duration,
                           source: shown.source, video: video, audio: audio, transition: transition))
    }

    /// The part of a clip that falls inside `window`, with its source start moved to match.
    private func visible(pos: Double, duration: Double, source: Double,
                         window: (Double, Double)) -> (start: Double, duration: Double, source: Double)? {
        let s = max(pos, window.0)
        let e = min(pos + duration, window.1)
        guard e - s > 1e-6 else { return nil }
        return (s, e - s, source + (s - pos))
    }
}
