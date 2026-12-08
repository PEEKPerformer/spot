// The presenting clock: elapsed time, where you are in the talk, how that compares with
// the plan, and when the remote should buzz.
//
// Where you are comes from one of two places:
//   the slide number   read live from Figma (see Figma.swift). This is the good one: it
//                      survives jumping around, and needs no rehearsal.
//   the press count    how many times Next has been pressed, for apps Spot cannot read.
// What you are compared against is a Plan (see Core.swift): a time budget per slide, from
// sections, an even split, or the timings of a rehearsal.
//
// Nothing here touches the remote, the screen or Figma, and time comes in through `now`,
// so the whole file can be exercised by the tests in Tests/.

import Foundation
import Combine

final class Session: ObservableObject {
    enum Mode: String { case idle, presenting, rehearsing }

    @Published private(set) var mode = Mode.idle
    /// False while armed (waiting for the first press) or paused.
    @Published private(set) var running = false
    @Published private(set) var elapsed = 0.0
    /// Net presses of Next.
    @Published private(set) var step = 0
    /// The slide Figma is on, 1-based, and the size of the deck when presenting.
    @Published private(set) var slide: Int?
    @Published private(set) var slideTotal: Int?
    /// Seconds behind (+) or ahead (-) of the plan. Nil without a plan or past its end.
    @Published private(set) var pace: Double?
    @Published private(set) var talk: Talk?
    @Published var notice = ""
    /// Things worth knowing before the talk starts (low battery, no Figma, one display).
    @Published var warnings: [String] = []

    var onBuzz: ((Buzz) -> Void)?
    static let armedNotice = "The clock starts at the first slide change, or hold Next"

    private let now: () -> Date
    /// When the session started, by the wall clock.
    private(set) var began: Date?
    private var events: [RunEvent] = []
    private var clockStart = -1.0
    private var inPresentMode = false
    /// The talk is over and the room is discussing it: the clock is frozen, nothing buzzes,
    /// and slide changes are still noted so the recording can be cut by slide.
    @Published private(set) var feedback = false
    /// Seconds since the talk ended.
    @Published private(set) var feedbackElapsed = 0.0
    private var talkEnd = -1.0
    private var reachedLast = false
    /// Set by the app while the microphone is recording this session.
    @Published var recording = false
    private var banked = 0.0            // time accumulated before the last pause
    private var resumed: Date?
    private var advances: [Double] = []
    private var arrivals: [Int: Double] = [:]   // slide number -> clock when first reached
    private var dwell: [Int: Double] = [:]      // position -> seconds spent there
    private var accounted = 0.0                 // clock up to which dwell has been credited
    private var firedCues = Set<Double>()
    private var timeUpFired = false
    private var nudgeLevel = 0
    private var nudgedAt = -Double.infinity     // the talk clock at the last pace nudge
    private var furthest = -1                   // the last position a nudge was considered for
    private var timer: Timer?

    init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    var active: Bool { mode != .idle }
    /// True until the clock has been started for the first time.
    var armed: Bool { active && !running && elapsed == 0 }
    var remaining: Double? { talk.map { $0.target - elapsed } }

    var plan: Plan? { talk?.plan(slideKnown: slide != nil, total: slideTotal) }
    /// Zero-based position in the plan.
    var position: Int {
        if let p = plan, p.bySlide, let s = slide { return s - 1 }
        if plan == nil, let s = slide { return s - 1 }
        return step
    }
    /// True once you are past the last slide the plan covers (backup slides, questions).
    var pastEnd: Bool { plan.map { position >= $0.count } ?? false }

    /// The position the plan expects by now, 1-based.
    var expected: Int? {
        guard mode == .presenting, running, let p = plan else { return nil }
        return ((0..<p.count).first { p.leave($0) > elapsed } ?? p.count - 1) + 1
    }

    /// Seconds you can stay on this slide before falling behind. Negative once behind.
    var slack: Double? {
        guard mode == .presenting, running, let p = plan, position < p.count else { return nil }
        return p.leave(position) - elapsed
    }

    var positionText: String {
        if let s = slide {
            if let p = plan, p.bySlide { return s > p.count ? "Slide \(s), past the talk" : "Slide \(s) of \(p.count)" }
            return slideTotal.map { "Slide \(s) of \($0)" } ?? "Slide \(s)"
        }
        if let p = plan { return "Step \(min(step + 1, p.count)) of \(p.count)" }
        return step > 0 ? "Step \(step + 1)" : ""
    }

    /// The section of the talk the current slide belongs to, when the talk has sections.
    var sectionText: String {
        guard let s = slide, let sec = talk?.section(forSlide: s) else { return "" }
        return sec.name
    }

    var paceText: String {
        guard let p = pace else { return "" }
        if abs(p) < 3 { return "On pace" }
        return p > 0 ? "\(mmss(p)) behind" : "\(mmss(p)) ahead"
    }

    // MARK: lifecycle

    func start(_ mode: Mode, talk: Talk?, armed: Bool) {
        guard mode != .idle else { return }
        self.mode = mode
        self.talk = talk
        banked = 0; resumed = nil; elapsed = 0; step = 0; pace = nil
        advances = []; arrivals = [:]; dwell = [:]; accounted = 0
        firedCues = []; timeUpFired = false; nudgeLevel = 0; nudgedAt = -.infinity; furthest = -1
        began = now(); events = []; clockStart = -1; recording = false
        feedback = false; feedbackElapsed = 0; talkEnd = -1; reachedLast = false
        running = false
        warnings = []
        notice = armed ? Session.armedNotice : ""
        timer?.invalidate()
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        mark()
        if !armed { startClock() }
        log("\(mode.rawValue) started\(talk.map { " (\($0.name))" } ?? "")\(armed ? ", armed" : "")")
    }

    /// Ends the session and returns what happened, for the review and for saving as a rehearsal.
    @discardableResult
    func stop() -> RunRecord {
        sync()
        var record = RunRecord(date: now(), talk: talk?.id, steps: advances, duration: elapsed)
        record.talkName = talk?.name ?? ""
        record.mode = mode.rawValue
        record.target = talk?.target ?? 0
        mark()
        record.events = events
        record.clockStart = clockStart
        record.talkEnd = talkEnd
        record.wallDuration = wall
        // With slide numbers the rehearsal is stored per slide: entry k is when slide k + 2
        // was first reached, which is when slide k + 1 was left.
        // A slide that was skipped over is given the arrival time of the next one reached,
        // so it takes no time and the slide before it keeps what it really used.
        if arrivals.count >= 2, let last = arrivals.keys.max(), last >= 2, var next = arrivals[last] {
            var times = [Double](repeating: 0, count: last - 1)
            for k in stride(from: last, through: 2, by: -1) {
                next = min(arrivals[k] ?? next, next)
                times[k - 2] = next
            }
            record.steps = times
            record.bySlide = true
        }
        // Time actually spent at each position, next to what the plan allowed.
        if let last = dwell.keys.max() {
            record.slideSeconds = (0...last).map { dwell[$0] ?? 0 }
            record.positionsAreSlides = slide != nil
        }
        if let p = plan {
            record.planSeconds = (0..<p.count).map { p.leave($0) - p.arrive($0) }
        }
        log("\(mode.rawValue) stopped at \(mmss(elapsed)), \(record.bySlide ? "reached slide \(record.steps.count + 1)" : "\(advances.count) presses")")
        timer?.invalidate()
        timer = nil
        mode = .idle
        running = false
        resumed = nil
        notice = ""
        warnings = []
        recording = false
        feedback = false
        return record
    }

    func startClock() {
        guard active, !running, !feedback else { return }
        resumed = now()
        running = true
        notice = ""
        if clockStart < 0 { clockStart = wall }
        if let s = slide, arrivals[s] == nil { arrivals[s] = elapsed }
        onBuzz?(.tick)
    }

    func toggleClock() {
        guard active, !feedback else { return }
        if running {
            sync()
            banked = elapsed
            resumed = nil
            running = false
            notice = "Paused"
            onBuzz?(.double)
        } else {
            startClock()
        }
    }

    /// The talk is over. Freeze its clock and keep the session going for the discussion.
    func endTalk() {
        guard active, !feedback, elapsed > 0 || running else { return }
        sync()
        banked = elapsed
        resumed = nil
        running = false
        feedback = true
        talkEnd = wall
        pace = nil
        notice = ""
        onBuzz?(.double)
        log("talk ended at \(mmss(elapsed)); taking feedback")
    }

    /// Undo `endTalk`, for when it was set off too early. The gap is not counted.
    func resumeTalk() {
        guard active, feedback else { return }
        feedback = false
        talkEnd = -1
        reachedLast = false
        resumed = now()
        running = true
        onBuzz?(.tick)
        log("talk resumed at \(mmss(elapsed))")
        settle()
    }

    // MARK: position

    func advance() {
        guard active else { return }
        if feedback {
            step += 1
            mark()
            return
        }
        // First press while armed. It starts the clock, and counts as a step because the
        // slide app has just moved on too.
        if armed { startClock() }
        sync()
        advances.append(elapsed)
        step += 1
        mark()
        settle()
    }

    func retreat() {
        guard active, step > 0 else { return }
        if feedback {
            step -= 1
            mark()
            return
        }
        sync()
        step -= 1
        if !advances.isEmpty { advances.removeLast() }
        mark()
        settle()
    }

    /// The slide number as Figma reports it. Nil when Figma cannot be read.
    func setSlide(_ n: Int?, total: Int?, presenting: Bool = false) {
        let before = inPresentMode
        inPresentMode = presenting
        guard n != slide || total != slideTotal else { return }
        if active { sync() }            // credit the time so far to the slide being left
        // Moving to another slide in present mode means the talk has begun, however the
        // slide was changed. Without this a talk driven from the keyboard never starts the clock.
        let begins = armed && before && presenting && slide != nil && n != nil && n != slide
        slide = n
        slideTotal = total
        guard active else { return }
        if begins { startClock() }
        if let n = n, running, arrivals[n] == nil { arrivals[n] = elapsed }
        // Leaving the last slide of the talk, in either direction, is the end of the talk:
        // on to a questions or backup slide, or back to something the room asked about.
        if running, !feedback, let p = plan, p.bySlide {
            if position >= p.count || (reachedLast && position != p.count - 1) {
                mark()
                endTalk()
                return
            }
            if position == p.count - 1 { reachedLast = true }
        }
        mark()
        settle()
    }

    /// Seconds since the session started, by the wall clock.
    private var wall: Double { began.map { now().timeIntervalSince($0) } ?? 0 }

    /// Note the position, if it has changed, for lining a recording up with the slides.
    private func mark() {
        let p = position
        if events.last?.position != p { events.append(RunEvent(t: wall, position: p)) }
    }

    // MARK: clock

    /// Bring `elapsed` up to date and credit the time since the last call to where you are.
    private func sync() {
        if let r = resumed { elapsed = banked + now().timeIntervalSince(r) }
        if elapsed > accounted {
            dwell[position, default: 0] += elapsed - accounted
            accounted = elapsed
        }
    }

    /// Called five times a second by the timer; the tests call it directly.
    func tick() {
        guard active else { return }
        if feedback {
            feedbackElapsed = wall - talkEnd
            return
        }
        sync()
        guard running else { return }
        updatePace()
        fireCues()
    }

    private func updatePace() {
        guard mode == .presenting, !feedback, let p = plan else {
            pace = nil
            return
        }
        let i = position
        guard i < p.count else {
            pace = nil
            return
        }
        if elapsed > p.leave(i) {
            pace = elapsed - p.leave(i)
        } else if elapsed < p.arrive(i) {
            pace = elapsed - p.arrive(i)
        } else {
            pace = 0
        }
    }

    /// 1 at the threshold, then one more each time the lag doubles (15 s, 30 s, 1 min, 2 min...),
    /// so the reminders thin out instead of nagging.
    private func level(_ behind: Double, _ threshold: Double) -> Int {
        behind < threshold ? 0 : Int(log2(behind / threshold)) + 1
    }

    /// Called after every change of position. This is the only moment a pace nudge is given.
    ///
    /// A buzz in the middle of a sentence costs the speaker their train of thought, and
    /// there is nothing they can do about being late until the slide is finished anyway.
    /// So the nudge waits for the one natural gap: the press of Next. Arriving at a new
    /// slide later than planned by the threshold gives two soft taps. It is not repeated
    /// unless the lag has doubled since, and never within two minutes of the last one.
    /// Catching up to within half the threshold clears the slate.
    private func settle() {
        updatePace()
        guard mode == .presenting, running, !feedback, let t = talk, t.nudgeSeconds > 0, let p = plan, position < p.count else { return }
        // Going back to an earlier slide says nothing about pace.
        guard position > furthest else { return }
        furthest = position
        let late = elapsed - p.arrive(position)
        if late < t.nudgeSeconds / 2 { nudgeLevel = 0 }
        let reached = level(late, t.nudgeSeconds)
        guard reached > nudgeLevel, elapsed - nudgedAt >= 120 else { return }
        nudgeLevel = reached
        nudgedAt = elapsed
        onBuzz?(.behind)
        log("nudge: arrived \(mmss(late)) late, \(positionText)")
    }

    private func fireCues() {
        guard let t = talk, t.target > 0 else { return }
        let left = t.target - elapsed
        for m in t.cueMinutes where m * 60 < t.target && left <= m * 60 && !firedCues.contains(m) {
            firedCues.insert(m)
            // Skip a cue that is already long past, e.g. after resuming a paused clock.
            if left > m * 60 - 5 {
                // Soft taps in the time-check pattern, which reads the minutes left.
                onBuzz?(.minutes(m * 60))
                log("cue: \(mmss(m * 60)) left")
            }
        }
        if left <= 0 && !timeUpFired {
            timeUpFired = true
            onBuzz?(.over)
            log("cue: time is up")
        }
    }
}
