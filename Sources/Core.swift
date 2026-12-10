// Shared model: settings, talks, persistence, small helpers.

import AppKit
import Combine

let appLabel = "land.bfer.spot"
let homeDir = FileManager.default.homeDirectoryForCurrentUser
/// Where settings, talks and runs are kept. SPOT_HOME points it somewhere else, which is how
/// `spot showcase` runs on made-up data without touching the real thing.
let supportDir = ProcessInfo.processInfo.environment["SPOT_HOME"].map { URL(fileURLWithPath: $0) }
    ?? homeDir.appendingPathComponent("Library/Application Support/Spot")
let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
let lockURL = cacheDir.appendingPathComponent("\(appLabel).lock")
let stateURL = cacheDir.appendingPathComponent("\(appLabel).state")
let logURL = homeDir.appendingPathComponent("Library/Logs/spot.log")
let agentURL = homeDir.appendingPathComponent("Library/LaunchAgents/\(appLabel).plist")

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("\(f.string(from: Date())) \(s)")
}

func mmss(_ seconds: Double) -> String {
    let s = Int(abs(seconds).rounded(.down))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - Choices

protocol Choice: CaseIterable, Identifiable, Hashable, Codable, RawRepresentable where RawValue == String {
    var title: String { get }
}
extension Choice { var id: String { rawValue } }

enum PointerMode: String, Choice {
    case laser, spotlight, ring, lens, zoom, frame, line, cross
    var title: String {
        switch self {
        case .laser: return "Laser"
        case .spotlight: return "Spotlight"
        case .ring: return "Ring"
        case .lens: return "Zoom lens"
        case .zoom: return "Full zoom"
        case .frame: return "Frame"
        case .line: return "Line"
        case .cross: return "Crosshair"
        }
    }
    /// Stays on screen after the button is released, until the slide changes.
    var sticks: Bool { self == .frame }
    /// Styles that magnify a live copy of the screen, and so need screen capture.
    var magnifies: Bool { self == .lens || self == .zoom }
}

enum FrameCover: String, Choice {
    case white, black, dim
    var title: String {
        switch self {
        case .white: return "White"
        case .black: return "Black"
        case .dim: return "Dimmed"
        }
    }
}

enum HoldAction: String, Choice {
    case none, draw, jump, blackout, toggleCursor, volume, clock, endTalk, pinZoom, pinFull, cyclePointer
    var title: String {
        switch self {
        case .none: return "Do nothing"
        case .pinZoom: return "Zoom lens, hands-free, on or off"
        case .pinFull: return "Full zoom, hands-free, on or off"
        case .cyclePointer: return "Switch pointer style"
        case .draw: return "Draw on the screen"
        case .jump: return "Jump to a slide (move left or right to dial)"
        case .blackout: return "Black out the screen"
        case .toggleCursor: return "Show or hide the cursor"
        case .volume: return "Volume (hold and tilt)"
        case .clock: return "Pause or resume the clock"
        case .endTalk: return "End the talk, start feedback"
        }
    }
}

extension HoldAction {
    /// Works by moving the remote while the button is held. Such an action starts once the
    /// remote has moved, which leaves a hold-and-release without moving free for something else.
    var needsMotion: Bool { self == .draw || self == .jump || self == .volume }
}

/// What a short hold does when the remote is kept still.
enum StillAction: String, Choice {
    case none, timeCheck, blackout, toggleCursor, endTalk
    var title: String {
        switch self {
        case .none: return "Do nothing"
        case .timeCheck: return "Buzz the minutes left"
        case .blackout: return "Black out the screen"
        case .toggleCursor: return "Show or hide the cursor"
        case .endTalk: return "End the talk, start feedback"
        }
    }
}

enum DoubleAction: String, Choice {
    case none, zoomSwap, cyclePointer, blackout, toggleCursor, pinZoom, pinFull
    var title: String {
        switch self {
        case .none: return "Do nothing"
        case .zoomSwap: return "Laser or zoom lens (hold to show)"
        case .pinZoom: return "Zoom lens, hands-free, on or off"
        case .pinFull: return "Full zoom, hands-free, on or off"
        case .cyclePointer: return "Switch pointer style"
        case .blackout: return "Black out the screen"
        case .toggleCursor: return "Show or hide the cursor"
        }
    }
}

/// The speech-to-text model for transcripts. Automatic means Cohere Transcribe when it is
/// set up (get-cohere.sh), and Whisper otherwise.
enum Engine: String, Choice {
    case auto, cohere, whisper
    var title: String {
        switch self {
        case .auto: return "Automatic"
        case .cohere: return "Cohere Transcribe"
        case .whisper: return "Whisper"
        }
    }
}

enum Ownership: String, Choice {
    case presenting, always, never
    var title: String {
        switch self {
        case .presenting: return "While presenting"
        case .always: return "Always"
        case .never: return "Never (leave it to Logi Options+)"
        }
    }
}

enum NavKeys: String, Choice {
    case native, page, vertical, space
    var title: String {
        switch self {
        case .native: return "Right / Left arrows (built in)"
        case .page: return "Page Down / Page Up"
        case .vertical: return "Down / Up arrows"
        case .space: return "Space / Left arrow"
        }
    }
    /// Virtual key codes for (next, back). Nil means the remote types them itself.
    var codes: (CGKeyCode, CGKeyCode)? {
        switch self {
        case .native: return nil
        case .page: return (121, 116)
        case .vertical: return (125, 126)
        case .space: return (49, 123)
        }
    }
}

// MARK: - Settings

struct Settings: Codable, Equatable {
    var pointerMode = PointerMode.laser
    var pointerColor = "#FF2D21"
    var pointerSize = 16.0
    var spotlightRadius = 150.0
    var dimOpacity = 0.6
    var trail = true
    var pointerSpeed = 1.0
    var steadiness = 0.45
    var cursorFollows = true
    var audienceScreen = "auto"
    /// Styles a double-click steps through.
    var cycle: [PointerMode] = [.laser, .spotlight, .lens]
    var zoomFactor = 2.5
    var lensSize = 340.0
    /// Darken everything outside the lens.
    var lensDim = false
    /// Seconds a zoom stays up after the button is released.
    var zoomLinger = 0.0
    /// The frame style: a box that stays open on part of the slide while the rest is covered.
    var frameWidth = 620.0
    var frameHeight = 340.0
    var frameCover = FrameCover.white
    /// Fit the frame to the figure or block of text under the pointer.
    var frameSnap = true
    /// The narrowest gap that separates two panels, as a percentage of the screen's width.
    var frameSnapGap = 1.2
    /// The line style: the height of the band left clear.
    var lineHeight = 56.0

    var holdNext = HoldAction.draw
    var holdBack = HoldAction.jump
    var holdNextStill = StillAction.timeCheck
    var holdBackStill = StillAction.blackout
    var doubleClick = DoubleAction.zoomSwap
    var navKeys = NavKeys.native
    var inkFade = 4.0
    var inkWidth = 5.0

    var hideCursor = true
    var revealOnMouse = true
    var keepAwake = true
    /// Switch Do Not Disturb on for the session.
    var doNotDisturb = true
    var armedStart = true
    var showHUD = true
    var hudOnSingleScreen = false
    var menuBarTimer = true
    var ownership = Ownership.presenting
    /// Practice mode: sessions are recorded (audio and timings) for review afterwards.
    var practice = false
    /// The day recording was switched on. Unless `recordAlways` is set it switches itself
    /// off the next day, so a real talk is not recorded because of last night's rehearsal.
    var practiceDay = ""
    /// Keep recording every session until it is switched off by hand.
    var recordAlways = false
    /// Transcribe a practice run as soon as it ends, instead of on request.
    var autoTranscribe = false
    /// Which speech-to-text model turns a recording into words.
    var engine = Engine.auto
    /// When transcribing, also tell the voices apart (needs the nemo-speech program).
    var labelVoices = true
    /// Path of the Whisper model file. Empty means the largest one found.
    var whisperModel = ""
    var whisperLanguage = "en"
    /// Start and stop a session by itself when Figma enters and leaves present mode.
    var autoSession = true
    var startShortcut = ""
    var stopShortcut = ""
    var buzzStrength = 128.0
    /// Strength of the soft taps of a time check.
    var tapStrength = 60.0
    var selectedTalk: UUID?

    static func load(from url: URL) -> Settings {
        (try? Data(contentsOf: url)).flatMap { lenient($0, fallback: Settings()) } ?? Settings()
    }
}

/// Decode a saved object, filling keys it lacks from `fallback`, so adding a field to a
/// type never wipes a file written by an older build.
func lenient<T: Codable>(_ data: Data, fallback: T) -> T? {
    guard let over = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return lenient(over, fallback: fallback)
}

func lenient<T: Codable>(_ over: [String: Any], fallback: T) -> T? {
    guard let enc = try? JSONEncoder().encode(fallback),
          var base = try? JSONSerialization.jsonObject(with: enc) as? [String: Any] else { return nil }
    for (k, v) in over { base[k] = v }
    guard let merged = try? JSONSerialization.data(withJSONObject: base) else { return nil }
    return try? JSONDecoder().decode(T.self, from: merged)
}

// MARK: - Talks

/// A stretch of the talk with its own time budget, shared evenly by its slides.
struct TalkSection: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = "Section"
    var lastSlide = 1
    var minutes = 5.0
}

struct Talk: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = "New talk"
    var targetMinutes = 10.0
    /// Optional sections, each ending on a slide. When there are any, they set the last
    /// slide and the length of the talk between them.
    var sections: [TalkSection] = []
    /// The Figma deck this talk belongs to (the key in its URL), so presenting that deck
    /// picks this talk. Empty means any deck.
    var figmaKey = ""
    var figmaName = ""
    /// Buzz when this many minutes remain.
    var cueMinutes: [Double] = [5, 1]
    /// Nudge when this many seconds behind the rehearsed pace.
    var nudgeSeconds = 15.0
    /// Rehearsal: seconds on the clock at each press of Next.
    var steps: [Double] = []
    var rehearsedDuration = 0.0
    /// Stretch or squeeze the rehearsal so it ends exactly at the target length.
    var scaleToTarget = true
    /// The rehearsal is indexed by slide number (entry k is when slide k + 1 was left)
    /// instead of by presses of Next.
    var rehearsedBySlide = false
    /// The last slide of the talk proper. Slides after it (backup, questions) are not
    /// paced. 0 means the whole deck.
    var mainSlides = 0

    var orderedSections: [TalkSection] { sections.sorted { $0.lastSlide < $1.lastSlide } }
    var target: Double { sections.isEmpty ? targetMinutes * 60 : sections.reduce(0) { $0 + $1.minutes } * 60 }
    /// The last slide that is paced.
    var lastSlide: Int { sections.isEmpty ? mainSlides : (sections.map { $0.lastSlide }.max() ?? 0) }

    func section(forSlide n: Int) -> TalkSection? { orderedSections.first { n <= $0.lastSlide } }

    /// Seconds allowed for each paced slide, first slide first. `total` is the size of
    /// the deck, used when the talk does not say where it ends.
    func allotments(total: Int?) -> [Double]? {
        if !sections.isEmpty {
            var out: [Double] = []
            var done = 0
            for s in orderedSections where s.lastSlide > done {
                let n = s.lastSlide - done
                out += Array(repeating: s.minutes * 60 / Double(n), count: n)
                done = s.lastSlide
            }
            return out.isEmpty ? nil : out
        }
        let n = mainSlides > 0 ? mainSlides : (total ?? 0)
        guard n > 0, target > 0 else { return nil }
        return Array(repeating: target / Double(n), count: n)
    }
    var hasRehearsal: Bool { !steps.isEmpty && rehearsedDuration > 0 }
    var scale: Double { scaleToTarget && rehearsedDuration > 0 ? target / rehearsedDuration : 1 }

    /// When the rehearsal arrived at step `i` (0 is the opening slide).
    func arrive(_ i: Int) -> Double { i <= 0 ? 0 : steps[min(i, steps.count) - 1] * scale }
    /// When the rehearsal left step `i`.
    func leave(_ i: Int) -> Double { i < steps.count ? steps[max(i, 0)] * scale : max(target, rehearsedDuration * scale) }
}

/// What the clock is compared against: for each position in the talk, when you should
/// arrive at it and when you should leave it.
struct Plan {
    var count: Int
    var bySlide: Bool
    var arrive: (Int) -> Double
    var leave: (Int) -> Double
}

extension Talk {
    /// A rehearsal wins when there is one. Otherwise, with a slide number to go on, the
    /// plan is a budget per slide: from the sections, or the talk's length split evenly.
    func plan(slideKnown: Bool, total: Int?) -> Plan? {
        if hasRehearsal {
            return Plan(count: steps.count + 1, bySlide: rehearsedBySlide && slideKnown, arrive: arrive, leave: leave)
        }
        guard slideKnown, let allot = allotments(total: total) else { return nil }
        var edges = [0.0]
        for a in allot { edges.append(edges[edges.count - 1] + a) }
        let n = allot.count
        return Plan(count: n, bySlide: true,
                    arrive: { edges[min(max($0, 0), n)] },
                    leave: { edges[min(max($0, 0) + 1, n)] })
    }
}

/// A change of position during a run. `t` counts seconds from the start of the session
/// by the wall clock, so it lines up with a recording even when the talk's clock was paused.
struct RunEvent: Codable, Equatable {
    var t: Double
    var position: Int
}

struct RunRecord: Codable, Equatable, Identifiable {
    var id = UUID()
    var date = Date()
    var talk: UUID?
    var talkName = ""
    var mode = "presenting"
    var target = 0.0
    var steps: [Double] = []
    var duration = 0.0
    var bySlide = false
    /// Seconds spent at each position (slide 1 first), and what the plan allowed for each.
    var slideSeconds: [Double] = []
    var planSeconds: [Double] = []
    /// Positions are Figma slide numbers; otherwise they are presses of Next.
    var positionsAreSlides = false
    /// Every change of position, and when the clock first started (-1 if it never did),
    /// both in seconds from the start of the session.
    var events: [RunEvent] = []
    var clockStart = -1.0
    /// When the talk ended and the discussion began, in seconds from the start of the
    /// session (-1 if the session simply stopped).
    var talkEnd = -1.0
    var wallDuration = 0.0
    /// A practice run: its folder (see Report.swift), and how long after the start of the
    /// session the recording began.
    var practice = false
    var folder = ""
    var audioOffset = 0.0
}

final class Store: ObservableObject {
    static let shared = Store()
    private let settingsURL = supportDir.appendingPathComponent("settings.json")
    private let talksURL = supportDir.appendingPathComponent("talks.json")
    private let runsURL = supportDir.appendingPathComponent("runs.json")

    @Published var settings: Settings { didSet { if settings != oldValue { write(settings, settingsURL) } } }
    @Published var talks: [Talk] { didSet { if talks != oldValue { write(talks, talksURL) } } }
    /// Past sessions, oldest first, for the review.
    @Published var runs: [RunRecord] { didSet { if runs != oldValue { write(runs, runsURL) } } }
    var lastRun: RunRecord? { runs.last }

    func add(_ run: RunRecord) {
        // Ignore accidental starts, but never drop a run that has a real recording.
        guard run.duration >= 5 || (!run.folder.isEmpty && run.wallDuration >= 30) else { return }
        runs = Array((runs + [run]).suffix(40))
    }

    private init() {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        settings = Settings.load(from: settingsURL)
        let saved = (try? Data(contentsOf: talksURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        talks = saved.compactMap { lenient($0, fallback: Talk()) }
        let past = (try? Data(contentsOf: runsURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        runs = past.compactMap { lenient($0, fallback: RunRecord()) }
    }

    private func write<T: Encodable>(_ value: T, _ url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(value).write(to: url, options: .atomic)
    }

    var selectedTalk: Talk? { talks.first { $0.id == settings.selectedTalk } }

    func update(_ talk: Talk) {
        if let i = talks.firstIndex(where: { $0.id == talk.id }) { talks[i] = talk } else { talks.append(talk) }
    }
}

// MARK: - Colour

extension NSColor {
    convenience init(hex: String) {
        var v: UInt64 = 0
        Scanner(string: hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&v)
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    var hex: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)),
                      Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}

// MARK: - Screens

enum Screens {
    /// The display is being mirrored, to a projector for instance, so whatever is on it is
    /// in front of an audience.
    static func mirrored(_ s: NSScreen) -> Bool {
        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
        return CGDisplayIsInMirrorSet(n.uint32Value) != 0
    }

    static func isBuiltIn(_ s: NSScreen) -> Bool {
        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
        return CGDisplayIsBuiltin(n.uint32Value) != 0
    }

    /// The screen the audience sees: an external display when there is one.
    static func audience(_ setting: String) -> NSScreen? {
        let all = NSScreen.screens
        if setting != "auto", let named = all.first(where: { $0.localizedName == setting }) { return named }
        if all.count > 1, let ext = all.first(where: { !isBuiltIn($0) }) { return ext }
        return NSScreen.main ?? all.first
    }

    /// A screen only the presenter sees, if there is one.
    static func presenter(_ setting: String) -> NSScreen? {
        let aud = audience(setting)
        let others = NSScreen.screens.filter { $0 != aud }
        return others.first(where: isBuiltIn) ?? others.first
    }
}
