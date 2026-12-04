import Foundation

/// Writes a project as FCPXML (version 1.10) for Final Cut Pro: media references, the primary
/// storyline, connected clips on their lanes, titles, dissolves, markers, and each multicam group as
/// a real `<media><multicam>` whose mc-clip windows keep the angle switches switchable in Final Cut.
///
/// Sound stays on its own `<audio>` lanes exactly as it sits in the project — every camera's mic is a
/// lane — so an mc-clip carries picture only (`srcEnable="video"`) and nothing plays twice. Grades,
/// fades and retiming aren't written yet; the round trip through `FCPXMLImporter` keeps clips and
/// timings, which is what the tests check.
enum FCPXMLEncoder {
    /// `name` becomes the project name Final Cut shows after importing.
    static func xml(for project: Project, name: String = "Project") -> String {
        var builder = Builder(project: project, name: name)
        return builder.build()
    }
}

private struct Builder {
    let project: Project
    let name: String

    private var nextID = 1
    /// Each id in the order it was handed out: `r1`, `r2`, …
    private mutating func newID() -> String {
        defer { nextID += 1 }
        return "r\(nextID)"
    }

    /// Resource ids by media file, and by multicam group for its `<media>`.
    private var assetIDs: [UUID: String] = [:]
    private var mediaIDs: [UUID: String] = [:]
    /// Format elements by their shape, so files that share a size and rate share one.
    private var formatIDs: [String: String] = [:]

    // MARK: Times and text

    /// FCPXML time: whole seconds plainly, otherwise a small rational FCP and our importer both read.
    private func time(_ t: Double) -> String {
        let v = abs(t) < 1e-9 ? 0 : t
        if v == v.rounded() && abs(v) < 1e15 { return "\(Int(v))s" }
        for d in [2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 24, 25, 30, 32, 48, 50, 60, 100, 1000, 1001, 30000, 60000, 1_000_000] {
            let n = v * Double(d)
            if abs(n - n.rounded()) < 1e-6 {
                let num = Int(n.rounded())
                let g = gcd(abs(num), d)
                return "\(num / g)/\(d / g)s"
            }
        }
        let den = 1_000_000_000
        let num = Int((v * Double(den)).rounded())
        let g = gcd(abs(num), den)
        return "\(num / g)/\(den / g)s"
    }

    private func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }

    /// The frame duration as FCP writes it: exact rationals for the NTSC rates, `1/Ns` otherwise.
    private func frameDuration(_ fps: Double) -> String {
        let ntsc: [(Double, Int, Int)] = [(23.976, 1001, 24000), (29.97, 1001, 30000),
                                          (59.94, 1001, 60000), (119.88, 1001, 120000)]
        if let (_, n, d) = ntsc.first(where: { abs($0.0 - fps) < 0.001 }) { return "\(n)/\(d)s" }
        if fps > 0, abs(fps - fps.rounded()) < 1e-6 { return "1/\(Int(fps.rounded()))s" }
        return "1000000/\(Int((fps * 1_000_000).rounded()))s"
    }

    private func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// What Final Cut calls each of our transitions; the words are the ones our importer reads back.
    private func transitionName(_ kind: TransitionKind) -> String {
        switch kind {
        case .dissolve: return "Cross Dissolve"
        case .dipToBlack: return "Dip to Black"
        case .wipe: return "Wipe"
        case .slideLeft: return "Slide Left"
        case .slideRight: return "Slide Right"
        case .slideUp: return "Slide Up"
        case .slideDown: return "Slide Down"
        case .zoomIn: return "Zoom In"
        case .zoomOut: return "Zoom Out"
        case .blur: return "Blur"
        case .spin: return "Spin"
        case .glitch: return "Glitch"
        }
    }

    private mutating func format(width: Int, height: Int, fps: Double) -> String {
        let key = "\(width)x\(height)@\(fps)"
        if let id = formatIDs[key] { return id }
        let id = newID()
        formatIDs[key] = id
        return id
    }

    // MARK: Building

    mutating func build() -> String {
        let eps = 1e-6
        let videoIndex = Dictionary(uniqueKeysWithValues: project.videoTracks.enumerated().map { ($1.id, $0) })
        let audioIndex = Dictionary(uniqueKeysWithValues: project.audioTracks.enumerated().map { ($1.id, $0) })
        func trackIndex(_ c: Clip) -> Int? {
            c.kind == .audio ? audioIndex[c.trackID] : videoIndex[c.trackID]
        }

        // Image and solid clips have no file to point at: they aren't written (yet).
        let drawable = project.clips.filter { $0.kind == .video || $0.kind == .audio || $0.kind == .text }
            .sorted { ($0.start, $0.id.uuidString) < ($1.start, $1.id.uuidString) }

        // The primary storyline: what sits on the first video track. Without one (a sound-only
        // project), the picture clips — or the first sound clip — become the spine so the rest has
        // something to anchor to.
        var spine = drawable.filter { $0.kind != .audio && trackIndex($0) == 0 }
        var spineIsLoose = false
        if spine.isEmpty {
            let pictures = drawable.filter { $0.kind != .audio }
            if !pictures.isEmpty {
                spine = pictures
            } else if let first = drawable.first {
                spine = [first]
            }
            spineIsLoose = true
        }
        let spineIDs = Set(spine.map(\.id))

        // Sound whose picture sits on the storyline at the same times rides inside that asset-clip,
        // the way FCP writes linked media; every other sound gets its own lane.
        var rideAudio = Set<UUID>()
        var rideVideo = Set<UUID>()
        for a in drawable where a.kind == .audio && a.linkID != nil && !spineIDs.contains(a.id) {
            if let v = spine.first(where: {
                $0.kind == .video && $0.linkID == a.linkID
                    && abs($0.start - a.start) < eps && abs($0.duration - a.duration) < eps
                    && abs($0.sourceStart - a.sourceStart) < eps
            }) {
                rideAudio.insert(a.id)
                rideVideo.insert(v.id)
            }
        }
        var standalone = drawable.filter { $0.kind == .audio && !rideAudio.contains($0.id) && !spineIDs.contains($0.id) }
        if spineIsLoose, let first = spine.first, first.kind == .audio {
            standalone.removeAll { $0.id == first.id }
        }
        // Lanes below the storyline run -1, -2, … in timeline order, which is how FCP numbers them.
        var audioLane: [UUID: Int] = [:]
        for (i, c) in standalone.enumerated() { audioLane[c.id] = -(i + 1) }

        // Everything referenced, in first-use order: files first, then each group's whole angle list.
        var used: [MediaAsset] = []
        var usedIDs = Set<UUID>()
        func use(_ id: UUID?) {
            guard let id, !usedIDs.contains(id), let a = project.asset(id) else { return }
            usedIDs.insert(id)
            used.append(a)
        }
        var groups: [MulticamGroup] = []
        var groupIDs = Set<UUID>()
        for c in drawable {
            if c.isMulticam {
                if let id = c.multicamGroupID, !groupIDs.contains(id), let g = project.multicamGroup(id) {
                    groupIDs.insert(id)
                    groups.append(g)
                }
            } else {
                use(c.assetID)
            }
        }
        for g in groups { for id in g.angleAssetIDs { use(id) } }

        // Formats: one for the sequence (the project's own frame), one per distinct picture shape.
        var resourceLines: [String] = []
        var shapeIds: [String: String] = [:]
        for a in used where a.width > 0 && a.height > 0 {
            let shape = "\(a.width)x\(a.height)@\(a.fps)"
            if shapeIds[shape] == nil {
                let id = format(width: a.width, height: a.height, fps: a.fps)
                resourceLines.append("        <format id=\"\(id)\" frameDuration=\"\(frameDuration(a.fps))\""
                                     + " width=\"\(a.width)\" height=\"\(a.height)\"/>")
                shapeIds[shape] = id
            }
        }
        let seqFormat = format(width: project.width, height: project.height, fps: project.fps)

        var resourceOut: [String] = []
        for a in used {
            let id = newID()
            assetIDs[a.id] = id
            var attrs = " id=\"\(id)\" name=\"\(esc(a.name))\" start=\"0s\" duration=\"\(time(max(a.duration, 0)))\""
            attrs += a.kind == .video ? " hasVideo=\"1\"" : " hasVideo=\"0\""
            attrs += a.hasAudio ? " hasAudio=\"1\"" : " hasAudio=\"0\""
            if a.width > 0, let f = shapeIds["\(a.width)x\(a.height)@\(a.fps)"] { attrs += " format=\"\(f)\"" }
            let src = URL(fileURLWithPath: a.path).absoluteString
            resourceOut.append("    <asset\(attrs)>")
            resourceOut.append("        <media-rep kind=\"original-media\" src=\"\(esc(src))\"/>")
            resourceOut.append("    </asset>")
        }

        // Each group becomes real multicam media: one angle per camera, its file placed at its sync
        // offset on the multicam's own timeline, so footage time = timeline time + sync offset.
        for g in groups {
            let id = newID()
            mediaIDs[g.id] = id
            resourceOut.append("    <media id=\"\(id)\" name=\"\(esc(g.name))\">")
            resourceOut.append("        <multicam format=\"\(seqFormat)\">")
            for i in g.angleAssetIDs.indices {
                guard let a = project.asset(g.angleAssetIDs[i]), let ref = assetIDs[a.id] else { continue }
                let sync = g.syncOffsets.indices.contains(i) ? g.syncOffsets[i] : 0
                let offset = max(0, -sync)
                let start = sync + offset
                let cover = max(a.duration - start, 1 / max(project.fps, 1))
                resourceOut.append("            <mc-angle name=\"\(esc(g.displayName(i)))\" angleID=\"a\(i)\">")
                resourceOut.append("                <asset-clip ref=\"\(ref)\" name=\"\(esc(a.name))\""
                                   + " offset=\"\(time(offset))\" start=\"\(time(start))\" duration=\"\(time(cover))\"/>")
                resourceOut.append("            </mc-angle>")
            }
            resourceOut.append("        </multicam>")
            resourceOut.append("    </media>")
        }

        // The position of a connected clip: its offset lives in the parent's own time, which starts
        // at the parent's in-point.
        func offsetIn(_ parent: Clip, _ child: Clip) -> Double {
            (parent.multicamCommon ?? parent.sourceStart) + (child.start - parent.start)
        }
        /// The spine clip whose time holds `t`: one covering it, else the first it reaches into.
        func parent(of t: Double) -> Clip? {
            spine.first { $0.start - eps <= t && t < $0.end - eps }
                ?? spine.first { $0.end > t + eps }
                ?? spine.last
        }
        func laneAttr(_ lane: Int?) -> String {
            guard let lane, lane != 0 else { return "" }
            return " lane=\"\(lane)\""
        }

        /// The opening tag of a clip element; `off` is its offset in the parent it lands in.
        func open(_ c: Clip, lane: Int?, off: Double) -> String? {
            let la = laneAttr(lane)
            // Only picture becomes an mc-clip: a multicam group's sound sits on the timeline as
            // ordinary audio against its angle's own file.
            if c.isMulticam, c.kind == .video {
                guard let g = project.multicamGroup(c.multicamGroupID), let ref = mediaIDs[g.id] else { return nil }
                let angle = c.multicamAngle ?? 0
                let sync = g.syncOffsets.indices.contains(angle) ? g.syncOffsets[angle] : 0
                let common = c.multicamCommon ?? (c.sourceStart - sync)
                return "<mc-clip ref=\"\(ref)\" name=\"\(esc(g.name))\" offset=\"\(time(off))\""
                    + " start=\"\(time(common))\" duration=\"\(time(c.duration))\" srcEnable=\"video\">"
            }
            if c.kind == .text {
                return "<title name=\"Basic Title\"\(la) offset=\"\(time(off))\" duration=\"\(time(c.duration))\">"
            }
            guard let a = project.asset(c.assetID), let ref = assetIDs[a.id] else { return nil }
            if c.kind == .audio {
                return "<audio ref=\"\(ref)\" name=\"\(esc(a.name))\"\(la)"
                    + " offset=\"\(time(off))\" start=\"\(time(c.sourceStart))\" duration=\"\(time(c.duration))\">"
            }
            // Picture whose sound isn't linked beside it says so, so Final Cut doesn't add audio back.
            let silent = !rideVideo.contains(c.id)
            var s = "<asset-clip ref=\"\(ref)\" name=\"\(esc(a.name))\"\(la)"
                + " offset=\"\(time(off))\" start=\"\(time(c.sourceStart))\" duration=\"\(time(c.duration))\""
            if silent { s += " srcEnable=\"video\"" }
            return s + ">"
        }
        func closeTag(_ c: Clip) -> String {
            if c.kind == .text { return "</title>" }
            if c.kind == .audio { return "</audio>" }
            if c.isMulticam { return "</mc-clip>" }
            return "</asset-clip>"
        }
        /// What sits between a spine clip's tags: its own media first, then anchors, then markers —
        /// the order the DTD asks for.
        func inner(_ c: Clip) -> String {
            var s = ""
            if c.isMulticam, c.kind == .video, project.multicamGroup(c.multicamGroupID) != nil {
                let angle = c.multicamAngle ?? 0
                s += "<mc-source angleID=\"a\(angle)\" srcEnable=\"video\"/>"
            } else if c.kind == .text {
                s += "<text><text-style fontSize=\"\(Int(c.text.size.rounded()))\""
                    + (c.text.bold ? " bold=\"1\">" : " bold=\"0\">") + esc(c.text.string) + "</text-style></text>"
            } else if c.kind == .audio, abs(c.gainDB) > 0.01 {
                s += "<adjust-volume amount=\"\(String(format: "%g", c.gainDB))dB\"/>"
            }
            return s
        }

        // Children and markers, keyed by the spine clip that holds them.
        var anchored: [UUID: [String]] = [:]
        var marked: [UUID: [String]] = [:]

        for c in drawable where !spineIDs.contains(c.id) && !rideAudio.contains(c.id) {
            guard let p = parent(of: c.start) else { continue }
            let lane = c.kind == .audio ? (audioLane[c.id] ?? -1) : max(1, trackIndex(c) ?? 1)
            guard let head = open(c, lane: lane, off: offsetIn(p, c)) else { continue }
            anchored[p.id, default: []].append(head + inner(c) + closeTag(c))
        }

        // Markers: on the spine clip they fall over, at that clip's own source time.
        for m in project.markerList {
            guard let p = spine.first(where: { m.time >= $0.start - eps && m.time < $0.end - eps }) else { continue }
            let at = (p.multicamCommon ?? p.sourceStart) + (m.time - p.start)
            marked[p.id, default: []].append("<marker start=\"\(time(at))\" value=\"\(esc(m.name))\"/>")
        }

        // The spine itself: a gap where the track is empty, the dissolve into a clip that has one.
        var spineOut: [String] = []
        var cursor = 0.0
        for (i, c) in spine.enumerated() {
            if c.kind != .audio, c.start > cursor + eps {
                spineOut.append("            <gap offset=\"\(time(cursor))\" duration=\"\(time(c.start - cursor))\"/>")
            }
            if let tr = c.transitionIn, i > 0, abs(spine[i - 1].end - c.start) < eps {
                // FCP centers a transition on the cut it crosses.
                let at = max(0, c.start - tr.duration / 2)
                spineOut.append("            <transition name=\"\(transitionName(tr.kind))\""
                                + " offset=\"\(time(at))\" duration=\"\(time(tr.duration))\"/>")
            }
            guard let head = open(c, lane: nil, off: c.start) else {
                cursor = max(cursor, c.end)
                continue
            }
            var s = head + inner(c)
            s += (anchored[c.id] ?? []).joined()
            s += (marked[c.id] ?? []).joined()
            s += closeTag(c)
            spineOut.append("            " + s)
            cursor = max(cursor, c.end)
        }

        let seqFormatLine = "        <format id=\"\(seqFormat)\" frameDuration=\"\(frameDuration(project.fps))\""
            + " width=\"\(project.width)\" height=\"\(project.height)\"/>"
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        out += "<!DOCTYPE fcpxml>\n"
        out += "<fcpxml version=\"1.10\">\n"
        out += "    <resources>\n"
        out += seqFormatLine + "\n"
        if !resourceLines.isEmpty { out += resourceLines.joined(separator: "\n") + "\n" }
        if !resourceOut.isEmpty { out += resourceOut.joined(separator: "\n") + "\n" }
        out += "    </resources>\n"
        out += "    <library>\n"
        out += "        <event name=\"BadMic\">\n"
        out += "            <project name=\"\(esc(name))\">\n"
        out += "                <sequence format=\"\(seqFormat)\" duration=\"\(time(max(project.duration, 0)))\">\n"
        out += "                    <spine>\n"
        out += spineOut.joined(separator: "\n") + "\n"
        out += "                    </spine>\n"
        out += "                </sequence>\n"
        out += "            </project>\n"
        out += "        </event>\n"
        out += "    </library>\n"
        out += "</fcpxml>\n"
        return out
    }
}
