import AVFoundation
import Foundation

/// Headless feature checks: `BadMic Podcast Editor --test-imports <dir>`, `--test-multicam <dir>`
/// and `--test-export <dir>`.
@MainActor
enum FeatureTests {
    /// Set when the app was started to run checks, so nothing shows an alert or a window.
    nonisolated(unsafe) static var isHeadless = false

    nonisolated static func runIfRequested() {
        let args = CommandLine.arguments
        if args.contains(where: { $0.hasPrefix("--test-") || $0 == "--selftest" || $0 == "--bench" }) {
            isHeadless = true
        }
        if let i = args.firstIndex(of: "--test-imports"), args.count > i + 1 {
            let dir = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                let ok = await runImports(dir)
                exit(ok ? 0 : 1)
            }
            return
        }
        if let i = args.firstIndex(of: "--test-multicam"), args.count > i + 1 {
            let dir = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                let ok = await runMulticam(dir)
                exit(ok ? 0 : 1)
            }
            return
        }
        if let i = args.firstIndex(of: "--test-export"), args.count > i + 1 {
            let dir = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                let ok = await runExport(dir)
                exit(ok ? 0 : 1)
            }
            return
        }
    }

    // MARK: Imports

    static func runImports(_ dir: URL) async -> Bool {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok {
                print("PASS \(name)")
            } else {
                failures += 1
                print("FAIL \(name): \(detail())")
            }
        }

        // Media the fixtures point at, made once. Fixtures reach it through a relative path.
        let media = dir.appendingPathComponent("generated-fcpxml", isDirectory: true)
        let fixtures = dir.appendingPathComponent("fcpxml", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: media, withIntermediateDirectories: true)
        for name in ["cam-a.mov", "cam-b.mov"] where !fm.fileExists(atPath: media.appendingPathComponent(name).path) {
            let made = await writeSilentMovie(to: media.appendingPathComponent(name), seconds: 12)
            check("write \(name)", made, "AVAssetWriter failed")
        }
        let music = media.appendingPathComponent("music.wav")
        if !fm.fileExists(atPath: music.path) {
            do { try writeWAV(randomBursts(seconds: 30, seed: 5), to: music) } catch {
                check("write music.wav", false, "\(error)")
            }
        }

        func load(_ name: String) async -> Project? {
            let model = EditorModel()
            guard await FCPXMLImporter.importProject(from: fixtures.appendingPathComponent(name), model: model) else {
                print("FAIL \(name) import: \(FCPXMLImporter.lastError ?? "unknown error")")
                return nil
            }
            return model.project
        }
        func file(_ p: Project, _ c: Clip) -> String { p.asset(c.assetID)?.url.lastPathComponent ?? "" }
        func trackIndex(_ p: Project, _ c: Clip) -> Int? {
            p.videoTracks.firstIndex { $0.id == c.trackID } ?? p.audioTracks.firstIndex { $0.id == c.trackID }
        }
        func near(_ a: Double, _ b: Double, _ tolerance: Double = 0.01) -> Bool { abs(a - b) <= tolerance }

        // Primary storyline: timecode start is removed, the dissolve is kept, three cuts.
        if let p = await load("primary.fcpxml") {
            let v = p.clips.filter { $0.kind == .video }.sorted { $0.start < $1.start }
            check("primary: 30 fps", near(p.fps, 30), "\(p.fps)")
            check("primary: three cuts on V1", v.count == 3 && v.allSatisfy { trackIndex(p, $0) == 0 },
                  "\(v.count) clips")
            if v.count == 3 {
                check("primary: first cut at 0 from its in point",
                      near(v[0].start, 0) && near(v[0].duration, 3) && near(v[0].sourceStart, 0) && file(p, v[0]) == "cam-a.mov",
                      "start \(v[0].start) dur \(v[0].duration) src \(v[0].sourceStart)")
                check("primary: second cut sits at 3 with its in point",
                      near(v[1].start, 3) && near(v[1].duration, 4) && near(v[1].sourceStart, 1) && file(p, v[1]) == "cam-b.mov",
                      "start \(v[1].start) dur \(v[1].duration) src \(v[1].sourceStart)")
                check("primary: cross dissolve carried over",
                      v[1].transitionIn?.kind == .dissolve && near(v[1].transitionIn?.duration ?? 0, 1),
                      "\(String(describing: v[1].transitionIn))")
                check("primary: third cut at 7",
                      near(v[2].start, 7) && near(v[2].duration, 2) && near(v[2].sourceStart, 5),
                      "start \(v[2].start) dur \(v[2].duration) src \(v[2].sourceStart)")
            }
        }

        // Connected clips: a child's offset is in its parent's local time (parent starts at 2 s).
        if let p = await load("connected.fcpxml") {
            let video = p.clips.filter { $0.kind == .video }
            let broll = video.first { file(p, $0) == "cam-b.mov" && trackIndex(p, $0) == 1 }
            check("connected: B-roll on lane 1 (V2) at parent + (5 - 2) = 3",
                  broll.map { near($0.start, 3) && near($0.duration, 3) && near($0.sourceStart, 2) } == true,
                  broll.map { "start \($0.start) dur \($0.duration) src \($0.sourceStart)" } ?? "missing")
            let parent = video.first { file(p, $0) == "cam-a.mov" }
            check("connected: parent starts at 0 and trims from 2 s",
                  parent.map { near($0.start, 0) && near($0.duration, 8) && near($0.sourceStart, 2) && trackIndex(p, $0) == 0 } == true,
                  parent.map { "start \($0.start) dur \($0.duration) src \($0.sourceStart)" } ?? "missing")
            let tone = p.clips.first { $0.kind == .audio }
            check("connected: audio-only music lands as an audio clip on A2 (lane -1)",
                  tone.map { $0.kind == .audio && near($0.start, 0) && near($0.duration, 8) && trackIndex(p, $0) == 1 && file(p, $0) == "music.wav" } == true,
                  tone.map { "kind \($0.kind) start \($0.start) track \(trackIndex(p, $0) ?? -1)" } ?? "no audio clip")
            let title = p.clips.first { $0.kind == .text }
            check("connected: title at parent + (4 - 2) = 2, with its text",
                  title.map { near($0.start, 2) && near($0.duration, 2) && $0.text.string == "Lower third" && trackIndex(p, $0) == 2 } == true,
                  title.map { "start \($0.start) dur \($0.duration) text \($0.text.string)" } ?? "no title")
            let after = video.first { file(p, $0) == "cam-b.mov" && trackIndex(p, $0) == 0 }
            check("connected: spine clip after the parent starts at 8",
                  after.map { near($0.start, 8) && near($0.duration, 2) } == true,
                  after.map { "start \($0.start)" } ?? "missing")
        }

        // 59.94 fps: fractional frame durations stay exact.
        if let p = await load("fps5994.fcpxml") {
            check("59.94: project rate is 59.94", near(p.fps, 59.94, 0.01), "\(p.fps)")
            let c = p.clips.filter { $0.kind == .video }.sorted { $0.start < $1.start }
            let frame = 1 / 59.94
            check("59.94: two cuts, second starts at 1.001 s within a frame",
                  c.count == 2 && near(c[1].start, 1.001, frame / 2) && near(c[1].duration, 2.002, frame / 2)
                      && near(c[1].sourceStart, 1, frame / 2),
                  c.map { "start \($0.start) dur \($0.duration) src \($0.sourceStart)" }.joined(separator: ", "))
        }

        // Multicam: the clip becomes the angle its mc-source names (Cam B), starting at 1 s in the angle.
        if let p = await load("multicam.fcpxml") {
            let c = p.clips.filter { $0.kind == .video }
            check("multicam: one clip of the active angle (cam-b), not dropped",
                  c.count == 1 && file(p, c[0]) == "cam-b.mov" && trackIndex(p, c[0]) == 0,
                  c.map { file(p, $0) }.joined(separator: ", "))
            if let clip = c.first {
                check("multicam: starts at 0, 4 s long, source 1 s",
                      near(clip.start, 0) && near(clip.duration, 4) && near(clip.sourceStart, 1),
                      "start \(clip.start) dur \(clip.duration) src \(clip.sourceStart)")
            }
        }

        // Compound clip: its spine is inlined, cut to the 1–4 s the reference shows.
        if let p = await load("compound.fcpxml") {
            let c = p.clips.filter { $0.kind == .video }.sorted { $0.start < $1.start }
            check("compound: two inlined cuts", c.count == 2, "\(c.count) clips")
            if c.count == 2 {
                check("compound: first cut is cam-a, 1 s long, from 1 s",
                      near(c[0].start, 0) && near(c[0].duration, 1) && near(c[0].sourceStart, 1) && file(p, c[0]) == "cam-a.mov",
                      "start \(c[0].start) dur \(c[0].duration) src \(c[0].sourceStart) \(file(p, c[0]))")
                check("compound: second cut is cam-b from its start, 2 s long",
                      near(c[1].start, 1) && near(c[1].duration, 2) && near(c[1].sourceStart, 0) && file(p, c[1]) == "cam-b.mov",
                      "start \(c[1].start) dur \(c[1].duration) src \(c[1].sourceStart) \(file(p, c[1]))")
            }
        }

        // A missing file still lands as a placeholder, and is named once at the end.
        if let p = await load("missing.fcpxml") {
            let c = p.clips.filter { $0.kind == .video }
            check("missing: clip still lands", c.count == 1 && near(c[0].duration, 2), "\(c.count) clips")
            check("missing: the file is reported", FCPXMLImporter.missingFiles == ["not-there.mov"],
                  "\(FCPXMLImporter.missingFiles)")
        }
        return failures == 0
    }

    // MARK: Multicam

    static func runMulticam(_ dir: URL) async -> Bool {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok {
                print("PASS \(name)")
            } else {
                failures += 1
                print("FAIL \(name): \(detail())")
            }
        }

        let fm = FileManager.default
        let root = dir.appendingPathComponent("generated-multicam", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Fixtures are generated once and reused. They hold no absolute paths.
        let base = Self.burstSignal(seconds: 110, seed: 11, start: 2.0, spacing: 6.5)
        let ref = root.appendingPathComponent("ref-8k.wav")
        let plus2 = root.appendingPathComponent("late-2s.wav")
        let minus3 = root.appendingPathComponent("early-3s.wav")
        let plus95 = root.appendingPathComponent("late-95s.wav")
        let unrelated = root.appendingPathComponent("unrelated.wav")
        let noAudio = root.appendingPathComponent("no-audio.mov")
        let longRef = root.appendingPathComponent("long-ref-15min.wav")
        let lateAngle = root.appendingPathComponent("starts-at-10min.wav")

        let silence = { (seconds: Double) -> [Float] in
            [Float](repeating: 0, count: Int(seconds * MulticamSync.rate))
        }
        do {
            if !fm.fileExists(atPath: ref.path) {
                try Self.writeWAV(base, to: ref)
                try Self.writeWAV(silence(2) + base, to: plus2)
                try Self.writeWAV(Array(base.dropFirst(Int(3 * MulticamSync.rate))), to: minus3)
                try Self.writeWAV(silence(95) + base, to: plus95)
                try Self.writeWAV(Self.randomBursts(seconds: 110, seed: 99), to: unrelated)
            }
            if !fm.fileExists(atPath: longRef.path) {
                let long = Self.burstSignal(seconds: 900, seed: 23, start: 1.0, spacing: 7.1)
                try Self.writeWAV(long, to: longRef)
                // Starts 10 minutes into the reference: its first sample is the reference at 600 s.
                let from = Int(600 * MulticamSync.rate)
                try Self.writeWAV(Array(long[from..<(from + Int(120 * MulticamSync.rate))]), to: lateAngle)
            }
        } catch {
            check("write multicam fixtures", false, "\(error)")
            return false
        }
        if !fm.fileExists(atPath: noAudio.path) {
            let made = await Self.writeSilentMovie(to: noAudio, seconds: 2)
            check("write video-only fixture", made, "AVAssetWriter failed")
        }

        let urls = [ref, plus2, minus3, plus95, noAudio, unrelated]
        let started = Date()
        let results = await MulticamSync.results(for: urls)
        let elapsed = Date().timeIntervalSince(started)

        check("same number of results as angles", results.count == urls.count, "\(results.count)")
        guard results.count == urls.count else { return false }

        check("angle 0 is the reference at 0", results[0].hasAudio && abs(results[0].offset) < 0.005,
              "offset \(results[0].offset)")
        check("+2 s starts 2 s later in its file", abs(results[1].offset - 2) < 0.02,
              "got \(results[1].offset)")
        check("-3 s starts 3 s earlier in its file", abs(results[2].offset + 3) < 0.02,
              "got \(results[2].offset)")
        check("+95 s is found, not capped at 10 s", abs(results[3].offset - 95) < 0.05,
              "got \(results[3].offset)")
        check("missing audio is reported", !results[4].hasAudio, "hasAudio true")
        check("unrelated files get low confidence", results[5].confidence < 0.35,
              "confidence \(results[5].confidence)")
        check("matching files are confident", results[1].confidence >= MulticamSync.goodConfidence,
              "confidence \(results[1].confidence)")
        check("sync is quick", elapsed < 20, "took \(String(format: "%.1f", elapsed)) s")

        // Applying the offsets must actually put the sound in the same place: compare one burst.
        let off = results[1].offset
        if let a = try? Self.readWAV(ref), let b = try? Self.readWAV(plus2) {
            let i = Int(2.1 * MulticamSync.rate)
            let j = Int(Double(i) + off * MulticamSync.rate)
            let ok = j >= 0 && j < b.count && i < a.count && abs(Double(a[i]) - Double(b[j])) < 0.02
            check("offset lines the sound up", ok, "sample \(i) vs \(j)")
        } else {
            check("offset lines the sound up", false, "couldn't read back fixtures")
        }

        // An angle that starts 10 minutes into a 15-minute reference must be found.
        let late = await MulticamSync.results(for: [longRef, lateAngle])
        if late.count == 2 {
            check("angle starting 10 min in is found", abs(late[1].offset + 600) < 0.05,
                  "got \(late[1].offset)")
            check("late angle is confident", late[1].confidence >= MulticamSync.goodConfidence,
                  "confidence \(late[1].confidence)")
        } else {
            check("angle starting 10 min in is found", false, "no results")
        }

        // Timecode: a camera that started 2.5 s after angle 0 has offset -2.5, and one that started
        // 2 s before has +2. Any camera without timecode disables timecode sync.
        let tc = MulticamSync.timecodeOffsets(starts: [10, 12.5, 8])
        check("timecode offsets follow the camera start times",
              tc.map { abs($0[0]) < 1e-9 && abs($0[1] + 2.5) < 1e-9 && abs($0[2] - 2) < 1e-9 } == true,
              "\(String(describing: tc))")
        check("timecode sync needs every angle", MulticamSync.timecodeOffsets(starts: [10, nil]) == nil)

        // Angle management on a group of three: angle 3 starts 3 s before the reference and is shorter.
        if let m = makeGroupModel(offsets: [0, 0, -3], durations: [100, 100, 60]) {
            let (model, group) = m
            model.switchMulticamAngle(at: 10, to: 2, scope: .videoOnly)
            let shown = model.project.clips.first { $0.kind == .video && $0.multicamAngle == 2 }
            check("angles: a switch to the third angle reads its media at the right time",
                  shown.map { abs($0.start - 10) < 1e-6 && abs($0.sourceStart - 7) < 1e-6 } == true,
                  "\(String(describing: shown))")

            let thirdID = group.angleAssetIDs[2]
            model.moveMulticamAngle(groupID: group.id, from: 2, to: 1)
            let moved = model.project.multicamGroup(group.id)
            check("reorder: the segment follows its camera to its new number",
                  model.project.clips.contains { $0.kind == .video && $0.multicamAngle == 1 && $0.assetID == thirdID }
                      && moved?.syncOffsets == [0, -3, 0],
                  "offsets \(moved?.syncOffsets ?? [])")

            let fell = model.removeMulticamAngle(groupID: group.id, angle: 1)
            check("remove: the segments that showed it fall back to the reference",
                  fell == 1 && model.project.clips.contains { $0.kind == .video && $0.multicamAngle == 0 && $0.start >= 10 - 1e-6 && $0.start < 63 },
                  "fell back: \(String(describing: fell))")
            check("remove: the group keeps its other angles", model.project.multicamGroup(group.id)?.angleAssetIDs.count == 2)
            check("remove: the reference angle can't be removed", model.removeMulticamAngle(groupID: group.id, angle: 0) == nil)
        } else {
            check("angles: group built", false)
        }

        // Master audio: camera 2's sound runs under the clip on A2, clipped to the 60 s it has, never linked
        // to the picture, and a switch leaves it alone. Turning it off takes it away again.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60]) {
            let (model, group) = m
            model.setMulticamMasterAudio(groupID: group.id, angle: 1, on: true)
            let masters = model.project.clips.filter { $0.kind == .audio && $0.multicamAngle == 1 && $0.linkID == nil }
            check("master audio: covers only the camera's own footage",
                  masters.count == 1 && abs(masters[0].start) < 1e-6 && abs(masters[0].duration - 60) < 1e-6
                      && abs(masters[0].sourceStart) < 1e-6,
                  masters.map { "start \($0.start) dur \($0.duration)" }.joined(separator: ", "))
            check("master audio: on its own audio track",
                  masters.first.map { model.project.audioTracks.indices.contains(1) && $0.trackID == model.project.audioTracks[1].id } == true)
            check("master audio: the picture's own sound is gone",
                  !model.project.clips.contains { $0.kind == .audio && $0.linkID != nil })
            model.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let after = model.project.clips.filter { $0.kind == .audio && $0.multicamAngle == 1 && $0.linkID == nil }
            check("master audio: a switch never cuts it",
                  after.count == 1 && abs(after[0].start) < 1e-6 && abs(after[0].duration - 60) < 1e-6,
                  after.map { "start \($0.start) dur \($0.duration)" }.joined(separator: ", "))
            model.setMulticamMasterAudio(groupID: group.id, angle: 1, on: false)
            check("master audio: turning it off removes it",
                  !model.project.clips.contains { $0.kind == .audio && $0.multicamAngle == 1 && $0.linkID == nil })
        }

        // Every angle's sound on the timeline. Picture and audible sound are chosen separately by scope.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            let sounds = model.project.clips.filter { $0.kind == .audio }
            check("all sound: every camera's sound is on the timeline",
                  sounds.count == 2 && Set(sounds.compactMap(\.multicamAngle)) == [0, 1]
                      && !model.project.clips.contains { $0.kind == .audio && $0.linkID != nil },
                  "\(sounds.count) sound clips")
            check("all sound: the first camera is audible to start", model.activeAudioAngle(groupID: group.id, at: 5) == 0)

            model.switchMulticamAngle(at: 10, to: 1, scope: .videoOnly)
            check("video only: the audible sound stays where it was",
                  model.activeAudioAngle(groupID: group.id, at: 20) == 0 && model.project.clips.filter { $0.kind == .audio }.count == 2)
            model.undo()

            model.switchMulticamAngle(at: 10, to: 1, scope: .audioOnly)
            check("audio only: the picture stays on its camera",
                  model.project.clips.filter { $0.kind == .video }.count == 1
                      && model.project.clips.first { $0.kind == .video }?.multicamAngle == 0)
            check("audio only: camera 2's sound is audible from 10 to 60",
                  model.activeAudioAngle(groupID: group.id, at: 20) == 1 && model.activeAudioAngle(groupID: group.id, at: 5) == 0)
            check("audio only: camera 1's sound is back after 60",
                  model.activeAudioAngle(groupID: group.id, at: 70) == 0)
            model.undo()

            model.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let picture = model.project.clips.first { $0.kind == .video && $0.start >= 10 - 1e-6 && $0.start < 60 }
            check("video + audio: picture and sound both change",
                  picture?.multicamAngle == 1 && model.activeAudioAngle(groupID: group.id, at: 20) == 1)

            model.collapseMulticam(groupID: group.id)
            let kept = model.project.clips.filter { $0.kind == .audio }
            check("collapse: only the audible sound is kept",
                  kept.count == 3 && kept.allSatisfy { MulticamAudio.isAudible($0) } && kept.allSatisfy { $0.multicamGroupID == nil },
                  "\(kept.count) sound clips")
        }

        // Edit list: read from the clips, kept with the project, and made for projects saved without it.
        func editSummary(_ model: EditorModel, _ id: UUID) -> [String] {
            (model.project.multicamGroup(id)?.edits ?? []).map { "\($0.start)+\($0.duration) v\($0.videoAngle) a\($0.audioAngles)" }
        }
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            check("edits: one edit before any switch", editSummary(model, group.id) == ["0.0+100.0 v0 a[0]"],
                  "\(editSummary(model, group.id))")
            model.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let expected = ["0.0+10.0 v0 a[0]", "10.0+50.0 v1 a[1]", "60.0+40.0 v0 a[0]"]
            check("edits: a switch makes three edits, sound follows", editSummary(model, group.id) == expected,
                  "\(editSummary(model, group.id))")
            model.undo()
            check("edits: undo restores the edit list", editSummary(model, group.id) == ["0.0+100.0 v0 a[0]"])
            model.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let before = editSummary(model, group.id)
            // Moving the whole multicam clip five seconds later on the timeline must not touch its angle edits.
            model.mutate { p in
                for i in p.clips.indices where p.clips[i].multicamGroupID == group.id { p.clips[i].start += 5 }
            }
            check("edits: moving the clip on the timeline leaves the angle edits alone",
                  editSummary(model, group.id) == before && before == ["0.0+10.0 v0 a[0]", "10.0+50.0 v1 a[1]", "60.0+40.0 v0 a[0]"],
                  "\(editSummary(model, group.id))")
            // The list drives the clips: changing it changes what shows.
            model.mutate { p in p.setEdits(groupID: group.id, from: 20, to: 30, videoAngle: 0, audioAngles: nil) }
            let shownAt25 = model.project.clips.first { $0.kind == .video && $0.start <= 25 && $0.end > 25 }
            check("list drives clips: an edit made in the list shows on the timeline",
                  shownAt25?.multicamAngle == 0 && editSummary(model, group.id).contains("20.0+10.0 v0 a[1]"),
                  "\(String(describing: shownAt25?.multicamAngle)) \(editSummary(model, group.id))")
            // A blade inside the multicam clip is a through edit: two windows, the same list.
            let beforeBlade = editSummary(model, group.id)
            if let pictureAt40 = model.project.clips.first(where: { $0.kind == .video && $0.start <= 40 && $0.end > 40 }) {
                model.split(clip: pictureAt40.id, at: 40)
            }
            let around40 = model.project.clips.filter { $0.kind == .video && $0.start < 40 + 1e-6 && $0.end > 40 - 1e-6 }
            check("through edit: a blade keeps the angle edits and both sides show the same angle",
                  editSummary(model, group.id) == beforeBlade && around40.count == 2
                      && Set(around40.compactMap(\.multicamAngle)).count == 1,
                  "\(around40.count) pieces, list \(editSummary(model, group.id))")
            let encoder = JSONEncoder()
            if let data = try? encoder.encode(model.project),
               let back = try? JSONDecoder().decode(Project.self, from: data) {
                check("edits: survive saving and opening",
                      back.multicamGroup(group.id)?.edits == model.project.multicamGroup(group.id)?.edits)
                // An old project has no edit list: strip it from the saved file, open it, and it gets one.
                if var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   var groups = json["multicamGroups"] as? [[String: Any]] {
                    for i in groups.indices { groups[i].removeValue(forKey: "edits") }
                    json["multicamGroups"] = groups
                    if let old = try? JSONSerialization.data(withJSONObject: json),
                       var opened = try? JSONDecoder().decode(Project.self, from: old) {
                        check("old projects open without an edit list", opened.multicamGroup(group.id)?.edits == nil)
                        opened.refreshMulticamEdits()
                        check("old projects get their edit list when opened",
                              !(opened.multicamGroup(group.id)?.edits ?? []).isEmpty
                                  && opened.multicamGroup(group.id)?.edits == model.project.multicamGroup(group.id)?.edits,
                              "\(editSummary(model, group.id)) vs \(String(describing: opened.multicamGroup(group.id)?.edits))")
                    } else {
                        check("old projects open without an edit list", false, "couldn't read the stripped file")
                    }
                } else {
                    check("old projects open without an edit list", false, "couldn't edit the saved file")
                }
            } else {
                check("edits: survive saving and opening", false, "couldn't encode the project")
            }
        }

        // Through edits: a cut inside a multicam clip where both sides continue. Dotted, rolled as one, rejoined by Delete.
        func videoPieces(_ model: EditorModel) -> [Clip] {
            model.project.clips.filter { $0.kind == .video }.sorted { $0.start < $1.start }
        }
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            check("through edits: none before a cut", model.project.multicamThroughEdits().isEmpty)
            model.seek(to: 40)
            model.splitAtPlayhead()
            let cuts = model.project.multicamThroughEdits()
            check("through edits: a blade is one through edit at 40",
                  cuts.count == 1 && abs((cuts.first?.time ?? -1) - 40) < 1e-6, "\(cuts.map(\.time))")

            // Roll: the cut moves, and both sides keep their footage.
            let rolled = model.rollThroughEdit(groupID: group.id, at: 40, by: 5)
            let rollPieces = videoPieces(model)
            check("roll: the cut moves to 45 and the footage stays continuous",
                  rolled && rollPieces.count == 2 && abs(rollPieces[0].end - 45) < 1e-6
                      && abs(rollPieces[1].start - 45) < 1e-6 && abs(rollPieces[1].sourceStart - 45) < 1e-6
                      && abs(rollPieces[1].duration - 55) < 1e-6 && abs(rollPieces[0].sourceStart) < 1e-6,
                  rollPieces.map { "[\($0.start)+\($0.duration) src \($0.sourceStart)]" }.joined(separator: " "))
            check("roll: a side can't go below a frame", !model.rollThroughEdit(groupID: group.id, at: 45, by: -200))
            model.undo()
            check("roll: undo puts the cut back at 40", videoPieces(model).first.map { abs($0.end - 40) < 1e-6 } == true)

            // Delete: the two sides rejoin into one piece.
            check("rejoin: Delete takes the cut out", model.rejoinThroughEdit(groupID: group.id, at: 40))
            check("rejoin: one piece covers the whole clip again",
                  videoPieces(model).count == 1 && abs((videoPieces(model).first?.duration ?? 0) - 100) < 1e-6,
                  "\(videoPieces(model).count) pieces")
            check("rejoin: no through edit is left", model.project.multicamThroughEdits().isEmpty)
        }
        // Roll preview: the cut follows the drag, and letting go records one undo step at the last position.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            model.seek(to: 40)
            model.splitAtPlayhead()
            model.previewRollThroughEdit(groupID: group.id, at: 40, by: 3)
            model.previewRollThroughEdit(groupID: group.id, at: 40, by: 7)
            check("roll preview: the cut follows the drag without recording",
                  videoPieces(model).first.map { abs($0.end - 47) < 1e-6 } == true)
            model.endRollThroughEdit(groupID: group.id, at: 40, by: 7)
            check("roll: letting go keeps the last position", videoPieces(model).first.map { abs($0.end - 47) < 1e-6 } == true)
            model.undo()
            check("roll: one undo goes back to before the roll", videoPieces(model).first.map { abs($0.end - 40) < 1e-6 } == true,
                  "\(videoPieces(model).map { $0.end })")
        }

        // Active angles on several selected clips at once: video and sound, each over its own stretch.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            model.seek(to: 40)
            model.splitAtPlayhead()
            let both = Set(videoPieces(model).map(\.id))
            model.setActiveAngle(clipIDs: both, video: 1)
            check("active video angle: applies to every selected clip",
                  videoPieces(model).allSatisfy { $0.multicamAngle == 1 } && videoPieces(model).count >= 1,
                  "\(videoPieces(model).map { $0.multicamAngle ?? -1 })")
            // The video change gives the pieces new ids, so the audio change takes them again.
            model.setActiveAngle(clipIDs: Set(videoPieces(model).map(\.id)), audio: 1)
            check("active audio angle: sound follows at every point",
                  model.activeAudioAngle(groupID: group.id, at: 20) == 1 && model.activeAudioAngle(groupID: group.id, at: 50) == 1)
            model.undo()
            check("active angles: one undo takes the sound change back", model.activeAudioAngle(groupID: group.id, at: 50) == 0,
                  "sound at 50 is \(String(describing: model.activeAudioAngle(groupID: group.id, at: 50)))")
        }

        // Option-Command-click: an angle's sound is added to or removed from the clip, so several play at once.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            model.toggleActiveSound(clipIDs: Set(videoPieces(model).map(\.id)), angle: 1)
            let edits = model.project.multicamGroup(group.id)?.edits ?? []
            check("sound toggle: adds a second microphone", edits.allSatisfy { $0.audioAngles == [0, 1] }, "\(editSummary(model, group.id))")
            let playing = model.project.clips.filter { $0.kind == .audio && MulticamAudio.isAudible($0) && $0.start <= 5 && $0.end > 5 }
            check("sound toggle: both sounds are audible at once", playing.count == 2, "\(playing.count) audible")
            model.toggleActiveSound(clipIDs: Set(videoPieces(model).map(\.id)), angle: 0)
            check("sound toggle: a second click removes it again",
                  (model.project.multicamGroup(group.id)?.edits ?? []).allSatisfy { $0.audioAngles == [1] })
        }

        // Labels: a multicam picture reads "V: <picture> | A: <sound>", and follows the sound when it changes.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            let first = videoPieces(model).first
            check("labels: picture and sound names", first.flatMap { model.project.multicamLabel(for: $0) } == "V: Angle 1 | A: Angle 1",
                  "\(first.flatMap { model.project.multicamLabel(for: $0) } ?? "nil")")
            model.setActiveAngle(clipIDs: Set(videoPieces(model).map(\.id)), audio: 1)
            let relabelled = videoPieces(model).first.flatMap { model.project.multicamLabel(for: $0) }
            check("labels: the sound name follows the sound", relabelled == "V: Angle 1 | A: Angle 2", "\(relabelled ?? "nil")")
            model.toggleActiveSound(clipIDs: Set(videoPieces(model).map(\.id)), angle: 0)
            let both = videoPieces(model).first.flatMap { model.project.multicamLabel(for: $0) }
            check("labels: two sounds are both named", both == "V: Angle 1 | A: Angle 1, Angle 2", "\(both ?? "nil")")
            _ = group
        }

        // Angle banks: the viewer shows 2, 4, 9 or 16 angles at a time, number keys mean "angle N of
        // the bank on show", and Option-Shift-;/ ' page through the banks, as in Final Cut.
        do {
            var p = Project()
            p.assets = (0..<20).map { i in
                MediaAsset(id: UUID(), path: "/nonexistent/cam\(i).mov", name: "Cam \(i + 1)",
                           kind: .video, duration: 100, width: 1920, height: 1080, fps: 30, hasAudio: true)
            }
            p.multicamGroups = [MulticamGroup(name: "Banked", angleAssetIDs: p.assets.map(\.id))]
            let m = EditorModel()
            m.load(p, url: nil)
            let g = m.project.multicamGroups![0]
            check("banks: 20 angles show 16 at a time by default", m.project.angleBankSize(of: g) == 16)
            check("banks: 20 angles lay out in two banks", m.project.angleBankCount(of: g) == 2)
            check("banks: the second bank holds the last four angles",
                  Array(m.project.angleBankRanges(of: g).last ?? 0..<0) == [16, 17, 18, 19],
                  "\(m.project.angleBankRanges(of: g))")
            m.setAngleBankSize(4, groupID: g.id)
            let g4 = m.project.multicamGroups![0]
            check("banks: four per bank gives five banks", m.project.angleBankCount(of: g4) == 5)
            m.setAngleBankSize(5, groupID: g4.id)
            check("banks: a size outside 2, 4, 9, 16 is refused", m.project.angleBankSize(of: g4) == 4)
            if let data = try? JSONEncoder().encode(m.project), let back = try? JSONDecoder().decode(Project.self, from: data) {
                check("banks: the setting is saved with the project", back.multicamGroups?.first?.angleBankSize == 4)
            } else {
                check("banks: the setting is saved with the project", false, "the project didn't round-trip")
            }
            m.showAngleBank(2, of: g4)
            check("banks: number key 3 on bank 3 is angle 11", m.bankAngle(forNumber: 3, in: g4) == 10,
                  "\(String(describing: m.bankAngle(forNumber: 3, in: g4)))")
            check("banks: key 5 does nothing in a bank of four", m.bankAngle(forNumber: 5, in: g4) == nil)
            m.nextAngleBank(of: g4)
            m.nextAngleBank(of: g4)
            m.nextAngleBank(of: g4)
            check("banks: the next bank stops at the last", m.shownAngleBank(of: g4) == 4)
            for _ in 0..<5 { m.previousAngleBank(of: g4) }
            check("banks: the previous bank stops at the first", m.shownAngleBank(of: g4) == 0)
            m.angleBank = 99
            check("banks: a bank past the end shows the last", m.shownAngleBank(of: g4) == 4)
            m.setAngleBankSize(9, groupID: g4.id)
            let g9 = m.project.multicamGroups![0]
            check("banks: a smaller bank count clamps the bank on show", m.shownAngleBank(of: g9) == 2)
            m.showAngleBank(2, of: g9)
            check("banks: the last bank starts at angle 18", m.bankAngle(forNumber: 1, in: g9) == 18)
            check("banks: a key past the last angle does nothing", m.bankAngle(forNumber: 3, in: g9) == nil)
            // Small groups: the default size holds every angle, so a normal shoot is one bank.
            let q = Project()
            var held = true
            for (n, want) in [(1, 2), (2, 2), (3, 4), (4, 4), (5, 9), (9, 9), (10, 16), (16, 16), (17, 16)] {
                let gg = MulticamGroup(name: "g", angleAssetIDs: (0..<n).map { _ in UUID() })
                held = held && q.angleBankSize(of: gg) == want && q.angleBankCount(of: gg) == (n + want - 1) / want
            }
            check("banks: the default bank size holds every angle", held)
            check("banks: Option-Shift-; is the previous bank",
                  ShortcutAction.bankPrevious.defaults.contains(KeyCombo(":", shift: true, option: true)))
            check("banks: Option-Shift-' is the next bank",
                  ShortcutAction.bankNext.defaults.contains(KeyCombo("\"", shift: true, option: true)))
        }

        // A switch shows the new angle's own look: corrections and volume stay with the angle they were
        // made on, and switching back brings them back.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            model.mutate { p in
                if let i = p.clips.firstIndex(where: { $0.multicamGroupID == group.id && $0.kind == .video }) {
                    var g = ColorGrade()
                    g.exposure = 0.4
                    p.clips[i].grade = g
                    p.clips[i].gainDB = -6
                }
            }
            model.seek(to: 20)
            model.switchMulticamAngle(at: 20, to: 1, scope: .videoAndAudio)
            let onOne = videoPieces(model).first { $0.multicamAngle == 1 && $0.start <= 20 && $0.end > 20 }
            check("angle look: the new angle shows its own untouched look",
                  onOne?.grade == nil && onOne?.gainDB == 0,
                  "grade \(String(describing: onOne?.grade)) gain \(onOne?.gainDB ?? -999)")
            // From inside the switched piece: at an edit edge the clip under the playhead is either side.
            model.seek(to: 30)
            model.switchMulticamAngle(at: 30, to: 0, scope: .videoAndAudio)
            let back = videoPieces(model).first { $0.multicamAngle == 0 && $0.start <= 30 && $0.end > 30 }
            check("angle look: switching back brings the corrections back",
                  back?.grade?.exposure == 0.4 && back?.gainDB == -6,
                  "grade \(String(describing: back?.grade)) gain \(back?.gainDB ?? -999)")
        }

        // A switch keeps what the timeline already holds: markers, the cuts made, other clips, and retiming.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            model.seek(to: 40)
            model.splitAtPlayhead()
            model.addMarker()
            model.mutate { p in
                // A clip connected beside the multicam clip, on its own track.
                p.videoTracks.append(Track(kind: .video))
                let track = p.videoTracks[p.videoTracks.count - 1].id
                p.clips.append(Clip(trackID: track, kind: .video, assetID: p.assets.first?.id, start: 50, duration: 5))
                for i in p.clips.indices where p.clips[i].multicamGroupID == group.id && p.clips[i].kind == .video {
                    p.clips[i].speed = 2
                }
            }
            model.seek(to: 20)
            model.switchMulticamAngle(at: 20, to: 1, scope: .videoAndAudio)
            check("a switch keeps the marker",
                  model.project.markerList.contains { abs($0.time - 40) < 1.0 / model.project.fps },
                  "\(model.project.markerList.map(\.time))")
            check("a switch keeps the cut already made",
                  model.project.multicamThroughEdits().contains { abs($0.time - 40) < 1e-6 },
                  "\(model.project.multicamThroughEdits().map(\.time))")
            check("a switch keeps a clip connected beside it",
                  model.project.clips.contains { $0.start == 50 && $0.duration == 5 && $0.multicamGroupID == nil })
            let multicamPieces = videoPieces(model).filter { $0.multicamGroupID != nil }
            check("a switch keeps retiming", multicamPieces.allSatisfy { $0.speed == 2 },
                  "\(multicamPieces.map { ($0.start, $0.speed) })")
        }

        // Delete with a cut selected rejoins it (the click and drag on the timeline select and roll it).
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            model.seek(to: 40)
            model.splitAtPlayhead()
            model.selection = []
            model.selectedCut = model.project.multicamThroughEdits().first
            model.deleteSelection()
            check("delete: a selected through edit is rejoined", videoPieces(model).count == 1
                  && model.project.multicamThroughEdits().isEmpty && model.selectedCut == nil,
                  "\(videoPieces(model).count) pieces")
            _ = group
        }

        // An angle change is a cut too: rolling it moves the change in the list, and rejoining it takes the change out.
        if let m = makeGroupModel(offsets: [0, 0], durations: [100, 60], allAngleAudio: true) {
            let (model, group) = m
            model.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let angleCut = model.project.multicamThroughEdits()
            check("through edits: an angle change is a through edit", angleCut.count == 2, "\(angleCut.map(\.time))")
            check("roll: an angle change rolls with the list",
                  model.rollThroughEdit(groupID: group.id, at: 10, by: 2)
                      && videoPieces(model).contains { $0.multicamAngle == 1 && abs($0.start - 12) < 1e-6 && abs($0.sourceStart - 12) < 1e-6 }
                      && (model.project.multicamGroup(group.id)?.edits ?? []).contains { abs($0.start - 12) < 1e-6 && $0.videoAngle == 1 })
            check("rejoin: an angle change can be taken out",
                  model.rejoinThroughEdit(groupID: group.id, at: 12) && videoPieces(model).count == 1
                      && videoPieces(model).allSatisfy { $0.multicamAngle == 0 },
                  "\(videoPieces(model).map { "[\($0.start)+\($0.duration) a\($0.multicamAngle ?? -1)]" })")
        }

        // Collapse: segments keep their footage and timing as normal clips; the group goes.
        if let m = makeGroupModel(offsets: [0, 0]) {
            m.0.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let before = m.0.project.clips.map { ($0.start, $0.duration, $0.sourceStart, $0.assetID) }
            m.0.collapseMulticam(groupID: m.1.id)
            let clips = m.0.project.clips
            check("collapse: segments become normal clips",
                  !clips.isEmpty && clips.allSatisfy { $0.multicamGroupID == nil && $0.multicamAngle == nil },
                  "\(clips.count) clips")
            check("collapse: footage and timing are kept",
                  clips.map { ($0.start, $0.duration, $0.sourceStart, $0.assetID) }.elementsEqual(before) { a, b in
                      abs(a.0 - b.0) < 1e-9 && abs(a.1 - b.1) < 1e-9 && abs(a.2 - b.2) < 1e-9 && a.3 == b.3 })
            check("collapse: the group is removed", m.0.project.multicamGroups?.isEmpty ?? true)
        }

        checkMulticamPlacement(check)
        return failures == 0
    }

    /// Placement, switching and nudging on a model built from two angles with known offsets.
    /// Angle 0 is 100 s; angle 1 is 60 s. Times are common-timeline seconds from the clip start.
    static func checkMulticamPlacement(_ check: (String, Bool, @autoclosure () -> String) -> Void) {
        // Angle 1 is 5 s behind angle 0 in the common timeline (its media is 5 s early).
        if let m = makeGroupModel(offsets: [0, -5]) {
            let (model, group) = m
            let videos = model.project.clips.filter { $0.kind == .video }
            let audios = model.project.clips.filter { $0.kind == .audio }
            check("placement: clip follows angle 0's length",
                  videos.count == 1 && abs((videos.first?.duration ?? 0) - 100) < 0.05
                      && abs(videos.first?.sourceStart ?? -1) < 1e-6,
                  "\(videos.count) video, duration \(videos.first?.duration ?? -1), source \(videos.first?.sourceStart ?? -1)")
            check("placement: audio is tagged with its multicam group",
                  audios.count == 1 && audios[0].multicamGroupID == group.id && audios[0].multicamAngle == 0,
                  "audio tags \(audios.first?.multicamGroupID != nil) \(audios.first?.multicamAngle ?? -1)")
            check("placement: playhead lookup finds the picture, not the sound",
                  model.multicamClipAtPlayhead?.kind == .video,
                  "found \(String(describing: model.multicamClipAtPlayhead?.kind))")

            model.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let video = model.project.clips.filter { $0.kind == .video }.sorted { $0.start < $1.start }
            check("switch: the past keeps angle 0",
                  video.count == 3 && video[0].multicamAngle == 0 && abs(video[0].end - 10) < 1e-6
                      && abs(video[0].sourceStart) < 1e-6,
                  "\(video.count) video clips")
            // Angle 1 media time = common time + offset: 10 - 5 = 5.
            check("switch: picture source follows the angle's sync",
                  video.count == 3 && video[1].multicamAngle == 1 && abs(video[1].start - 10) < 1e-6
                      && abs(video[1].sourceStart - 5) < 1e-6,
                  "angle \(video.count > 1 ? video[1].multicamAngle ?? -1 : -1), source \(video.count > 1 ? video[1].sourceStart : -1)")
            let switchedAudio = model.project.clips.first { $0.kind == .audio && $0.multicamAngle == 1 }
            check("switch: sound source follows the same sync",
                  switchedAudio.map { abs($0.start - 10) < 1e-6 && abs($0.sourceStart - 5) < 1e-6 } == true,
                  "sound \(switchedAudio.map { "\($0.start) src \($0.sourceStart)" } ?? "missing")")

            model.undo()
            check("switch: one undo takes the whole switch back",
                  model.project.clips.filter { $0.kind == .video }.count == 1
                      && model.project.clips.first { $0.kind == .video }?.multicamAngle == 0,
                  "\(model.project.clips.filter { $0.kind == .video }.count) video clips")
        } else {
            check("placement: model built", false, "could not build the test model")
        }

        // Sound is positioned by audio sync too: with equal offsets the sound lands at 10.
        if let m = makeGroupModel(offsets: [0, 0]) {
            m.0.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let sound = m.0.project.clips.first { $0.kind == .audio && $0.multicamAngle == 1 }
            check("switch: sound source is 10 when the angles share a sync",
                  sound.map { abs($0.start - 10) < 1e-6 && abs($0.sourceStart - 10) < 1e-6 } == true,
                  "sound \(sound.map { "\($0.start) src \($0.sourceStart)" } ?? "missing")")
        }

        // Nudging an angle earlier than its media start trims the clip's head, picture and sound.
        if let m = makeGroupModel(offsets: [0, 0]) {
            m.0.nudgeMulticamOffset(groupID: m.1.id, angle: 0, by: -2)
            let video = m.0.project.clips.first { $0.kind == .video }
            let sound = m.0.project.clips.first { $0.kind == .audio }
            check("nudge: picture head trimmed when it would start before its media",
                  video.map { abs($0.start - 2) < 1e-6 && abs($0.sourceStart) < 1e-6 && abs($0.duration - 98) < 1e-6 } == true,
                  "video \(video.map { "\($0.start) src \($0.sourceStart) dur \($0.duration)" } ?? "missing")")
            check("nudge: sound head trimmed with the picture",
                  sound.map { abs($0.start - 2) < 1e-6 && abs($0.sourceStart) < 1e-6 } == true,
                  "sound \(sound.map { "\($0.start) src \($0.sourceStart)" } ?? "missing")")
        }

        // Nudging the picture also moves that angle's sound, and an audio nudge moves only the sound.
        if let m = makeGroupModel(offsets: [0, 0]) {
            m.0.switchMulticamAngle(at: 10, to: 1, scope: .videoAndAudio)
            let groupID = m.1.id
            m.0.nudgeMulticamOffset(groupID: groupID, angle: 1, by: 1)
            let picture = m.0.project.clips.first { $0.kind == .video && $0.multicamAngle == 1 }
            let sound = m.0.project.clips.first { $0.kind == .audio && $0.multicamAngle == 1 }
            check("nudge: picture nudge moves the linked sound too",
                  picture.map { abs($0.sourceStart - 11) < 1e-6 } == true
                      && sound.map { abs($0.sourceStart - 11) < 1e-6 } == true,
                  "picture \(picture?.sourceStart ?? -1), sound \(sound?.sourceStart ?? -1)")
            m.0.nudgeMulticamAudioOffset(groupID: groupID, angle: 1, by: 0.5)
            let picture2 = m.0.project.clips.first { $0.kind == .video && $0.multicamAngle == 1 }
            let sound2 = m.0.project.clips.first { $0.kind == .audio && $0.multicamAngle == 1 }
            check("nudge: audio nudge moves only the sound",
                  picture2.map { abs($0.sourceStart - 11) < 1e-6 } == true
                      && sound2.map { abs($0.sourceStart - 11.5) < 1e-6 } == true,
                  "picture \(picture2?.sourceStart ?? -1), sound \(sound2?.sourceStart ?? -1)")
        }

        // A switch to an angle that starts later never shows black: the cut waits for its footage.
        if let m = makeGroupModel(offsets: [0, -50]) {
            m.0.seek(to: 10)
            m.0.switchMulticamAngle(at: 10, to: 1, scope: .videoOnly)
            let video = m.0.project.clips.filter { $0.kind == .video }.sorted { $0.start < $1.start }
            check("switch: no black before the new angle's footage starts",
                  video.count == 2 && video[1].multicamAngle == 1 && abs(video[1].start - 50) < 1e-6
                      && abs(video[1].sourceStart) < 1e-6 && abs(video[1].end - 100) < 1e-6,
                  video.map { "\($0.multicamAngle ?? -1)@\($0.start)-\($0.end) src \($0.sourceStart)" }.joined(separator: ", "))
        }
    }

    /// A project with two linked angles (100 s and 60 s) and a multicam clip placed at 0.
    static func makeGroupModel(offsets: [Double], durations: [Double] = [100, 60],
                               allAngleAudio: Bool = false) -> (EditorModel, MulticamGroup)? {
        let assets = offsets.indices.map { i in
            MediaAsset(id: UUID(), path: "/nonexistent/angle\(i + 1).mov", name: "Angle \(i + 1)",
                       kind: .video, duration: durations[min(i, durations.count - 1)], width: 1920, height: 1080,
                       fps: 30, hasAudio: true)
        }
        var p = Project()
        p.assets = assets
        var group = MulticamGroup(name: "Test", angleAssetIDs: assets.map(\.id),
                                  syncOffsets: offsets, angleNames: assets.map(\.name),
                                  syncConfidence: offsets.map { _ in 1 })
        if allAngleAudio { group.allAngleAudio = true }
        p.multicamGroups = [group]
        let m = EditorModel()
        m.load(p, url: nil)
        m.seek(to: 0)
        m.addMulticamAtPlayhead(group.id)
        return (m, group)
    }

    // MARK: Export

    /// Writes a project as FCPXML and reads it back with our own importer: the same clips at the
    /// same times, the angle switch still a switch, the sound still on its own lanes.
    static func runExport(_ dir: URL) async -> Bool {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok {
                print("PASS \(name)")
            } else {
                failures += 1
                print("FAIL \(name): \(detail())")
            }
        }
        func near(_ a: Double, _ b: Double, _ tolerance: Double = 0.01) -> Bool { abs(a - b) <= tolerance }
        func track(_ p: Project, _ c: Clip) -> String {
            if let i = p.videoTracks.firstIndex(where: { $0.id == c.trackID }) { return "v\(i)" }
            if let i = p.audioTracks.firstIndex(where: { $0.id == c.trackID }) { return "a\(i)" }
            return "?"
        }
        /// Clips of one kind as "track start duration source" lines, in timeline order.
        func sigs(_ p: Project, _ kind: ClipKind) -> [String] {
            p.clips.filter { $0.kind == kind }
                .sorted { ($0.start, $0.id.uuidString) < ($1.start, $1.id.uuidString) }
                .map { "\(track(p, $0)) \($0.start) \($0.duration) \($0.sourceStart)" }
        }
        /// Sound as "start duration source" lines: lanes shift on the way back, the content doesn't.
        func sound(_ p: Project) -> [String] {
            p.clips.filter { $0.kind == .audio }
                .map { "\($0.start) \($0.duration) \($0.sourceStart)" }.sorted()
        }

        // Media the export points at, made once: the angles carry sound, as real cameras do.
        let media = dir.appendingPathComponent("generated-fcpxml", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: media, withIntermediateDirectories: true)
        for (name, seed) in [("export-a.mov", UInt64(1)), ("export-b.mov", UInt64(2))]
        where !fm.fileExists(atPath: media.appendingPathComponent(name).path) {
            let made = await writeMovieWithAudio(to: media.appendingPathComponent(name), seconds: 12, seed: seed)
            check("export: write \(name)", made, "AVAssetWriter failed")
        }
        let musicURL = media.appendingPathComponent("music.wav")
        if !fm.fileExists(atPath: musicURL.path) {
            do { try writeWAV(randomBursts(seconds: 30, seed: 5), to: musicURL) } catch {
                check("export: write music.wav", false, "\(error)")
            }
        }

        // The project: a multicam window with an angle switch (4–10), a plain clip with its linked
        // sound (10–12), connected picture and a title above, music below, a dissolve and a marker.
        let model = EditorModel()
        guard let camA = await model.media.importFile(media.appendingPathComponent("export-a.mov")),
              let camB = await model.media.importFile(media.appendingPathComponent("export-b.mov")),
              let bed = await model.media.importFile(musicURL) else {
            check("export: probe media", false, "the generated files couldn't be read")
            return false
        }
        model.mutate { p in
            p.assets = [camA, camB, bed]
            var group = MulticamGroup(name: "Podcast", angleAssetIDs: [camA.id, camB.id],
                                      syncOffsets: [0, 0], angleNames: ["Cam A", "Cam B"],
                                      syncConfidence: [1, 1])
            group.allAngleAudio = true
            group.edits = [MulticamEdit(start: 0, duration: 3, videoAngle: 0, audioAngles: [0, 1]),
                           MulticamEdit(start: 3, duration: 3, videoAngle: 1, audioAngles: [0, 1])]
            p.multicamGroups = [group]
            // The window onto the multicam clip: 4–10 on the timeline, from the start of its own time.
            var window = Clip(trackID: p.videoTracks[0].id, kind: .video, assetID: camA.id,
                              start: 4, duration: 6)
            window.multicamGroupID = group.id
            window.multicamAngle = 0
            window.multicamCommon = 0
            window.sourceStart = 0
            p.clips.append(window)
            // A plain clip with its sound beside it, on the storyline; a dissolve into it.
            let link = UUID()
            var c = Clip(trackID: p.videoTracks[0].id, kind: .video, assetID: camA.id, start: 10, duration: 2)
            c.linkID = link
            c.sourceStart = 0
            c.transitionIn = Transition(kind: .dissolve, duration: 0.5)
            var sound = Clip(trackID: p.audioTracks[0].id, kind: .audio, assetID: camA.id,
                             start: 10, duration: 2)
            sound.linkID = link
            sound.sourceStart = 0
            // Connected picture above the storyline, and a title over the multicam window.
            var above = Clip(trackID: p.videoTracks[1].id, kind: .video, assetID: camB.id,
                             start: 8, duration: 2)
            above.sourceStart = 0
            var title = Clip(trackID: p.videoTracks[1].id, kind: .text, start: 4, duration: 2)
            title.text.string = "Hello"
            // Music under the opening.
            var music = Clip(trackID: p.audioTracks[0].id, kind: .audio, assetID: bed.id,
                             start: 0, duration: 4)
            music.sourceStart = 0
            p.clips.append(contentsOf: [c, sound, above, title, music])
            p.markers = [Marker(time: 5, name: "Chapter", tint: .yellow)]
        }

        let original = model.project
        let videoBefore = sigs(original, .video)
        check("export: built two multicam pieces, a clip and connected picture",
              videoBefore.count == 4, videoBefore.joined(separator: " | "))
        check("export: sound is four clips", sound(original).count == 4, sound(original).joined(separator: " | "))

        // Write it out, then read it straight back with our own importer.
        let xml = FCPXMLEncoder.xml(for: original, name: "Round Trip")
        check("export: FCPXML 1.10", xml.contains("<fcpxml version=\"1.10\">"))
        check("export: media references", xml.contains("<media-rep kind=\"original-media\""))
        check("export: real multicam media", xml.contains("<multicam ") && xml.contains("<mc-angle "))
        check("export: mc-clips pick their angle",
              xml.contains("<mc-source angleID=\"a0\" srcEnable=\"video\"/>")
                  && xml.contains("<mc-source angleID=\"a1\" srcEnable=\"video\"/>"))
        check("export: picture-only mc-clips don't take the angle's sound",
              xml.contains("srcEnable=\"video\">"))
        check("export: connected clip and title on lanes", xml.contains("lane=\"1\""))
        check("export: music on its own lane", xml.contains("lane=\"-1\""))
        check("export: dissolve written", xml.contains("<transition name=\"Cross Dissolve\""))
        check("export: marker written", xml.contains("<marker start=\"1s\" value=\"Chapter\"/>"))
        check("export: gap over the empty opening", xml.contains("<gap offset=\"0s\" duration=\"4s\"/>"))
        check("export: title text written", xml.contains(">Hello<"))

        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("badmic-roundtrip-\(UUID().uuidString).fcpxml")
        do { try Data(xml.utf8).write(to: out) } catch {
            check("export: write file", false, "\(error)")
            return false
        }
        let back = EditorModel()
        let ok = await FCPXMLImporter.importProject(from: out, model: back)
        check("export: reimport succeeds", ok, FCPXMLImporter.lastError ?? "unknown error")
        guard ok else { return false }
        check("export: all media found", FCPXMLImporter.missingFiles.isEmpty,
              FCPXMLImporter.missingFiles.joined(separator: ", "))
        try? fm.removeItem(at: out)

        let videoAfter = sigs(back.project, .video)
        check("export: video clips round trip exactly",
              videoBefore == videoAfter,
              "\n  was: \(videoBefore.joined(separator: " | "))\n  now: \(videoAfter.joined(separator: " | "))")
        check("export: sound round trips without doubling",
              sound(original) == sound(back.project),
              "\n  was: \(sound(original).joined(separator: " | "))\n  now: \(sound(back.project).joined(separator: " | "))")

        let titleBack = back.project.clips.first { $0.kind == .text }
        check("export: title round trips", titleBack?.text.string == "Hello" && titleBack.map { track(back.project, $0) } == "v1",
              "\(titleBack?.text.string ?? "none") on \(titleBack.map { track(back.project, $0) } ?? "?")")
        let dissolveBack = back.project.clips.first { near($0.start, 10) && $0.kind == .video }
        check("export: dissolve round trips",
              dissolveBack?.transitionIn?.kind == .dissolve && near(dissolveBack?.transitionIn?.duration ?? 0, 0.5),
              "\(String(describing: dissolveBack?.transitionIn))")
        check("export: frame rate round trips", near(back.project.fps, original.fps), "\(back.project.fps)")

        return failures == 0
    }

    // MARK: Fixtures

    /// Mostly quiet, with short loud bursts: the same performance recorded by another mic.
    static func burstSignal(seconds: Double, seed: UInt64, start: Double, spacing: Double) -> [Float] {
        let rate = MulticamSync.rate
        var out = [Float](repeating: 0, count: Int(seconds * rate))
        var state = seed
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(truncatingIfNeeded: state >> 33) % 32768) / 32768
        }
        var t = start
        var turn = 0
        while t + 0.4 < seconds {
            let begin = Int(t * rate)
            let length = Int(0.35 * rate)
            for k in 0..<length {
                let fade = min(1, min(Double(k) / 80, Double(length - k) / 80))
                out[begin + k] += Float(fade) * next() * 0.6
            }
            turn += 1
            t += spacing + Double(turn % 3) * 0.7
        }
        // A quiet room, so the silent parts aren't pure zeros.
        for i in out.indices { out[i] += next() * 0.004 }
        return out
    }

    /// Bursts at irregular times and lengths: a different recording, not a copy with a new offset.
    static func randomBursts(seconds: Double, seed: UInt64) -> [Float] {
        let rate = MulticamSync.rate
        var out = [Float](repeating: 0, count: Int(seconds * rate))
        var state = seed
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(truncatingIfNeeded: state >> 33) % 32768) / 32768
        }
        var t = 0.0
        while t < seconds - 1 {
            t += Double(abs(next())) * 3 + 0.3
            let length = Double(0.2 + abs(next()) * 0.8)
            let begin = Int(t * rate)
            for k in 0..<Int(length * rate) where begin + k < out.count {
                out[begin + k] += next() * 0.6
            }
        }
        for i in out.indices { out[i] += next() * 0.004 }
        return out
    }

    static func writeWAV(_ samples: [Float], to url: URL) throws {
        let rate = Int(MulticamSync.rate)
        var header = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; header.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(samples.count * 2)
        header.append("RIFF".data(using: .ascii)!)
        u32(36 + bytes)
        header.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        header.append("data".data(using: .ascii)!)
        u32(bytes)
        var body = [Int16](repeating: 0, count: samples.count)
        for i in samples.indices {
            body[i] = Int16(max(-1, min(1, samples[i])) * 32767).littleEndian
        }
        var data = header
        body.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
    }

    static func readWAV(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        guard data.count > 44 else { return [] }
        return stride(from: 44, to: data.count - 1, by: 2).map { i in
            let v = Int16(data[i]) | (Int16(data[i + 1]) << 8)
            return Float(v) / 32767
        }
    }

    /// A movie with picture and no audio, for the "no audio" case.
    static func writeSilentMovie(to url: URL, seconds: Double) async -> Bool {
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 240
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 240
            ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        let frames = max(1, Int(seconds * 30))
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { return false }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let pixel = buffer else { return false }
            CVPixelBufferLockBaseAddress(pixel, [])
            memset(CVPixelBufferGetBaseAddress(pixel), 0, CVPixelBufferGetDataSize(pixel))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            let time = CMTime(value: CMTimeValue(frame), timescale: 30)
            guard adaptor.append(pixel, withPresentationTime: time) else { return false }
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// A movie with picture and sound, so linked audio and multicam angles have something to play:
    /// the picture written as usual, then the burst signal cut underneath it.
    static func writeMovieWithAudio(to url: URL, seconds: Double, seed: UInt64) async -> Bool {
        let dir = url.deletingLastPathComponent()
        let stamp = UUID().uuidString
        let picture = dir.appendingPathComponent(".tmp-\(stamp)-picture.mov")
        let sound = dir.appendingPathComponent(".tmp-\(stamp)-sound.wav")
        defer {
            try? FileManager.default.removeItem(at: picture)
            try? FileManager.default.removeItem(at: sound)
        }
        guard await writeSilentMovie(to: picture, seconds: seconds) else { return false }
        do { try writeWAV(randomBursts(seconds: seconds, seed: seed), to: sound) } catch { return false }

        // Both tracks in one composition, exported straight through. Writing them with a single
        // AVAssetWriter stalls: its two inputs wait on each other for interleaved data.
        let movie = AVURLAsset(url: picture)
        let bed = AVURLAsset(url: sound)
        guard let from = movie.tracks(withMediaType: .video).first,
              let under = bed.tracks(withMediaType: .audio).first else { return false }
        let mix = AVMutableComposition()
        guard let video = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return false }
        let span = CMTimeRange(start: .zero, duration: movie.duration)
        do {
            try video.insertTimeRange(span, of: from, at: .zero)
            try audio.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(bed.duration, span.duration)),
                                      of: under, at: .zero)
        } catch { return false }
        try? FileManager.default.removeItem(at: url)
        // Passthrough keeps the picture as it was; if the pairing is refused, the exporter
        // re-encodes instead.
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            guard let session = AVAssetExportSession(asset: mix, presetName: preset) else { continue }
            session.outputURL = url
            session.outputFileType = .mov
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { cont.resume() }
            }
            if session.status == .completed { return true }
            try? FileManager.default.removeItem(at: url)
        }
        return false
    }
}
