import Foundation
import CoreGraphics

// MARK: - Value types

struct RGBA: Codable, Hashable {
    var r: Double, g: Double, b: Double, a: Double
    static let white = RGBA(r: 1, g: 1, b: 1, a: 1)
    static let black = RGBA(r: 0, g: 0, b: 0, a: 1)
}

enum TrackKind: String, Codable { case video, audio }

struct Track: Identifiable, Codable, Hashable {
    var id = UUID()
    var kind: TrackKind
    var hidden = false
    var muted = false
    var gainDB: Double = 0
    /// Audio only: while any track is soloed, only soloed tracks are heard.
    var solo = false
    /// A locked track's clips can't be selected, moved, trimmed or cut.
    var locked = false
    /// Audio only: this track is turned down while the named track has sound, such as music under a voice.
    var duckUnder: UUID?
    var duckDB: Double = -12

    init(kind: TrackKind) { self.kind = kind }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(TrackKind.self, forKey: .kind)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        gainDB = try c.decodeIfPresent(Double.self, forKey: .gainDB) ?? 0
        solo = try c.decodeIfPresent(Bool.self, forKey: .solo) ?? false
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        duckUnder = try c.decodeIfPresent(UUID.self, forKey: .duckUnder)
        duckDB = try c.decodeIfPresent(Double.self, forKey: .duckDB) ?? -12
    }
}

enum ClipKind: String, Codable {
    case video, audio, image, solid, text
    var trackKind: TrackKind { self == .audio ? .audio : .video }
    var usesSource: Bool { self == .video || self == .audio }
}

struct TextStyle: Codable, Hashable {
    var string = "Text"
    /// Font family; empty means the system font.
    var fontName = ""
    var bold = true
    /// Point size relative to a 1080px tall frame.
    var size: Double = 110
    var color = RGBA.white
    var x = 0.5
    var y = 0.5
}

enum FadeCurve: String, Codable, CaseIterable {
    case linear, easeIn, easeOut, smooth

    var label: String {
        switch self {
        case .linear: return "Linear"
        case .easeIn: return "Exponential"
        case .easeOut: return "Logarithmic"
        case .smooth: return "S-Curve"
        }
    }

    /// Maps fade progress (0 = silent/transparent, 1 = full) through the curve.
    func apply(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        switch self {
        case .linear: return x
        case .easeIn: return x * x * x
        case .easeOut: return 1 - pow(1 - x, 3)
        case .smooth: return x * x * (3 - 2 * x)
        }
    }
}

struct Clip: Identifiable, Codable, Hashable {
    var id = UUID()
    var trackID: UUID
    var kind: ClipKind
    var assetID: UUID?
    var start: Double
    var duration: Double
    var sourceStart: Double = 0
    var speed: Double = 1
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    var fadeInCurve: FadeCurve?
    var fadeOutCurve: FadeCurve?
    var gainDB: Double = 0
    var linkID: UUID?
    var color = RGBA(r: 0.16, g: 0.16, b: 0.2, a: 1)
    var text = TextStyle()
    /// Colour correction for visual clips; nil means untouched.
    var grade: ColorGrade?
    /// Size and placement for video, image and solid clips; nil means fitted to the frame.
    var transform: ClipTransform?
    /// A transition into this clip from the clip that ends where it starts, on the same track.
    var transitionIn: Transition?
    /// A freeze frame: shows the single frame at `sourceStart` for its whole length.
    var freeze: Bool?
    /// Set on a reversed clip: where its footage came from, so reversing again restores it.
    var reversedFrom: ReverseSource?
    /// Plays its source backwards. Source time `s` is time `length - s` in the file, so trims and
    /// splits work as on any clip.
    var reversed: Bool?
    /// The speed changing across the clip; nil plays at `speed` throughout.
    var ramp: SpeedRamp?
    /// A sound clip whose speech shows on the caption track.
    var captioned: Bool?
    /// Multicam: the group this clip plays an angle of; nil for ordinary clips.
    var multicamGroupID: UUID?
    /// Which angle of the group is currently shown.
    var multicamAngle: Int?
    /// Multicam, all-angle groups: where this clip starts in the multicam clip's own time.
    var multicamCommon: Double?
    /// Multicam: which window onto the multicam clip this piece belongs to. A cut the editor makes on the
    /// timeline starts a new window; a cut the angle edits make does not.
    var multicamWindow: UUID?

    var isMulticam: Bool { multicamGroupID != nil }

    var isFreeze: Bool { freeze == true }
    var playsBackwards: Bool { reversed == true }
    /// Reversed either way: playing backwards, or (in older projects) using a reversed copy of a file.
    var isReversed: Bool { playsBackwards || reversedFrom != nil }
    /// Plays through its source over time (so speed and source limits apply); a freeze frame doesn't.
    var playsSource: Bool { kind.usesSource && !isFreeze }

    /// Clips that can be scaled and moved in the frame (text has its own placement).
    var isTransformable: Bool { kind == .video || kind == .image || kind == .solid }

    var end: Double { start + duration }

    /// Level from the fades at a time on the timeline, 0...1.
    func fadeGain(at t: Double) -> Double {
        var g = 1.0
        if fadeIn > 0 { g = min(g, inCurve.apply((t - start) / fadeIn)) }
        if fadeOut > 0 { g = min(g, outCurve.apply((end - t) / fadeOut)) }
        return max(0, min(1, g))
    }
    var inCurve: FadeCurve { fadeInCurve ?? .linear }
    var outCurve: FadeCurve { fadeOutCurve ?? .linear }

    mutating func clampFades() {
        fadeIn = min(max(0, fadeIn), duration)
        fadeOut = min(max(0, fadeOut), duration - fadeIn)
    }

    mutating func trimHead(to t: Double) {
        let d = t - start
        if let common = multicamCommon { multicamCommon = common + d }
        let newSource = sourceTime(at: t)
        start = t
        duration -= d
        if playsSource { sourceStart = max(0, newSource) }
        clampFades()
        // A zoom stays on the picture it was on.
        transform?.zoom?.shift(by: d, length: duration)
    }

    mutating func trimTail(to t: Double) {
        duration = t - start
        clampFades()
        transform?.zoom?.fit(length: duration)
    }
}

extension Clip {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        trackID = try c.decode(UUID.self, forKey: .trackID)
        kind = try c.decode(ClipKind.self, forKey: .kind)
        assetID = try c.decodeIfPresent(UUID.self, forKey: .assetID)
        start = try c.decode(Double.self, forKey: .start)
        duration = try c.decode(Double.self, forKey: .duration)
        sourceStart = try c.decodeIfPresent(Double.self, forKey: .sourceStart) ?? 0
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1
        fadeIn = try c.decodeIfPresent(Double.self, forKey: .fadeIn) ?? 0
        fadeOut = try c.decodeIfPresent(Double.self, forKey: .fadeOut) ?? 0
        fadeInCurve = try c.decodeIfPresent(FadeCurve.self, forKey: .fadeInCurve)
        fadeOutCurve = try c.decodeIfPresent(FadeCurve.self, forKey: .fadeOutCurve)
        gainDB = try c.decodeIfPresent(Double.self, forKey: .gainDB) ?? 0
        linkID = try c.decodeIfPresent(UUID.self, forKey: .linkID)
        color = try c.decodeIfPresent(RGBA.self, forKey: .color) ?? RGBA(r: 0.16, g: 0.16, b: 0.2, a: 1)
        text = try c.decodeIfPresent(TextStyle.self, forKey: .text) ?? TextStyle()
        grade = try c.decodeIfPresent(ColorGrade.self, forKey: .grade)
        transform = try c.decodeIfPresent(ClipTransform.self, forKey: .transform)
        transitionIn = try c.decodeIfPresent(Transition.self, forKey: .transitionIn)
        freeze = try c.decodeIfPresent(Bool.self, forKey: .freeze)
        reversedFrom = try c.decodeIfPresent(ReverseSource.self, forKey: .reversedFrom)
        reversed = try c.decodeIfPresent(Bool.self, forKey: .reversed)
        ramp = try c.decodeIfPresent(SpeedRamp.self, forKey: .ramp)
        captioned = try c.decodeIfPresent(Bool.self, forKey: .captioned)
        multicamGroupID = try c.decodeIfPresent(UUID.self, forKey: .multicamGroupID)
        multicamAngle = try c.decodeIfPresent(Int.self, forKey: .multicamAngle)
        multicamCommon = try c.decodeIfPresent(Double.self, forKey: .multicamCommon)
        multicamWindow = try c.decodeIfPresent(UUID.self, forKey: .multicamWindow)
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}

enum TransitionKind: String, Codable, CaseIterable {
    case dissolve, dipToBlack, wipe
    case slideLeft, slideRight, slideUp, slideDown
    case zoomIn, zoomOut
    case blur, spin, glitch

    var label: String {
        switch self {
        case .dissolve: return "Dissolve"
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
}

struct Transition: Codable, Hashable {
    var kind = TransitionKind.dissolve
    /// Seconds; may be shortened to what the clips allow.
    var duration = 0.5
}

/// A stretch of time over which a clip is brought in or taken out by a transition.
struct TransitionEdge: Hashable {
    var start: Double
    var end: Double
    var kind: TransitionKind

    func progress(_ t: Double) -> Double { ((t - start) / max(1e-6, end - start)).clamped(to: 0...1) }
}

/// How transitions change the way one clip is drawn: shown for longer, brought in, or taken out.
struct TransitionPlan: Hashable {
    /// Seconds shown before the clip's start, from media before its in point.
    var leadIn = 0.0
    /// Seconds shown after its end, from media after its out point.
    var tailOut = 0.0
    var reveal: TransitionEdge?
    var conceal: TransitionEdge?
}

/// The footage a reversed clip was made from.
struct ReverseSource: Codable, Hashable {
    var assetID: UUID
    var sourceStart: Double
}

/// Scale and position of a clip within the frame.
struct ClipTransform: Codable, Hashable {
    /// 1 is fitted to the frame.
    var scale = 1.0
    /// Offset of the clip's centre from the frame's centre, as a fraction of the frame's width and
    /// height. Positive y is down.
    var x = 0.0
    var y = 0.0
    /// Moving between the full frame and this framing over the clip (the zoom button on Scale).
    var zoom: ZoomMove?

    var isIdentity: Bool { self == ClipTransform() }
    static let scaleRange = 0.05...10.0
}

enum MediaKind: String, Codable { case video, audio, image }

struct MediaAsset: Identifiable, Codable, Hashable {
    var id = UUID()
    var path: String
    /// `path` as seen from the project file's folder, written on save. It lets a project folder that
    /// is moved or copied as a whole find its media again.
    var relativePath: String?
    /// Set when the original had to be converted to something AVFoundation can decode.
    var playablePath: String?
    var name: String
    var kind: MediaKind
    var duration: Double
    var width: Int
    var height: Int
    var fps: Double
    var hasAudio: Bool
    /// Finds the file again after it's renamed or moved on its drive.
    var bookmark: Data?

    var url: URL { URL(fileURLWithPath: playablePath ?? path) }
}

/// What one angle of a multicam group looks like on the timeline: its own corrections and volume.
/// Kept per angle so a switch shows the new angle's own, and switching back brings the old one's back.
struct AngleLook: Codable, Hashable {
    var grade: ColorGrade?
    var transform: ClipTransform?
    var gainDB = 0.0
    var fadeIn = 0.0
    var fadeOut = 0.0
    var fadeInCurve: FadeCurve?
    var fadeOutCurve: FadeCurve?
}

/// A group of camera angles that play together, kept in sync by their offsets.
struct MulticamGroup: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    /// Asset ids for each angle, in order.
    var angleAssetIDs: [UUID]
    /// Seconds each angle is shifted relative to angle 0, so they line up.
    var syncOffsets: [Double]
    /// Extra shift applied to an angle's sound, on top of its picture sync, for lip-sync.
    var audioSyncOffsets: [Double]?
    /// Optional display names for the angles (nil falls back to "Angle N").
    var angleNames: [String]?
    /// How sure audio sync was per angle, 0...1 (nil for groups made before this was kept).
    var syncConfidence: [Double]?
    /// Angles whose sound runs under the whole clip on their own audio track, and is never switched.
    var masterAudioAngles: [Int]?
    /// Every angle's sound is on the timeline on its own track, and the editor picks which one is audible
    /// at each point. nil for groups made before this, which keep the sound linked to the picture.
    var allAngleAudio: Bool?
    /// The angle edits on the timeline, in order, as Final Cut keeps them: one per run of a picture angle
    /// and sound set. Kept in step with the clips; old projects get it when they open.
    var edits: [MulticamEdit]?
    /// How many angles the angle viewer shows at once (Final Cut's display setting): 2, 4, 9 or 16.
    /// nil picks the smallest that holds every angle, so a normal shoot is one bank.
    var angleBankSize: Int?
    /// What each angle looks like on the timeline: the corrections and volume made while it shows.
    /// nil until a picture has been changed; a rebuild gives every piece its angle's own look.
    var angleLooks: [Int: AngleLook]?

    init(name: String, angleAssetIDs: [UUID], syncOffsets: [Double]? = nil,
         audioSyncOffsets: [Double]? = nil, angleNames: [String]? = nil,
         syncConfidence: [Double]? = nil) {
        self.name = name
        self.angleAssetIDs = angleAssetIDs
        self.syncOffsets = syncOffsets ?? Array(repeating: 0, count: angleAssetIDs.count)
        self.audioSyncOffsets = audioSyncOffsets ?? Array(repeating: 0, count: angleAssetIDs.count)
        self.angleNames = angleNames
        self.syncConfidence = syncConfidence
    }

    /// The name shown for an angle: its own name, or "Angle N".
    func displayName(_ i: Int) -> String {
        if let names = angleNames, names.indices.contains(i), !names[i].isEmpty { return names[i] }
        return "Angle \(i + 1)"
    }

    /// The look an angle carries on the timeline: its stored one, or untouched defaults.
    func angleLook(_ angle: Int) -> AngleLook {
        (angleLooks ?? [:])[angle] ?? AngleLook()
    }

    mutating func removeAngle(_ i: Int) {
        angleAssetIDs.remove(at: i)
        syncOffsets.remove(at: i)
        if audioSyncOffsets?.indices.contains(i) == true { audioSyncOffsets?.remove(at: i) }
        if angleNames?.indices.contains(i) == true { angleNames?.remove(at: i) }
        if syncConfidence?.indices.contains(i) == true { syncConfidence?.remove(at: i) }
    }

    /// Puts the angles in `order`: the new angle at position k is the old angle `order[k]`.
    mutating func reorderAngles(_ order: [Int]) {
        func permuted<T>(_ values: [T]) -> [T] { order.allSatisfy({ values.indices.contains($0) }) ? order.map { values[$0] } : values }
        angleAssetIDs = permuted(angleAssetIDs)
        syncOffsets = permuted(syncOffsets)
        audioSyncOffsets = audioSyncOffsets.map(permuted)
        angleNames = angleNames.map(permuted)
        syncConfidence = syncConfidence.map(permuted)
    }

    mutating func setConfidence(_ value: Double, for angle: Int) {
        var list = syncConfidence ?? Array(repeating: 1, count: angleAssetIDs.count)
        guard list.indices.contains(angle) else { return }
        list[angle] = value
        syncConfidence = list
    }

    /// The span of the common timeline this angle's file covers, in seconds.
    func coverage(ofAngle angle: Int, assets: [UUID: MediaAsset]) -> ClosedRange<Double>? {
        guard angle >= 0, angle < angleAssetIDs.count,
              let asset = assets[angleAssetIDs[angle]] else { return nil }
        let offset = syncOffsets.indices.contains(angle) ? syncOffsets[angle] : 0
        let lower = -offset
        let upper = asset.duration - offset
        guard upper > lower else { return nil }
        return lower...upper
    }
}

/// What a multicam angle switch changes on the timeline.
enum MulticamSwitchScope: String, CaseIterable, Identifiable {
    case videoOnly = "video"
    case videoAndAudio = "video+audio"
    case audioOnly = "audio"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .videoOnly: return "V"
        case .videoAndAudio: return "V+A"
        case .audioOnly: return "A"
        }
    }
    var help: String {
        switch self {
        case .videoOnly: return "Switch only the picture"
        case .videoAndAudio: return "Switch picture and sound together"
        case .audioOnly: return "Switch only the sound"
        }
    }
}

extension Project {
    /// Records where each file sits relative to the project's folder.
    mutating func stampRelativePaths(projectDir: URL) {
        let base = projectDir.standardizedFileURL.pathComponents
        for i in assets.indices {
            let file = URL(fileURLWithPath: assets[i].path).standardizedFileURL.pathComponents
            var shared = 0
            while shared < base.count, shared < file.count, base[shared] == file[shared] { shared += 1 }
            let parts = Array(repeating: "..", count: base.count - shared) + file[shared...]
            assets[i].relativePath = parts.joined(separator: "/")
        }
        for i in (folders ?? []).indices {
            let dir = URL(fileURLWithPath: folders![i].path).standardizedFileURL.pathComponents
            var shared = 0
            while shared < base.count, shared < dir.count, base[shared] == dir[shared] { shared += 1 }
            folders![i].relativePath = (Array(repeating: "..", count: base.count - shared) + dir[shared...]).joined(separator: "/")
        }
    }

    /// Points assets whose file has gone from its saved place at the same file relative to the
    /// project's folder, when it's there. Returns how many were found that way.
    @discardableResult
    mutating func resolveMovedMedia(projectDir: URL) -> Int {
        var found = 0
        // A folder brought in whole, moved along with the project: everything in it moves with it.
        for f in folders ?? [] where !FileManager.default.fileExists(atPath: f.path) {
            guard let rel = f.relativePath else { continue }
            let candidate = projectDir.appendingPathComponent(rel).standardizedFileURL.path
            if MediaFolder.isFolder(candidate) { movePaths(from: f.path, to: candidate) }
        }
        for i in assets.indices where !FileManager.default.fileExists(atPath: assets[i].path) {
            guard let rel = assets[i].relativePath else { continue }
            let candidate = projectDir.appendingPathComponent(rel).standardizedFileURL.path
            if FileManager.default.fileExists(atPath: candidate) {
                assets[i].path = candidate
                found += 1
            }
        }
        return found
    }
}

enum TrackToken {
    /// Placeholder track ids used while a drag targets a track that doesn't exist yet.
    static let newVideo = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    static let newAudio = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
}

// MARK: - Project

struct Project: Codable, Equatable {
    var width = 1920
    var height = 1080
    var fps: Double = 30
    var settingsLocked = false
    /// Index 0 is the bottom-most video track (V1).
    var videoTracks: [Track] = [Track(kind: .video), Track(kind: .video)]
    /// Index 0 is the top-most audio track (A1).
    var audioTracks: [Track] = [Track(kind: .audio), Track(kind: .audio)]
    var clips: [Clip] = []
    var assets: [MediaAsset] = []
    /// Remembered so repeat exports don't ask again.
    var exportName: String?
    var exportDir: String?
    /// Named points on the timeline (optional so older projects open).
    var markers: [Marker]?
    /// The in/out range, set with I and O. Either can be set alone.
    var inPoint: Double?
    var outPoint: Double?
    /// Prompts sent with Magic in this project, newest first (optional so older projects open).
    var magicHistory: [MagicHistory.Entry]?
    /// The Magic conversation so far (request and reply), so a follow-up keeps the context.
    var magicConversation: [MagicConversation.Turn]?
    /// The caption track, when there is one (see Captions.swift).
    var captions: CaptionTrack?
    /// Words fixed or left out on captions, by file.
    var captionFixes: [UUID: [CaptionFix]]?
    /// Folders on disk brought in whole, which the Media panel mirrors (see MediaFolders.swift).
    var folders: [MediaFolder]?
    /// Files (or whole folders) in those folders taken out of the project, so they don't come back when
    /// the folder is next looked at.
    var hiddenMedia: [String]?
    /// Multicam groups: sets of camera angles played together.
    var multicamGroups: [MulticamGroup]?
    /// The client whose style this episode is cut in (optional so older projects open).
    var clientStyleID: UUID?
}

struct Marker: Codable, Hashable, Identifiable {
    enum Tint: String, Codable, CaseIterable {
        case white, yellow, green, blue, purple, red
        var hex: UInt32 {
            switch self {
            case .white: 0xEDEDEA
            case .yellow: 0xF2B33D
            case .green: 0x6CC08B
            case .blue: 0x5B9BF0
            case .purple: 0xB07CF0
            case .red: 0xF0503C
            }
        }
    }

    var id = UUID()
    var time: Double
    var name: String
    var tint: Tint = .yellow
}

extension Project {
    static let minClip = 1.0 / 60.0

    var duration: Double { clips.map(\.end).max() ?? 0 }
    var size: CGSize { CGSize(width: width, height: height) }
    var aspect: CGFloat { CGFloat(width) / CGFloat(max(1, height)) }

    func snapFrame(_ t: Double) -> Double { (t * fps).rounded() / fps }

    func asset(_ id: UUID?) -> MediaAsset? {
        guard let id else { return nil }
        return assets.first { $0.id == id }
    }

    func clip(_ id: UUID) -> Clip? { clips.first { $0.id == id } }
    func multicamGroup(_ id: UUID?) -> MulticamGroup? {
        guard let id else { return nil }
        return multicamGroups?.first { $0.id == id }
    }

    func track(_ id: UUID) -> Track? { (videoTracks + audioTracks).first { $0.id == id } }
    func isLocked(_ trackID: UUID) -> Bool { track(trackID)?.locked ?? false }

    /// Drops clips on locked tracks.
    func unlocked(_ ids: Set<UUID>) -> Set<UUID> {
        let locked = Set((videoTracks + audioTracks).filter(\.locked).map(\.id))
        guard !locked.isEmpty else { return ids }
        return Set(clips.filter { ids.contains($0.id) && !locked.contains($0.trackID) }.map(\.id))
    }

    /// Whether an audio track is heard, taking mute and solo into account.
    func isAudible(_ track: Track) -> Bool {
        if track.muted { return false }
        return !audioTracks.contains(where: \.solo) || track.solo
    }
    func index(of id: UUID) -> Int? { clips.firstIndex { $0.id == id } }

    func tracks(_ kind: TrackKind) -> [Track] { kind == .video ? videoTracks : audioTracks }

    func trackIndex(_ id: UUID, kind: TrackKind) -> Int? {
        tracks(kind).firstIndex { $0.id == id }
    }

    func name(of clip: Clip) -> String {
        switch clip.kind {
        case .text:
            let s = clip.text.string.replacingOccurrences(of: "\n", with: " ")
            return s.isEmpty ? "Text" : s
        case .solid: return "Solid"
        default: return asset(clip.assetID)?.name ?? "Missing"
        }
    }

    /// Expands a set of clip ids to include everything linked to them.
    func linked(_ ids: Set<UUID>) -> Set<UUID> {
        let links = Set(clips.filter { ids.contains($0.id) }.compactMap(\.linkID))
        guard !links.isEmpty else { return ids }
        return ids.union(clips.filter { $0.linkID.map(links.contains) ?? false }.map(\.id))
    }

    func sourceLimit(_ clip: Clip) -> Double? {
        guard clip.playsSource else { return nil }
        return asset(clip.assetID)?.duration
    }

    /// Every clip edge (plus zero) that things can snap to.
    var markerList: [Marker] { (markers ?? []).sorted { $0.time < $1.time } }

    /// The in/out range, if one is set and longer than a frame. With only an in point it runs to
    /// the end; with only an out point it starts at zero.
    var playRange: (start: Double, end: Double)? {
        guard inPoint != nil || outPoint != nil else { return nil }
        let a = inPoint ?? 0, b = outPoint ?? duration
        let lo = min(a, b), hi = max(a, b)
        return hi - lo >= 1 / fps ? (lo, hi) : nil
    }

    /// Just the in/out range, moved to start at zero: clips are cut at its edges and anything
    /// outside goes.
    func cropped(to range: (start: Double, end: Double)) -> Project {
        var p = self
        let all = Set(p.clips.map(\.id))
        _ = p.split(ids: all, at: range.start)
        _ = p.split(ids: Set(p.clips.map(\.id)), at: range.end)
        p.clips.removeAll { $0.end <= range.start + 1e-6 || $0.start >= range.end - 1e-6 }
        for i in p.clips.indices { p.clips[i].start -= range.start }
        p.markers = p.markers?.filter { $0.time >= range.start && $0.time <= range.end }
            .map { var m = $0; m.time -= range.start; return m }
        p.inPoint = nil
        p.outPoint = nil
        return p
    }

    func snapTargets(excluding ids: Set<UUID>) -> [Double] {
        var out: [Double] = [0]
        out += (markers ?? []).map(\.time)
        if let i = inPoint { out.append(i) }
        if let o = outPoint { out.append(o) }
        for c in clips where !ids.contains(c.id) {
            out.append(c.start)
            out.append(c.end)
        }
        return out
    }

    /// Sorted, de-duplicated edit points for playhead jumping.
    var editPoints: [Double] {
        var set = Set<Double>([0])
        for c in clips { set.insert(c.start); set.insert(c.end) }
        for m in markers ?? [] { set.insert(m.time) }
        return set.sorted()
    }

    /// Allowed delta range for dragging a clip edge.
    func trimLimits(_ c: Clip, left: Bool, excluding ids: Set<UUID>) -> ClosedRange<Double> {
        let others = clips.filter { $0.trackID == c.trackID && !ids.contains($0.id) && $0.id != c.id }
        let minDur = max(Project.minClip, 1 / fps)
        if left {
            let prevEnd = others.filter { $0.end <= c.start + 1e-6 }.map(\.end).max() ?? 0
            var lo = prevEnd - c.start
            if c.playsSource { lo = max(lo, -c.timelineSpan(from: 0, to: c.sourceStart)) }
            let hi = c.duration - minDur
            return min(lo, hi)...hi
        } else {
            let nextStart = others.filter { $0.start >= c.end - 1e-6 }.map(\.start).min() ?? .infinity
            var hi = nextStart - c.end
            if let limit = sourceLimit(c) {
                hi = min(hi, c.timelineSpan(from: c.sourceStart, to: limit) - c.duration)
            }
            let lo = minDur - c.duration
            return lo...max(lo, hi)
        }
    }

    /// First track of a kind (bottom-up for video, top-down for audio) that is empty across a range.
    func freeTrack(_ kind: TrackKind, start: Double, duration: Double) -> UUID? {
        for t in tracks(kind) where !t.locked {
            let busy = clips.contains { $0.trackID == t.id && $0.start < start + duration - 1e-6 && $0.end > start + 1e-6 }
            if !busy { return t.id }
        }
        return nil
    }

    /// The earliest place at or after `time` where a clip of this length fits on an open video track
    /// without covering anything, preferring lower tracks when two are equally early.
    func firstFreeVideoSpot(from time: Double, duration: Double) -> (track: UUID, start: Double)? {
        var best: (track: UUID, start: Double)?
        for t in videoTracks where !t.locked {
            let here = clips.filter { $0.trackID == t.id }.sorted { $0.start < $1.start }
            var candidates = [time] + here.map(\.end).filter { $0 > time }
            candidates.sort()
            for start in candidates {
                let busy = here.contains { $0.start < start + duration - 1e-6 && $0.end > start + 1e-6 }
                if !busy {
                    if best == nil || start < best!.start - 1e-9 { best = (t.id, start) }
                    break
                }
            }
        }
        return best
    }

    // MARK: Mutations

    @discardableResult
    mutating func addTrack(_ kind: TrackKind) -> UUID {
        let t = Track(kind: kind)
        if kind == .video { videoTracks.append(t) } else { audioTracks.append(t) }
        return t.id
    }

    mutating func removeTrack(_ id: UUID) {
        if let i = videoTracks.firstIndex(where: { $0.id == id }), videoTracks.count > 1 {
            videoTracks.remove(at: i)
            clips.removeAll { $0.trackID == id }
        } else if let i = audioTracks.firstIndex(where: { $0.id == id }), audioTracks.count > 1 {
            audioTracks.remove(at: i)
            clips.removeAll { $0.trackID == id }
        }
    }

    mutating func updateTrack(_ id: UUID, _ body: (inout Track) -> Void) {
        if let i = videoTracks.firstIndex(where: { $0.id == id }) { body(&videoTracks[i]) }
        if let i = audioTracks.firstIndex(where: { $0.id == id }) { body(&audioTracks[i]) }
    }

    /// Replaces placeholder track tokens with freshly created tracks.
    mutating func materializeTokens() {
        var newV: UUID?, newA: UUID?
        for i in clips.indices {
            if clips[i].trackID == TrackToken.newVideo {
                if newV == nil { newV = addTrack(.video) }
                clips[i].trackID = newV!
            } else if clips[i].trackID == TrackToken.newAudio {
                if newA == nil { newA = addTrack(.audio) }
                clips[i].trackID = newA!
            }
        }
    }

    /// Overwrite edit: the given clips win, anything underneath is trimmed, split or removed.
    mutating func resolveOverlaps(keeping ids: Set<UUID>) {
        let eps = 1e-6
        for m in clips.filter({ ids.contains($0.id) }) {
            var result: [Clip] = []
            result.reserveCapacity(clips.count + 1)
            for var c in clips {
                if ids.contains(c.id) || c.trackID != m.trackID || c.end <= m.start + eps || c.start >= m.end - eps {
                    result.append(c)
                    continue
                }
                let head = c.start < m.start - eps
                let tail = c.end > m.end + eps
                if head && tail {
                    var right = c
                    right.id = UUID()
                    right.linkID = nil
                    right.fadeIn = 0
                    if right.kind == .video, right.multicamGroupID != nil { right.multicamWindow = UUID() }
                    right.trimHead(to: m.end)
                    c.fadeOut = 0
                    c.trimTail(to: m.start)
                    result.append(c)
                    result.append(right)
                } else if head {
                    c.trimTail(to: m.start)
                    result.append(c)
                } else if tail {
                    c.trimHead(to: m.end)
                    result.append(c)
                }
            }
            clips = result
        }
    }

    /// Splits clips at a time. Returns ids of the new right-hand pieces.
    @discardableResult
    mutating func split(ids: Set<UUID>, at t: Double) -> Set<UUID> {
        let minDur = 0.5 / fps
        var created = Set<UUID>()
        var linkMap: [UUID: UUID] = [:]
        for id in ids {
            guard let i = index(of: id) else { continue }
            let c = clips[i]
            guard t > c.start + minDur, t < c.end - minDur else { continue }
            var right = c
            right.id = UUID()
            right.fadeIn = 0
            // A cut on the timeline inside a multicam window: the pieces from the cut on are a new window.
            let newWindow = UUID()
            if right.kind == .video, right.multicamGroupID != nil { right.multicamWindow = newWindow }
            right.trimHead(to: t)
            if let l = c.linkID {
                let mapped = linkMap[l] ?? UUID()
                linkMap[l] = mapped
                right.linkID = mapped
            }
            clips[i].fadeOut = 0
            clips[i].trimTail(to: t)
            clips.append(right)
            created.insert(right.id)
            if c.kind == .video, c.multicamGroupID != nil, let oldWindow = c.multicamWindow {
                startWindow(after: t, from: oldWindow, to: newWindow)
            }
        }
        return created
    }

    mutating func remove(ids: Set<UUID>, ripple: Bool) {
        let removed = clips.filter { ids.contains($0.id) }.sorted { $0.start > $1.start }
        clips.removeAll { ids.contains($0.id) }
        guard ripple else { return }
        for r in removed {
            for i in clips.indices where clips[i].trackID == r.trackID && clips[i].start >= r.end - 1e-6 {
                clips[i].start = max(0, clips[i].start - r.duration)
            }
        }
    }

    /// Takes the time from `a` to `b` out of these tracks and closes it up: clips crossing either end are cut
    /// there, what's between goes, and everything after slides left by the same amount, so the tracks stay in
    /// sync with each other. Locked tracks are left alone.
    mutating func rippleRemove(from a: Double, to b: Double, tracks: Set<UUID>) {
        let tracks = tracks.filter { !isLocked($0) }
        let gap = b - a
        guard gap > 1e-9, !tracks.isEmpty else { return }
        let on = { (c: Clip) in tracks.contains(c.trackID) }
        split(ids: Set(clips.filter { on($0) && $0.start < a && $0.end > a }.map(\.id)), at: a)
        split(ids: Set(clips.filter { on($0) && $0.start < b && $0.end > b }.map(\.id)), at: b)
        let eps = 0.5 / fps
        clips.removeAll { on($0) && $0.start >= a - eps && $0.end <= b + eps }
        for i in clips.indices where on(clips[i]) && clips[i].start >= b - eps {
            clips[i].start = max(0, clips[i].start - gap)
        }
    }

    /// Changes playback speed of the given clips, keeping each one's source span.
    /// Changed clips on a track stay butted together (later ones slide by however much earlier ones
    /// grew or shrank), and anything that would be overlapped is pushed later instead.
    mutating func setSpeed(ids: Set<UUID>, speed: Double, sticky: Bool = false) {
        let speed = min(max(speed, 0.05), 100)
        retime(ids: ids, sticky: sticky) { $0.speed = speed }
    }

    /// Sets the speed ramp drawn in the inspector on these clips (each over its own footage), with the
    /// middle speed: `points` are where the ramps start and end (fractions of each clip's footage, see
    /// `SpeedRamp.drawn`), `start` and `end` the speeds outside them. Each keeps its footage; its length follows.
    mutating func setRamp(ids: Set<UUID>, speed: Double, points: (Double, Double, Double, Double), start: Double, end: Double, sticky: Bool = false) {
        let clamp = { (v: Double) in min(max(v, 0.05), 100) }
        retime(ids: ids, sticky: sticky) { c in
            let s0 = c.sourceStart, s1 = c.sourceStart + c.sourceLength
            c.speed = clamp(speed)
            c.ramp = SpeedRamp.drawn(s0: s0, s1: s1, points: points, start: clamp(start), end: clamp(end), mid: c.speed)
        }
    }

    /// Changes how the given clips play, each keeping its footage so its length follows.
    /// Changed clips on a track stay butted together (later ones slide by however much earlier ones
    /// grew or shrank), and anything that would be overlapped is pushed later instead.
    mutating func retime(ids: Set<UUID>, sticky: Bool = false, _ change: (inout Clip) -> Void) {
        if sticky {
            // Work out the changed clips as usual, then let whatever touched them follow.
            var plain = self
            plain.retime(ids: ids, change)
            var edited: [UUID: Clip] = [:]
            for c in plain.clips where ids.contains(c.id) { edited[c.id] = c }
            let carried = carried(by: edited)
            for i in clips.indices {
                if let c = edited[clips[i].id] ?? carried[clips[i].id] { clips[i] = c }
            }
            return
        }
        for track in videoTracks + audioTracks {
            let order = clips.indices.filter { clips[$0].trackID == track.id }.sorted { clips[$0].start < clips[$1].start }
            guard order.contains(where: { ids.contains(clips[$0].id) && clips[$0].playsSource }) else { continue }
            var shift = 0.0
            var prevEnd = 0.0
            for i in order {
                var c = clips[i]
                if ids.contains(c.id), c.playsSource {
                    let before = c.duration
                    c.retime(snap: snapFrame, minimum: 1 / fps, change)
                    c.start += shift
                    shift += c.duration - before
                } else if ids.contains(c.id) {
                    c.start += shift
                }
                c.start = max(c.start, prevEnd)
                prevEnd = c.end
                clips[i] = c
            }
        }
    }

    /// Sticky edges: when edited clips' ends move, clips touching those ends ride along, and so does
    /// anything touching them in turn, with linked partners kept in sync. A clip that a growing edit
    /// runs into joins in too. `edited` holds the edited clips' new states; the result holds the new
    /// state of every clip carried along.
    func carried(by edited: [UUID: Clip]) -> [UUID: Clip] {
        let touch = 0.5 / fps
        var out: [UUID: Clip] = [:]
        var queue: [(track: UUID, oldEnd: Double, newEnd: Double)] = []
        for (id, e) in edited {
            if let o = clip(id) { queue.append((o.trackID, o.end, e.end)) }
        }
        while !queue.isEmpty {
            let q = queue.removeFirst()
            let shift = q.newEnd - q.oldEnd
            guard abs(shift) > 1e-9 else { continue }
            // Only the next clip along can be touching or run into; ones further on are reached through it.
            guard !isLocked(q.track) else { continue }
            let after = clips.filter { $0.trackID == q.track && edited[$0.id] == nil && $0.start >= q.oldEnd - touch }
            guard let nearest = after.map(\.start).min() else { continue }
            for c in after where c.start <= nearest + 1e-9 && out[c.id] == nil {
                let touching = abs(c.start - q.oldEnd) <= touch
                let runInto = shift > 0 && c.start < q.newEnd - 1e-9
                guard touching || runInto else { continue }
                let s = q.newEnd - c.start
                for id in linked([c.id]) where edited[id] == nil && out[id] == nil {
                    guard var m = clip(id) else { continue }
                    let oldEnd = m.end
                    m.start += s
                    out[id] = m
                    queue.append((m.trackID, oldEnd, m.end))
                }
            }
        }
        return out
    }

    /// True when applying `changed` leaves nothing before zero and no two clips on a track overlapping.
    func fits(_ changed: [UUID: Clip]) -> Bool {
        if changed.values.contains(where: { $0.start < -1e-9 }) { return false }
        let all = clips.map { changed[$0.id] ?? $0 }
        for (track, group) in Dictionary(grouping: all, by: \.trackID) {
            _ = track
            let sorted = group.sorted { $0.start < $1.start }
            for (a, b) in zip(sorted, sorted.dropFirst()) where changed[a.id] != nil || changed[b.id] != nil {
                if a.end > b.start + 1e-6 { return false }
            }
        }
        return true
    }

    // MARK: Transitions

    /// The clip ending where this one starts, on the same track.
    func previous(touching c: Clip) -> Clip? {
        let tol = 0.5 / fps
        return clips.first { $0.id != c.id && $0.trackID == c.trackID && $0.kind != .audio && abs($0.end - c.start) <= tol }
    }

    /// The clip starting where this one ends, on the same track.
    func next(touching c: Clip) -> Clip? {
        let tol = 0.5 / fps
        return clips.first { $0.id != c.id && $0.trackID == c.trackID && $0.kind != .audio && abs($0.start - c.end) <= tol }
    }

    /// Unused media before a clip's in point, in timeline seconds.
    private func headRoom(_ c: Clip) -> Double {
        c.playsSource ? c.timelineSpan(from: 0, to: c.sourceStart) : .infinity
    }

    /// Unused media after a clip's out point, in timeline seconds.
    private func tailRoom(_ c: Clip) -> Double {
        guard c.playsSource, let limit = sourceLimit(c) else { return .infinity }
        return max(0, c.timelineSpan(from: c.sourceStart + c.sourceLength, to: limit))
    }

    /// Where the transition into `b` from `a` sits. A dissolve or wipe needs both pictures at once, so
    /// it ends at the cut using media from before `b`'s in point, or failing that starts at the cut
    /// using media after `a`'s out point. A dip to black needs neither and sits across the cut.
    func transitionSpan(from a: Clip, into b: Clip) -> (start: Double, end: Double, fromHead: Bool)? {
        guard let t = b.transitionIn, b.kind != .audio, a.kind != .audio else { return nil }
        let cut = b.start
        let frame = 1 / fps
        if t.kind == .dipToBlack {
            let d = min(t.duration, 2 * a.duration, 2 * b.duration)
            return d >= frame ? (cut - d / 2, cut + d / 2, false) : nil
        }
        let want = min(t.duration, a.duration, b.duration)
        let head = headRoom(b), tail = tailRoom(a)
        if head >= want { return (cut - want, cut, true) }
        if tail >= want { return (cut, cut + want, false) }
        let d = max(head, tail)
        guard d >= frame else { return nil }
        return head >= tail ? (cut - d, cut, true) : (cut, cut + d, false)
    }

    /// How transitions on either side of a clip change the way it's drawn.
    func transitionPlan(_ c: Clip) -> TransitionPlan {
        var plan = TransitionPlan()
        guard c.kind != .audio else { return plan }
        if let a = previous(touching: c), let span = transitionSpan(from: a, into: c), let kind = c.transitionIn?.kind {
            if kind == .dipToBlack {
                plan.reveal = TransitionEdge(start: c.start, end: span.end, kind: kind)
            } else {
                plan.reveal = TransitionEdge(start: span.start, end: span.end, kind: kind)
                if span.fromHead { plan.leadIn = c.start - span.start }
            }
        }
        if let b = next(touching: c), let span = transitionSpan(from: c, into: b), let kind = b.transitionIn?.kind {
            if kind == .dipToBlack {
                plan.conceal = TransitionEdge(start: span.start, end: c.end, kind: kind)
            } else if !span.fromHead {
                plan.tailOut = span.end - c.end
            }
        }
        return plan
    }

    // MARK: Gaps

    /// The empty stretch on a track around a time: from the end of the clip before (or the start of
    /// the timeline) to the start of the clip after. Nil if the time is on a clip or past the last one.
    func gap(on track: UUID, at t: Double) -> (start: Double, end: Double)? {
        let here = clips.filter { $0.trackID == track }
        guard !here.contains(where: { t >= $0.start && t < $0.end }) else { return nil }
        let before = here.filter { $0.end <= t + 1e-9 }.map(\.end).max() ?? 0
        guard let after = here.filter({ $0.start >= t - 1e-9 }).map(\.start).min(), after - before > 1e-6 else { return nil }
        return (before, after)
    }

    /// Pulls everything on a track from a time onward left by an amount, with linked clips on other
    /// tracks moving too. If something that isn't moving is in the way, it goes only as far as fits.
    /// Returns how far it moved.
    @discardableResult
    mutating func pullLeft(on track: UUID, from time: Double, by amount: Double) -> Double {
        guard !isLocked(track), amount > 1e-9 else { return 0 }
        let movers = unlocked(linked(Set(clips.filter { $0.trackID == track && $0.start >= time - 1e-6 }.map(\.id))))
        guard !movers.isEmpty else { return 0 }
        func moved(_ d: Double) -> [UUID: Clip] {
            var out: [UUID: Clip] = [:]
            for c in clips where movers.contains(c.id) { var m = c; m.start -= d; out[c.id] = m }
            return out
        }
        var d = amount
        if !fits(moved(d)) {
            var ok = 0.0, bad = d
            for _ in 0..<30 { let mid = (ok + bad) / 2; if fits(moved(mid)) { ok = mid } else { bad = mid } }
            d = snapFrame(ok) <= ok + 1e-9 ? snapFrame(ok) : ok
            if !fits(moved(d)) { d = ok }
        }
        guard d > 1e-9 else { return 0 }
        for (id, c) in moved(d) { if let i = index(of: id) { clips[i] = c } }
        return d
    }

    /// Closes every gap between clips on a track, so they run back to back from the first clip.
    mutating func closeAllGaps(on track: UUID) {
        for _ in 0..<500 {
            let here = clips.filter { $0.trackID == track }.sorted { $0.start < $1.start }
            guard let i = here.indices.dropLast().first(where: { here[$0 + 1].start - here[$0].end > 1e-6 }) else { return }
            let next = here[i + 1]
            let shift = next.start - here[i].end
            if pullLeft(on: track, from: next.start, by: shift) < 1e-9 { return }
        }
    }

    /// Breaks the link between the given clips and their partners.
    mutating func unlink(ids: Set<UUID>) {
        let all = linked(ids)
        for i in clips.indices where all.contains(clips[i].id) { clips[i].linkID = nil }
    }

    /// After files got shorter (saved over, re-exported): their clips that reach past the new end
    /// stop where it does, and any that start past it go.
    mutating func fitClips(toMedia ids: Set<UUID>) {
        var gone = Set<UUID>()
        for i in clips.indices {
            let c = clips[i]
            guard let id = c.assetID, ids.contains(id), let limit = sourceLimit(c), limit > 0,
                  c.sourceStart + c.sourceLength > limit + 1e-4 else { continue }
            if c.sourceStart >= limit - 1e-3 { gone.insert(c.id); continue }
            // Where on the timeline the clip reaches the file's end.
            var lo = c.start, hi = c.end
            for _ in 0..<40 {
                let m = (lo + hi) / 2
                if c.sourceTime(at: m) < limit { lo = m } else { hi = m }
            }
            clips[i].trimTail(to: lo)
        }
        clips.removeAll { gone.contains($0.id) }
    }

    mutating func sanitize() {
        let trackIDs = Set(videoTracks.map(\.id) + audioTracks.map(\.id))
        clips.removeAll { !trackIDs.contains($0.trackID) || $0.duration <= 1e-6 }
        for i in clips.indices {
            clips[i].start = max(0, clips[i].start)
            clips[i].clampFades()
            let length = clips[i].duration
            clips[i].transform?.zoom?.fit(length: length)
        }
        // The caption track goes with the last captioned clip (deleted, or its captions taken off): it could
        // never show anything again. Undo brings both back.
        if captions != nil, !clips.contains(where: { $0.captioned == true }) {
            captions = nil
            captionFixes = nil
        }
        refreshMulticamEdits()
    }
}

/// A cut inside a multicam clip where both sides continue from the same multicam clip.
struct MulticamThroughEdit: Hashable {
    var groupID: UUID
    /// The piece on the left of the cut, and the piece on its right.
    var left: UUID
    var right: UUID
    /// Where the cut is on the timeline.
    var time: Double
}

/// One stretch of a multicam clip that shows one picture angle and plays one set of sound angles.
/// `start` is in the multicam clip's own time, so moving or trimming the clip on the timeline leaves it alone.
struct MulticamEdit: Codable, Hashable {
    var start: Double
    var duration: Double
    var videoAngle: Int
    /// The sound angles playing here, in order. Several when several microphones are on at once.
    var audioAngles: [Int]
}

/// The level of a camera's sound that isn't the audible one in a group with every angle's sound on the timeline.
enum MulticamAudio {
    static let silentDB = -96.0
    static func isAudible(_ c: Clip) -> Bool { c.gainDB > -60 }
}

extension Project {
    /// The angle edits of a group, read from its clips: consecutive pieces on the same picture angle and
    /// the same audible sound make one edit.
    func derivedMulticamEdits(groupID: UUID) -> [MulticamEdit] {
        guard let g = multicamGroup(groupID) else { return [] }
        let pictures = clips.filter { $0.multicamGroupID == groupID && $0.kind == .video }.sorted { $0.start < $1.start }
        let sounds = clips.filter { $0.multicamGroupID == groupID && $0.kind == .audio }
        var edits: [MulticamEdit] = []
        for piece in pictures {
            let angle = piece.multicamAngle ?? 0
            // The group's own time: where this piece sits in the multicam clip, not on the timeline.
            let groupStart = piece.sourceStart - (g.syncOffsets.indices.contains(angle) ? g.syncOffsets[angle] : 0)
            let middle = piece.start + piece.duration / 2
            let audio: [Int]
            if g.allAngleAudio == true {
                audio = Array(Set(sounds.filter { $0.start <= middle && $0.end > middle && MulticamAudio.isAudible($0) }
                    .compactMap(\.multicamAngle))).sorted()
            } else {
                // Groups from before separate sound: the sound follows the picture.
                audio = [angle]
            }
            if var last = edits.last, abs(last.start + last.duration - groupStart) < 1e-6,
               last.videoAngle == angle, last.audioAngles == audio {
                last.duration += piece.duration
                edits[edits.count - 1] = last
            } else {
                edits.append(MulticamEdit(start: groupStart, duration: piece.duration, videoAngle: angle, audioAngles: audio))
            }
        }
        return edits
    }

    /// Writes each group's edit list from its clips. Called whenever the project is changed or opened.
    mutating func refreshMulticamEdits() {
        guard let groups = multicamGroups, !groups.isEmpty else { return }
        for i in groups.indices {
            let id = groups[i].id
            // Clips saved before the group's own time was kept: take it from where each clip shows.
            for j in clips.indices where clips[j].multicamGroupID == id && clips[j].kind == .video && clips[j].multicamCommon == nil {
                let angle = clips[j].multicamAngle ?? 0
                let offset = groups[i].syncOffsets.indices.contains(angle) ? groups[i].syncOffsets[angle] : 0
                clips[j].multicamCommon = clips[j].sourceStart - offset
            }
            for j in clips.indices where clips[j].multicamGroupID == id && clips[j].kind == .video && clips[j].multicamWindow == nil {
                clips[j].multicamWindow = UUID()
            }
            if groups[i].allAngleAudio == true {
                // The edit list is the truth for these groups; it's read from the clips only once, when first kept.
                if groups[i].edits == nil { multicamGroups![i].edits = derivedMulticamEdits(groupID: id) }
                harvestAngleLooks(groupID: id)
                rebuildMulticamClips(groupID: id)
            } else {
                multicamGroups![i].edits = derivedMulticamEdits(groupID: id)
            }
        }
    }

    /// Writes one group's pictures' corrections and volume back onto the angle they were made on, just
    /// before the clips are rebuilt. The rebuild gives every piece its angle's own look, so what the editor
    /// changed while one angle shows is remembered for it, and the next angle shows its own instead.
    mutating func harvestAngleLooks(groupID: UUID) {
        guard let gi = multicamGroups?.firstIndex(where: { $0.id == groupID && $0.allAngleAudio == true }) else { return }
        // The first time, the pictures decide what each angle's look is; after that only a change the
        // editor made (a picture that no longer matches its angle's stored look) is taken up.
        let seeding = multicamGroups![gi].angleLooks == nil
        var looks = multicamGroups![gi].angleLooks ?? [:]
        var updated = Set<Int>()
        var changed = false
        for c in clips where c.multicamGroupID == groupID && c.kind == .video
            && c.multicamAngle != nil && c.multicamCommon != nil {
            guard let a = c.multicamAngle, multicamGroups![gi].angleAssetIDs.indices.contains(a) else { continue }
            let look = AngleLook(grade: c.grade, transform: c.transform, gainDB: c.gainDB,
                                 fadeIn: c.fadeIn, fadeOut: c.fadeOut,
                                 fadeInCurve: c.fadeInCurve, fadeOutCurve: c.fadeOutCurve)
            if looks[a] == nil {
                looks[a] = look
                changed = true
            } else if !seeding && !updated.contains(a), looks[a] != look {
                looks[a] = look
                updated.insert(a)
                changed = true
            }
        }
        if changed { multicamGroups![gi].angleLooks = looks }
    }

    /// Makes a group's clips match its edit list. Each timeline clip is a window onto the multicam clip's own
    /// time: the list says which angle shows and plays at each point, and the window is cut to match. A clip
    /// that already exists keeps its id, so connected clips and settings stay attached.
    mutating func rebuildMulticamClips(groupID: UUID) {
        guard let g = multicamGroup(groupID), g.allAngleAudio == true, let edits = g.edits else { return }
        let old = clips.filter { $0.multicamGroupID == groupID }
        // A window is the set of pieces that share it; its extent is theirs. Each piece is a template for its own cut.
        var pieceKeys: [UUID] = []
        var piecesOf: [UUID: [Clip]] = [:]
        for o in old where o.kind == .video && o.multicamCommon != nil {
            let key = o.multicamWindow ?? o.id
            if piecesOf[key] == nil { pieceKeys.append(key) }
            piecesOf[key, default: []].append(o)
        }
        // Pieces that meet on the timeline and on the footage are one window. Where they don't (a piece was
        // removed, or the window was cut), each run is its own window.
        let windows: [Clip] = pieceKeys.flatMap { key -> [Clip] in
            guard let all = piecesOf[key]?.sorted(by: { $0.start < $1.start }), !all.isEmpty else { return [] }
            var runs: [[Clip]] = [[all[0]]]
            for piece in all.dropFirst() {
                let last = runs[runs.count - 1][runs[runs.count - 1].count - 1]
                let meets = abs(last.end - piece.start) < 1e-6
                    && abs((last.multicamCommon ?? 0) + last.duration - (piece.multicamCommon ?? 0)) < 1e-6
                if meets { runs[runs.count - 1].append(piece) } else { runs.append([piece]) }
            }
            return runs.enumerated().map { index, ps in
                let common = ps.compactMap(\.multicamCommon).min() ?? 0
                let end = ps.map { ($0.multicamCommon ?? 0) + $0.duration }.max() ?? common
                var window = ps[0]
                window.multicamWindow = index == 0 ? key : UUID()
                window.multicamCommon = common
                window.duration = end - common
                return window
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        var fresh: [Clip] = []
        let sorted = edits.sorted { $0.start < $1.start }
        // Pictures: the window, cut only where the list changes the picture angle.
        for w in windows {
            guard let wc = w.multicamCommon else { continue }
            for (a, b, angle) in Self.runs(sorted, from: wc, to: wc + w.duration, value: { $0.videoAngle })
            where g.angleAssetIDs.indices.contains(angle) {
                let (lo, hi) = clipped(a, b, angle: angle, group: g, assets: byID)
                guard hi - lo > 1e-6 else { continue }
                var piece = w
                piece.id = UUID()
                piece.start = w.start + (lo - wc)
                piece.duration = hi - lo
                piece.multicamCommon = lo
                piece.assetID = g.angleAssetIDs[angle]
                piece.multicamAngle = angle
                piece.sourceStart = max(0, lo + g.syncOffsets[angle])
                // The angle's own corrections and volume: a switch shows the new angle's look, not the old's.
                let look = g.angleLook(angle)
                piece.grade = look.grade
                piece.transform = look.transform
                piece.gainDB = look.gainDB
                piece.fadeIn = look.fadeIn
                piece.fadeOut = look.fadeOut
                piece.fadeInCurve = look.fadeInCurve
                piece.fadeOutCurve = look.fadeOutCurve
                piece.clampFades()
                fresh.append(piece)
            }
        }
        // Sound: each angle's sound across each window, on its own track, cut only where it turns on or off.
        for k in g.angleAssetIDs.indices where byID[g.angleAssetIDs[k]]?.hasAudio == true {
            ensureAudioTracks(k + 1)
            for w in windows {
                guard let wc = w.multicamCommon else { continue }
                for (a, b, audible) in Self.runs(sorted, from: wc, to: wc + w.duration, value: { $0.audioAngles.contains(k) }) {
                    let (lo, hi) = clipped(a, b, angle: k, group: g, assets: byID)
                    guard hi - lo > 1e-6 else { continue }
                    var piece = Clip(trackID: audioTracks[k].id, kind: .audio, assetID: g.angleAssetIDs[k],
                                     start: w.start + (lo - wc), duration: hi - lo)
                    piece.multicamGroupID = groupID
                    piece.multicamAngle = k
                    piece.multicamCommon = lo
                    piece.sourceStart = max(0, lo + g.syncOffsets[k] + (g.audioSyncOffsets?[k] ?? 0))
                    piece.gainDB = audible ? 0 : MulticamAudio.silentDB
                    fresh.append(piece)
                }
            }
        }
        // Keep the id of an old clip that the new one replaces on the same angle, where they overlap most.
        var used = Set<UUID>()
        for i in fresh.indices {
            let piece = fresh[i]
            var best: (id: UUID, overlap: Double)?
            for o in old where o.kind == piece.kind && o.multicamAngle == piece.multicamAngle && !used.contains(o.id) {
                let overlap = min(o.end, piece.end) - max(o.start, piece.start)
                if overlap > 1e-6, best == nil || overlap > best!.overlap { best = (o.id, overlap) }
            }
            if let best {
                fresh[i].id = best.id
                used.insert(best.id)
            }
        }
        clips.removeAll { $0.multicamGroupID == groupID }
        clips.append(contentsOf: fresh)
    }

    /// Adds or removes one angle's sound over a stretch of the group's own time. Sound stays on when it's
    /// on for part of the stretch: the stretch is turned on unless every part of it already plays.
    mutating func toggleAudioAngle(groupID: UUID, from: Double, to: Double, angle: Int) {
        setEdits(groupID: groupID, from: from, to: to, videoAngle: nil, audioAngles: nil)
        guard let gi = multicamGroups?.firstIndex(where: { $0.id == groupID }) else { return }
        var list = multicamGroups![gi].edits ?? []
        let inside = list.indices.filter { list[$0].start >= from - 1e-6 && list[$0].start < to - 1e-6 }
        guard !inside.isEmpty else { return }
        let allOn = inside.allSatisfy { list[$0].audioAngles.contains(angle) }
        for i in inside {
            if allOn {
                list[i].audioAngles.removeAll { $0 == angle }
            } else if !list[i].audioAngles.contains(angle) {
                list[i].audioAngles = (list[i].audioAngles + [angle]).sorted()
            }
        }
        multicamGroups![gi].edits = list
        setEdits(groupID: groupID, from: from, to: to, videoAngle: nil, audioAngles: nil)
    }

    /// The stretches of [from, to] (common time) where `value` is the same, as (start, end, value), from edits
    /// sorted by start. Neighbours with the same value are joined.
    static func runs<T: Equatable>(_ edits: [MulticamEdit], from: Double, to: Double,
                                   value: (MulticamEdit) -> T) -> [(Double, Double, T)] {
        var out: [(Double, Double, T)] = []
        for e in edits {
            let a = max(from, e.start)
            let b = min(to, e.start + e.duration)
            guard b - a > 1e-6 else { continue }
            let v = value(e)
            if let last = out.last, abs(last.1 - a) < 1e-6, last.2 == v {
                out[out.count - 1].1 = b
            } else {
                out.append((a, b, v))
            }
        }
        return out
    }

    /// The part of [a, b] (common time) that an angle's footage covers.
    private func clipped(_ a: Double, _ b: Double, angle: Int, group g: MulticamGroup, assets: [UUID: MediaAsset]) -> (Double, Double) {
        guard let covered = g.coverage(ofAngle: angle, assets: assets) else { return (0, 0) }
        return (max(a, covered.lowerBound), min(b, covered.upperBound))
    }

    /// After a cut on the timeline inside a multicam window, the pieces from the cut on belong to a new window.
    mutating func startWindow(after t: Double, from oldWindow: UUID, to newWindow: UUID) {
        for i in clips.indices where clips[i].multicamGroupID != nil && clips[i].kind == .video
            && clips[i].multicamWindow == oldWindow && clips[i].start >= t - 1e-6 {
            clips[i].multicamWindow = newWindow
        }
    }

    /// The cuts inside multicam clips where both sides continue from the same multicam clip: a blade the editor
    /// made, or an angle change. Each is the start of its right-hand piece.

    /// The label a multicam picture carries on the timeline: "V: <picture angle> | A: <sound angles>".
    func multicamLabel(for clip: Clip) -> String? {
        guard clip.kind == .video, let gid = clip.multicamGroupID, let g = multicamGroup(gid), g.allAngleAudio == true,
              let video = clip.multicamAngle, g.angleAssetIDs.indices.contains(video) else { return nil }
        let middle = (clip.multicamCommon ?? 0) + clip.duration / 2
        let sound = (g.edits ?? []).first { $0.start <= middle && middle < $0.start + $0.duration }?.audioAngles ?? []
        let names = sound.filter { g.angleAssetIDs.indices.contains($0) }.map { g.displayName($0) }
        return "V: \(g.displayName(video)) | A: \(names.isEmpty ? "none" : names.joined(separator: ", "))"
    }

    /// The bank sizes Final Cut's angle viewer offers: 2, 4, 9 or 16 angles shown at once.
    static let angleBankSizes = [2, 4, 9, 16]

    /// How many angles the angle viewer shows at once: the group's own setting, or the smallest of
    /// Final Cut's sizes that holds every angle.
    func angleBankSize(of group: MulticamGroup) -> Int {
        if let size = group.angleBankSize, Self.angleBankSizes.contains(size) { return size }
        return Self.angleBankSizes.first { $0 >= group.angleAssetIDs.count } ?? 16
    }

    /// How many banks the angles are laid out in when the viewer shows `angleBankSize(of:)` at a time.
    func angleBankCount(of group: MulticamGroup) -> Int {
        let size = angleBankSize(of: group)
        return max(1, (group.angleAssetIDs.count + size - 1) / size)
    }

    /// The angles each bank holds, in order, as global angle indices.
    func angleBankRanges(of group: MulticamGroup) -> [Range<Int>] {
        let size = angleBankSize(of: group)
        return (0..<angleBankCount(of: group)).map { $0 * size ..< min(($0 + 1) * size, group.angleAssetIDs.count) }
    }

    /// The angle a number key picks in `bank`: Final Cut's keys mean "angle N of the current bank",
    /// and a key with no angle behind it does nothing.
    func angleInBank(_ bank: Int, number n: Int, of group: MulticamGroup) -> Int? {
        let size = angleBankSize(of: group)
        guard n >= 1, n <= min(size, 9) else { return nil }
        let i = max(0, bank) * size + n - 1
        return i < group.angleAssetIDs.count ? i : nil
    }

    func multicamThroughEdits() -> [MulticamThroughEdit] {
        let pieces = clips.filter { $0.kind == .video && $0.multicamGroupID != nil && $0.multicamCommon != nil }
        var out: [MulticamThroughEdit] = []
        for l in pieces {
            for r in pieces where r.id != l.id && r.multicamGroupID == l.multicamGroupID && r.trackID == l.trackID
                && abs(l.end - r.start) < 1e-6
                && abs((l.multicamCommon ?? 0) + l.duration - (r.multicamCommon ?? 0)) < 1e-6 {
                out.append(MulticamThroughEdit(groupID: l.multicamGroupID ?? UUID(), left: l.id, right: r.id, time: r.start))
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    /// Joins the two sides of a through edit: the windows become one, and the angle edits at the cut take the
    /// left side's values, so the cut is gone. False when there's no through edit at `time`.
    @discardableResult
    mutating func rejoinThroughEdit(groupID: UUID, at time: Double) -> Bool {
        guard let through = multicamThroughEdits().first(where: { $0.groupID == groupID && abs($0.time - time) < 1e-6 }),
              let left = clips.first(where: { $0.id == through.left }),
              let right = clips.first(where: { $0.id == through.right }) else { return false }
        if let lw = left.multicamWindow, let rw = right.multicamWindow, lw != rw {
            for i in clips.indices where clips[i].multicamGroupID == groupID && clips[i].multicamWindow == rw {
                clips[i].multicamWindow = lw
            }
        }
        if let common = right.multicamCommon, let list = multicamGroup(groupID)?.edits,
           let before = list.first(where: { abs($0.start + $0.duration - common) < 1e-6 }),
           let after = list.first(where: { abs($0.start - common) < 1e-6 }) {
            setEdits(groupID: groupID, from: after.start, to: after.start + after.duration,
                     videoAngle: before.videoAngle, audioAngles: before.audioAngles)
        }
        return true
    }

    /// Rolls a through edit by `seconds`: the cut moves, and both sides keep their footage. False when there's
    /// no through edit at `time`, or a side would be too short.
    @discardableResult
    mutating func rollThroughEdit(groupID: UUID, at time: Double, by seconds: Double) -> Bool {
        guard let through = multicamThroughEdits().first(where: { $0.groupID == groupID && abs($0.time - time) < 1e-6 }),
              let li = clips.firstIndex(where: { $0.id == through.left }),
              let ri = clips.firstIndex(where: { $0.id == through.right }) else { return false }
        let left = clips[li], right = clips[ri]
        let shortest = 1 / fps
        guard left.duration + seconds >= shortest, right.duration - seconds >= shortest else { return false }
        if left.multicamWindow != right.multicamWindow {
            // Two windows: the left one ends later and the right one starts later, on the same footage.
            clips[li].duration += seconds
            clips[ri].start += seconds
            clips[ri].duration -= seconds
            clips[ri].multicamCommon = (right.multicamCommon ?? 0) + seconds
        } else {
            // An angle change inside one window: move the edit boundary in the group's own time.
            moveEditBoundary(groupID: groupID, at: right.multicamCommon ?? 0, by: seconds)
        }
        return true
    }

    private mutating func moveEditBoundary(groupID: UUID, at common: Double, by seconds: Double) {
        guard let gi = multicamGroups?.firstIndex(where: { $0.id == groupID }), var list = multicamGroups![gi].edits,
              let i = list.firstIndex(where: { abs($0.start + $0.duration - common) < 1e-6 }),
              let j = list.firstIndex(where: { abs($0.start - common) < 1e-6 }) else { return }
        list[i].duration += seconds
        list[j].start += seconds
        list[j].duration -= seconds
        multicamGroups![gi].edits = list
    }

    /// Covers any part of [from, to] that no edit covers yet with picture from `angle`, so a new window onto
    /// the group shows something everywhere it reaches.
    mutating func coverEdits(groupID: UUID, from fromTime: Double, to toTime: Double, angle: Int, sound: [Int]) {
        let from = fromTime + 0, to = toTime + 0
        guard let gi = multicamGroups?.firstIndex(where: { $0.id == groupID }), to > from else { return }
        var edits = multicamGroups![gi].edits ?? []
        var cursor = from
        var gaps: [(Double, Double)] = []
        for e in edits.sorted(by: { $0.start < $1.start }) where e.start + e.duration > cursor {
            if e.start > cursor + 1e-6 { gaps.append((cursor, min(e.start, to))) }
            cursor = max(cursor, e.start + e.duration)
            if cursor >= to { break }
        }
        if cursor < to - 1e-6 { gaps.append((cursor, to)) }
        for (a, b) in gaps where b - a > 1e-6 {
            edits.append(MulticamEdit(start: a, duration: b - a, videoAngle: angle, audioAngles: sound))
        }
        multicamGroups![gi].edits = edits.sorted { $0.start < $1.start }
    }

    /// Sets the picture angle and/or the sound angles over a stretch of the group's own time, cutting the
    /// list at its edges. Neighbours that end up the same are joined.
    mutating func setEdits(groupID: UUID, from fromTime: Double, to toTime: Double, videoAngle: Int?, audioAngles: [Int]?) {
        let from = fromTime + 0, to = toTime + 0
        guard let gi = multicamGroups?.firstIndex(where: { $0.id == groupID }) else { return }
        var list = multicamGroups![gi].edits ?? []
        for x in [from, to] {
            guard let i = list.firstIndex(where: { $0.start < x - 1e-6 && $0.start + $0.duration > x + 1e-6 }) else { continue }
            let e = list[i]
            var left = e
            left.duration = x - e.start
            var right = e
            right.start = x
            right.duration = e.start + e.duration - x
            list[i] = left
            list.insert(right, at: i + 1)
        }
        for i in list.indices where list[i].start >= from - 1e-6 && list[i].start < to - 1e-6 {
            if let videoAngle { list[i].videoAngle = videoAngle }
            if let audioAngles { list[i].audioAngles = audioAngles }
        }
        var joined: [MulticamEdit] = []
        for e in list {
            if var last = joined.last, abs(last.start + last.duration - e.start) < 1e-6,
               last.videoAngle == e.videoAngle, last.audioAngles == e.audioAngles {
                last.duration += e.duration
                joined[joined.count - 1] = last
            } else {
                joined.append(e)
            }
        }
        multicamGroups![gi].edits = joined
    }

    /// The time span a group's segments cover, and the common-timeline time at its start.
    func groupSpan(groupID: UUID) -> (start: Double, end: Double, common: Double)? {
        let segments = clips.filter { $0.multicamGroupID == groupID && $0.kind == .video }
        guard let first = segments.min(by: { $0.start < $1.start }), let end = segments.map(\.end).max(),
              let g = multicamGroup(groupID) else { return nil }
        let angle = first.multicamAngle ?? 0
        guard g.syncOffsets.indices.contains(angle) else { return nil }
        return (first.start, end, first.sourceStart - g.syncOffsets[angle])
    }

    mutating func ensureAudioTracks(_ count: Int) {
        while audioTracks.count < count { audioTracks.append(Track(kind: .audio)) }
    }

    /// A camera's sound for a master audio angle: `duration` seconds of the common timeline from `common`,
    /// placed at `start` and clipped to the footage that camera has. Lands on audio track `track`.
    func masterAudioClip(groupID: UUID, angle: Int, track: Int, start: Double, duration: Double, common: Double) -> Clip? {
        guard let g = multicamGroup(groupID), g.angleAssetIDs.indices.contains(angle),
              audioTracks.indices.contains(track) else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        var lo = common
        var hi = common + duration
        if let covered = g.coverage(ofAngle: angle, assets: byID) {
            lo = max(lo, covered.lowerBound)
            hi = min(hi, covered.upperBound)
        }
        guard hi - lo > 1e-6 else { return nil }
        var clip = Clip(trackID: audioTracks[track].id, kind: .audio, assetID: g.angleAssetIDs[angle],
                        start: start + (lo - common), duration: hi - lo)
        clip.sourceStart = max(0, lo + g.syncOffsets[angle] + (g.audioSyncOffsets?[angle] ?? 0))
        clip.multicamGroupID = groupID
        clip.multicamAngle = angle
        return clip
    }

    /// Adds a camera to a group at the end of its order.
    mutating func appendMulticamAngle(groupID: UUID, asset: MediaAsset, offset: Double, confidence: Double) {
        guard let gi = multicamGroups?.firstIndex(where: { $0.id == groupID }) else { return }
        multicamGroups![gi].angleAssetIDs.append(asset.id)
        multicamGroups![gi].syncOffsets.append(offset)
        if multicamGroups![gi].audioSyncOffsets != nil { multicamGroups![gi].audioSyncOffsets!.append(0) }
        if multicamGroups![gi].angleNames != nil { multicamGroups![gi].angleNames!.append(asset.name) }
        var confidences = multicamGroups![gi].syncConfidence ?? Array(repeating: 1, count: multicamGroups![gi].angleAssetIDs.count - 1)
        confidences.append(confidence)
        multicamGroups![gi].syncConfidence = confidences
    }

    /// Moves the source of every clip showing `angle` (or only its sound, or only its picture) by
    /// `seconds`. A clip that would reach before its media starts loses its head instead, so the
    /// footage stays in step with the rest of the timeline.
    mutating func shiftMulticamSource(groupID: UUID, angle: Int, by seconds: Double, audio: Bool?) {
        // In an all-angle group the clips follow the offsets: the rebuild moves them.
        guard multicamGroup(groupID)?.allAngleAudio != true else { return }
        for i in clips.indices where clips[i].multicamGroupID == groupID && (clips[i].multicamAngle ?? 0) == angle {
            if let audio, (clips[i].kind == .audio) != audio { continue }
            let target = clips[i].sourceStart + seconds
            if target < 0 {
                // Source seconds before the media start, as timeline seconds at this clip's speed.
                let cut = min(-target / max(clips[i].speed, 1e-6), max(0, clips[i].duration - 1e-6))
                let start = clips[i].start
                clips[i].sourceStart = target
                clips[i].trimHead(to: start + cut)
            } else {
                clips[i].sourceStart = target
            }
        }
    }
}

// MARK: - Helpers

/// How times are shown (Settings > General): full timecode with frames, or plain minutes and seconds.
enum TimeStyle: String, CaseIterable, Identifiable {
    case timecode, simple
    var id: Self { self }
    static let key = "timeStyle"
    static var current: TimeStyle { UserDefaults.standard.string(forKey: key).flatMap(TimeStyle.init(rawValue:)) ?? .timecode }
}

enum Timecode {
    /// A time as the person chose to see times: "00:00:05:15", or "0:05.50".
    static func string(_ t: Double, fps: Double) -> String {
        TimeStyle.current == .simple ? simple(t) : full(t, fps: fps)
    }

    /// Minutes, seconds and hundredths ("0:05.50"), with hours when there are any ("1:02:05.50").
    static func simple(_ t: Double) -> String {
        let cs = Int((max(0, t) * 100).rounded())
        let c = cs % 100, secs = cs / 100
        let s = secs % 60, m = (secs / 60) % 60, h = secs / 3600
        return h > 0 ? String(format: "%d:%02d:%02d.%02d", h, m, s, c) : String(format: "%d:%02d.%02d", m, s, c)
    }

    static func full(_ t: Double, fps: Double) -> String {
        let f = max(1, Int(fps.rounded()))
        let total = Int((max(0, t) * fps).rounded())
        let frames = total % f
        let secs = total / f
        let s = secs % 60, m = (secs / 60) % 60, h = secs / 3600
        return String(format: "%02d:%02d:%02d:%02d", h, m, s, frames)
    }

    /// Reads a typed timecode. "1:02:03" counts from the right (frames, seconds, minutes, hours);
    /// plain digits are read in pairs from the right, so "1000" is 10 seconds.
    /// With simple times, a typed "0:05.50" or "1:05" is minutes and seconds (the way they're shown).
    static func parse(_ s: String, fps: Double) -> Double? {
        let f = max(1, Int(fps.rounded()))
        let text = s.trimmingCharacters(in: .whitespaces)
        if TimeStyle.current == .simple, text.range(of: #"^\d+(:\d{1,2}){0,2}(\.\d+)?$"#, options: .regularExpression) != nil {
            let parts = text.split(separator: ":").map { Double($0) ?? 0 }
            return parts.reduce(0) { $0 * 60 + $1 }
        }
        var parts: [Int] = []
        if text.contains(where: { ":;.".contains($0) }) {
            let comps = text.split(whereSeparator: { ":;.".contains($0) }).map(String.init)
            guard !comps.isEmpty, comps.count <= 4 else { return nil }
            for c in comps {
                guard let v = Int(c), v >= 0 else { return nil }
                parts.append(v)
            }
        } else {
            guard !text.isEmpty, text.allSatisfy(\.isNumber), text.count <= 8 else { return nil }
            var digits = Array(text)
            while !digits.isEmpty {
                let pair = digits.suffix(2)
                parts.insert(Int(String(pair)) ?? 0, at: 0)
                digits.removeLast(pair.count)
            }
        }
        let r = Array(parts.reversed()) + [0, 0, 0, 0]
        let frames = ((r[3] * 60 + r[2]) * 60 + r[1]) * f + r[0]
        return Double(frames) / fps
    }

    static func short(_ t: Double) -> String {
        let secs = Int(max(0, t).rounded())
        let s = secs % 60, m = (secs / 60) % 60, h = secs / 3600
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

func dbToLinear(_ db: Double) -> Double {
    db <= -59.5 ? 0 : pow(10, db / 20)
}

func formatDB(_ db: Double) -> String {
    if db <= -59.5 { return "−∞ dB" }
    let v = (db * 10).rounded() / 10
    return (v > 0 ? "+" : v < 0 ? "−" : "") + String(format: "%.1f dB", abs(v))
}
