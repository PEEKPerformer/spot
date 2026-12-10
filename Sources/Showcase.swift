// Pictures of Spot for the README, made by Spot itself (`spot showcase`, run by shots.sh).
//
// It opens the real windows on made-up data: an invented talk, invented runs, and a slide
// drawn here. Nothing of the user's is read or shown, and no remote is touched. shots.sh
// points SPOT_HOME at an empty folder first, so the store this runs on is a throwaway.
//
//   spot showcase stills <folder>    the Settings tabs and the clock panel, one PNG each
//   spot showcase pointer <folder>   a screen recording of the pointer styles on a slide
//   spot showcase slide <seconds>    the example slide alone (the recording starts this itself)

import AppKit
import SwiftUI

enum Showcase {
    static func run(_ what: String, _ argument: String) -> Never {
        guard ProcessInfo.processInfo.environment["SPOT_HOME"] != nil else {
            fail("spot showcase works on a throwaway data folder: run it through ./shots.sh")
        }
        let out = URL(fileURLWithPath: argument)
        if what != "slide" { try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        let app = NSApplication.shared
        // A window only looks alive (coloured buttons, bright text) in an app that can be in front.
        app.setActivationPolicy(what == "stills" ? .regular : .accessory)
        // Started from the run loop, not the main queue: the work below waits by spinning
        // the run loop, and nothing else sent to the main queue would run while it did.
        RunLoop.main.perform {
            switch what {
            case "stills": stills(out)
            case "pointer": pointer(out)
            case "slide": showSlide(seconds: Double(argument) ?? 20)
            default: fail("usage: spot showcase stills|pointer <folder>")
            }
            exit(0)
        }
        app.run()
        exit(0)
    }

    /// Let the windows draw and the animations settle.
    private static func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    /// A picture of one window alone, with its shadow, whatever is behind it.
    private static func shoot(_ windowNumber: Int, _ url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-l", String(windowNumber), url.path]
        try? p.run()
        p.waitUntilExit()
        print(FileManager.default.fileExists(atPath: url.path) ? "wrote \(url.lastPathComponent)" : "could not capture \(url.lastPathComponent)")
    }

    // MARK: made-up data

    private static let talkID = UUID(uuidString: "5B0C0DE0-0000-4000-8000-000000000001")!

    private static func talks() -> [Talk] {
        var a = Talk()
        a.id = talkID
        a.name = "Conference talk"
        a.targetMinutes = 20
        a.mainSlides = 18
        a.cueMinutes = [5, 1]
        a.nudgeSeconds = 30
        a.figmaName = "Conference talk"
        a.sections = [TalkSection(name: "Introduction", lastSlide: 3, minutes: 3), TalkSection(name: "Method", lastSlide: 9, minutes: 7),
                      TalkSection(name: "Results", lastSlide: 15, minutes: 7), TalkSection(name: "Outlook", lastSlide: 18, minutes: 3)]
        var b = Talk()
        b.name = "Group meeting update"
        b.targetMinutes = 12
        b.mainSlides = 10
        return [a, b]
    }

    /// Four practice runs of the talk, a day apart: two slides run long every time, and the
    /// whole thing tightens up.
    private static func runs(_ talk: Talk) -> [RunRecord] {
        let budget = talk.allotments(total: 24) ?? [Double](repeating: 60, count: 18)
        var seed: UInt64 = 42
        func next() -> Double {                       // a small fixed sequence, the same every time
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) % 1000) / 1000
        }
        return (0..<4).map { k in
            var r = RunRecord()
            r.date = Date(timeIntervalSinceNow: Double(k - 4) * 86_400 + 3_600)
            r.talk = talk.id
            r.talkName = talk.name
            r.target = talk.targetMinutes * 60
            r.bySlide = true
            r.positionsAreSlides = true
            r.practice = true
            r.planSeconds = budget
            r.slideSeconds = budget.enumerated().map { i, b in
                let habit = i == 6 ? 1.7 : i == 11 ? 1.45 : i == 0 ? 0.6 : 1.0
                return b * habit * (0.72 + 0.5 * next()) * (1.12 - 0.05 * Double(k))
            }
            r.duration = r.slideSeconds.reduce(0, +)
            var t = 0.0
            r.events = r.slideSeconds.enumerated().map { i, s in defer { t += s }; return RunEvent(t: t, position: i) }
            r.clockStart = 0
            r.wallDuration = r.duration
            return r
        }
    }

    private static func settings() -> Settings {
        var s = Settings()
        s.selectedTalk = talkID
        s.cycle = [.laser, .spotlight, .zoom]
        s.doubleClick = .cyclePointer
        s.practice = true
        s.recordAlways = true
        s.hudOnSingleScreen = true
        return s
    }

    // MARK: stills

    private static func stills(_ out: URL) {
        let store = Store.shared
        store.settings = settings()
        store.talks = talks()
        store.runs = runs(store.talks[0])
        // The last run has a (very short) transcript, so the Review tab shows what a recorded run offers.
        if var last = store.runs.last, let folder = RunFolder.create(talk: last.talkName) {
            last.folder = folder.path
            FileManager.default.createFile(atPath: RunFolder.audio(folder).path, contents: Data())
            let said = "Thank you all for coming. Um, today I want to show you three things."
            let words = said.split(separator: " ").enumerated().map { i, w in
                SpokenWord(t: 2 + Double(i) * 0.4, end: 2.3 + Double(i) * 0.4, text: String(w), speaker: Speakers.presenter)
            }
            RunFolder.save(last, words: words, model: "Cohere Transcribe 2 Nano")
            store.runs[store.runs.count - 1] = last
        }

        let remote = Remote(offline: true)
        remote.connected = true
        remote.battery = 84
        remote.firmware = "RBP 07.00 build 0030"
        let figma = FigmaWatcher()
        figma.pretend(slide: 7, total: 24, deck: "Conference talk")
        let focus = FocusControl()
        focus.refresh()
        let transcriber = Transcriber()

        // The clock panel, eleven and a half minutes into the talk and a little behind.
        var clock = Date()
        let session = Session(now: { clock })
        session.start(.presenting, talk: store.talks[0], armed: false)
        session.setSlide(1, total: 24, presenting: true)
        for (slide, at) in [(2, 55.0), (3, 170), (4, 245), (5, 330), (6, 392), (7, 470), (8, 575), (9, 640), (10, 668)] {
            clock = clock.addingTimeInterval(at - session.elapsed)
            session.tick()
            session.setSlide(slide, total: 24, presenting: true)
        }
        clock = clock.addingTimeInterval(702 - session.elapsed)
        session.tick()

        NSApp.activate(ignoringOtherApps: true)
        if let screen = NSScreen.main {
            let hud = HUD()
            hud.show(on: screen, session: session, remote: remote)
            wait(1.2)
            if let n = hud.windowNumber { shoot(n, out.appendingPathComponent("clock.png")) }
            hud.hide()
        }

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 820),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Spot"
        w.isReleasedWhenClosed = false
        w.center()
        let idle = Session()
        let shots: [(String, SettingsTab)] = [("talks", .talks), ("review", .review), ("trends", .trends), ("pointer", .pointer),
                                              ("buttons", .buttons), ("presenting", .presenting), ("setup", .setup)]
        for (name, tab) in shots {
            w.contentView = NSHostingView(
                rootView: SettingsView(store: store, session: idle, remote: remote, figma: figma, focus: focus, transcriber: transcriber,
                                       actions: nil, tab: tab == .trends ? SettingsTab.review.rawValue : tab.rawValue,
                                       opensOnTrends: tab == .trends))
            w.makeKeyAndOrderFront(nil)
            wait(1.2)
            shoot(w.windowNumber, out.appendingPathComponent("\(name).png"))
        }
        w.orderOut(nil)
    }

    // MARK: the pointer on a slide

    /// Where the slide sits on a screen: full width, 16 to 9, centred.
    private static func slideArea(_ screen: NSScreen) -> NSRect {
        let frame = screen.frame
        let height = (frame.width * 9 / 16).rounded()
        return NSRect(x: 0, y: ((frame.height - height) / 2).rounded(), width: frame.width, height: height)
    }

    /// The example slide, full screen, above everything but Spot's own overlay.
    private static func showSlide(seconds: Double) {
        guard let screen = NSScreen.main else { fail("no screen") }
        let frame = screen.frame
        let slide = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        slide.level = .statusBar
        slide.backgroundColor = .black
        slide.title = "Spot example slide"
        let deck = Deck()
        // The recording asks for another slide the way Spot asks Figma: from outside.
        DistributedNotificationCenter.default().addObserver(forName: Deck.goTo, object: nil, queue: .main) { note in
            if let n = (note.object as? String).flatMap(Int.init) { deck.number = n }
        }
        let host = NSHostingView(rootView: DemoDeck(deck: deck))
        host.frame = slideArea(screen)
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.addSubview(host)
        slide.contentView = content
        slide.orderFrontRegardless()
        wait(seconds)
    }

    /// Whether the example slide is on screen, as another program's window.
    private static func slideIsUp() -> Bool {
        let all = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        return all.contains { ($0[kCGWindowName as String] as? String) == "Spot example slide" || (($0[kCGWindowOwnerPID as String] as? Int32) != getpid()
            && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.statusWindow)) && (($0[kCGWindowBounds as String] as? [String: CGFloat])?["Width"] ?? 0) >= (NSScreen.main?.frame.width ?? 1e9)) }
    }

    private static func pointer(_ out: URL) {
        guard let screen = NSScreen.main else { fail("no screen") }
        var s = settings()
        s.pointerMode = .laser
        s.cursorFollows = true
        let frame = screen.frame, area = slideArea(screen)

        // The slide is put up by a second copy of the program. The zoom shows the screen
        // without Spot's own windows, so a slide drawn by this one would vanish from it and
        // whatever lay underneath would be magnified in its place.
        // It runs from a copy outside the app bundle, because macOS leaves out every running
        // copy of an app at once: a second Spot.app would be left out of the zoom as well.
        let helper = supportDir.appendingPathComponent("example-slide")
        try? FileManager.default.removeItem(at: helper)
        do { try FileManager.default.copyItem(atPath: executablePath(), toPath: helper.path) } catch { fail("could not prepare the example slide") }
        let show = Process()
        show.executableURL = helper
        show.arguments = ["showcase", "slide", "30"]
        show.standardInput = FileHandle.nullDevice
        do { try show.run() } catch { fail("could not show the example slide") }
        defer { show.terminate() }
        var waited = 0.0
        while !slideIsUp() && waited < 6 { wait(0.25); waited += 0.25 }
        // Nothing is recorded unless the slide covers the screen: the recording must never
        // show what the user really has open.
        guard slideIsUp() else { show.terminate(); fail("the example slide did not appear; nothing was recorded") }

        let overlay = Overlay()
        overlay.apply(s)
        overlay.live = true                     // warms the screen capture the zoom needs
        let cursor = CursorHider()
        cursor.set(true)
        wait(1.5)

        // Record the slide area. Screen coordinates for screencapture start at the top left.
        let top = frame.height - area.maxY
        let movie = out.appendingPathComponent("pointer.mov")
        try? FileManager.default.removeItem(at: movie)
        let rec = Process()
        rec.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        rec.arguments = ["-x", "-V", "22", "-R", "0,\(Int(top)),\(Int(area.width)),\(Int(area.height))", movie.path]
        try? rec.run()
        // What the remote "did" and when, in seconds from the start of the recording, so
        // the remote can be drawn doing it beside the recording (docs/demo.html).
        let began = Date()
        var events: [[String: Any]] = []
        func mark(_ kind: String, _ a: Int = 0, _ b: Int = 0) {
            var e: [String: Any] = ["t": (Date().timeIntervalSince(began) * 1000).rounded() / 1000, "kind": kind]
            if kind == "move" { e["dx"] = a; e["dy"] = b }
            if kind == "dial" || kind == "slide" { e["n"] = a }
            events.append(e)
        }
        func goTo(_ n: Int) {
            DistributedNotificationCenter.default().postNotificationName(Deck.goTo, object: String(n), userInfo: nil, deliverImmediately: true)
        }
        // screencapture takes a moment to start, and how long is not known. A quarter of a
        // second of black at a known time lets shots.sh line the recording up with these
        // times afterwards. It is a window of this program's own, so it is up at once.
        let flash = NSWindow(contentRect: area.offsetBy(dx: frame.minX, dy: frame.minY), styleMask: .borderless, backing: .buffered, defer: false)
        flash.level = .screenSaver
        flash.backgroundColor = .black
        flash.ignoresMouseEvents = true
        wait(1.0)
        flash.orderFrontRegardless()
        flash.displayIfNeeded()
        mark("sync")
        wait(0.25)
        flash.orderOut(nil)
        wait(1.0)

        /// Hold the top button and take the pointer through `points` (fractions of the
        /// slide's width and height, from its top left) in `seconds`, along a smooth curve.
        func hold(_ points: [CGPoint], seconds: Double) {
            func at(_ p: Double) -> CGPoint {         // Catmull-Rom through the points
                let n = points.count - 1
                let x = min(max(p, 0), 1) * Double(n)
                let i = min(Int(x), n - 1), t = CGFloat(x - Double(i))
                let p0 = points[max(i - 1, 0)], p1 = points[i], p2 = points[i + 1], p3 = points[min(i + 2, n)]
                func mix(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
                    0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t * t + (3 * b - a - 3 * c + d) * t * t * t)
                }
                return CGPoint(x: mix(p0.x, p1.x, p2.x, p3.x) * area.width, y: mix(p0.y, p1.y, p2.y, p3.y) * area.height)
            }
            let start = at(0)
            CGWarpMouseCursorPosition(CGPoint(x: area.minX + start.x, y: top + start.y))
            wait(0.15)
            overlay.pointerDown()
            mark("top.down")
            let from = Date()
            var sent = start
            var sumX = 0, sumY = 0, ticks = 0
            while true {
                let e = Date().timeIntervalSince(from)
                if e >= seconds { break }
                // Ease in and out, so the pointer does not start or stop dead.
                let p = e / seconds, eased = p * p * (3 - 2 * p)
                let want = at(eased)
                // The overlay moves a little more than a point for each count it is sent.
                let dx = Int(((want.x - sent.x) * 0.88).rounded(.towardZero)), dy = Int(((want.y - sent.y) * 0.88).rounded(.towardZero))
                sent.x += CGFloat(dx) / 0.88
                sent.y += CGFloat(dy) / 0.88
                overlay.move(dx, dy)
                sumX += dx
                sumY += dy
                ticks += 1
                if ticks % 4 == 0 { mark("move", sumX, sumY); sumX = 0; sumY = 0 }
                wait(0.01)
            }
            overlay.pointerUp(sync: false)
            mark("top.up")
            wait(0.5)
        }

        // Laser: over the tops of the bars, up each peak and down again.
        hold([CGPoint(x: 0.10, y: 0.66), CGPoint(x: 0.20, y: 0.56), CGPoint(x: 0.245, y: 0.34), CGPoint(x: 0.268, y: 0.46),
              CGPoint(x: 0.29, y: 0.24), CGPoint(x: 0.36, y: 0.58), CGPoint(x: 0.445, y: 0.37), CGPoint(x: 0.467, y: 0.29),
              CGPoint(x: 0.53, y: 0.55), CGPoint(x: 0.58, y: 0.68)], seconds: 3.4)
        // Spotlight: down the three points on the right.
        mark("double")
        overlay.cycleMode()
        wait(0.9)
        hold([CGPoint(x: 0.72, y: 0.28), CGPoint(x: 0.76, y: 0.30), CGPoint(x: 0.75, y: 0.46), CGPoint(x: 0.77, y: 0.48),
              CGPoint(x: 0.75, y: 0.64), CGPoint(x: 0.78, y: 0.66)], seconds: 3.0)
        mark("double")
        overlay.cycleMode()
        wait(0.9)
        // Full zoom: to the small print over the two worst slides, and a pause on each.
        hold([CGPoint(x: 0.24, y: 0.40), CGPoint(x: 0.315, y: 0.285), CGPoint(x: 0.32, y: 0.285), CGPoint(x: 0.40, y: 0.36),
              CGPoint(x: 0.475, y: 0.325), CGPoint(x: 0.48, y: 0.325)], seconds: 3.8)

        // Slide jump: hold Back, sweep left, and the dial counts down; let go and the deck
        // goes there. The dial is Spot's own, with the same arithmetic as the real thing.
        // The deck is the stand-in for Figma, flipping at the rate a real jump does.
        wait(0.4)
        let talk = talks()[0]
        var dial = 14.0, shown = 14
        func showDial() {
            let n = Int(dial.rounded())
            overlay.showDial("Slide \(n)", note: talk.section(forSlide: n)?.name ?? "of 24")
            if n != shown { shown = n; mark("dial", n) }
        }
        mark("back.down")
        mark("dial", 14)
        showDial()
        wait(0.5)
        let from = Date()
        var ticks = 0, sum = 0
        while dial > 6.2 {                                           // back to slide 6
            let p = min(Date().timeIntervalSince(from) / 1.7, 1)
            let dx = -max(3, Int((13 * sin(p * .pi)).rounded()))    // a sweep to the left that speeds up and slows down
            dial = min(max(dial + Double(dx) * (0.007 + 0.0001 * Double(abs(dx))), 1), 24)
            showDial()
            sum += dx
            ticks += 1
            if ticks % 4 == 0 { mark("move", sum, 0); sum = 0 }
            wait(0.01)
        }
        wait(0.5)
        overlay.showDial(nil)
        mark("back.up")
        let target = Int(dial.rounded())
        var n = 14
        while n != target {
            n += target < n ? -1 : 1
            goTo(n)
            mark("slide", n)
            wait(0.075)
        }

        rec.waitUntilExit()
        let timeline: [String: Any] = ["seconds": 22, "styles": ["Laser", "Spotlight", "Full zoom"], "events": events]
        if let data = try? JSONSerialization.data(withJSONObject: timeline, options: [.sortedKeys]) {
            try? data.write(to: out.appendingPathComponent("pointer.json"))
        }
        cursor.set(false)
        overlay.live = false
        print(FileManager.default.fileExists(atPath: movie.path) ? "wrote \(movie.lastPathComponent)" : "could not record \(movie.lastPathComponent)")
    }
}

/// Which slide of the example deck is showing.
private final class Deck: ObservableObject {
    static let goTo = Notification.Name("land.bfer.spot.example-slide")
    static let count = 24
    @Published var number = 14
}

/// The deck in the demo: a talk about practising talks with Spot. One slide has a chart for
/// the pointer to point at, one has a method to jump back to, and the rest are plain.
private struct DemoDeck: View {
    @ObservedObject var deck: Deck
    /// Fillers ("um", "uh") on each slide of one practice run.
    private let fillers: [Double] = [2, 1, 3, 2, 4, 3, 5, 6, 14, 5, 18, 4, 3, 6, 2, 5, 7, 13, 16, 8, 4, 3, 2, 1]
    private let ink = Color(white: 0.1), soft = Color(white: 0.4)
    private let blue = Color(red: 0.25, green: 0.42, blue: 0.62), orange = Color(red: 0.86, green: 0.36, blue: 0.2)

    var body: some View {
        GeometryReader { g in
            let u = g.size.width / 100                  // one hundredth of the slide's width
            ZStack(alignment: .topLeading) {
                Color(red: 0.985, green: 0.98, blue: 0.965)
                VStack(alignment: .leading, spacing: 2.2 * u) {
                    switch deck.number {
                    case 14: chart(u)
                    case 6: method(u)
                    default: plain(deck.number, u)
                    }
                    Spacer(minLength: 0)
                    HStack {
                        Spacer()
                        Text("\(deck.number) / \(Deck.count)").font(.system(size: 1.5 * u, weight: .medium).monospacedDigit()).foregroundColor(soft)
                    }
                }
                .padding(.horizontal, 6 * u)
                .padding(.vertical, 4.5 * u)
            }
        }
    }

    private func title(_ text: String, _ u: CGFloat) -> some View {
        Text(text).font(.system(size: 3.6 * u, weight: .semibold)).foregroundColor(ink)
    }

    @ViewBuilder private func chart(_ u: CGFloat) -> some View {
        title("Where the ums are", u)
        HStack(alignment: .top, spacing: 4 * u) {
            VStack(alignment: .leading, spacing: 0.8 * u) {
                Text("Fillers on each slide, third practice run").font(.system(size: 1.5 * u)).foregroundColor(soft)
                // The counts over the bars and the two notes are small on purpose: they are
                // what the zoom is for.
                HStack(alignment: .bottom, spacing: 0.5 * u) {
                    ForEach(fillers.indices, id: \.self) { i in
                        VStack(spacing: 0.2 * u) {
                            Text("\(Int(fillers[i]))").font(.system(size: 0.7 * u, weight: .medium)).foregroundColor(fillers[i] > 12 ? orange : soft)
                            RoundedRectangle(cornerRadius: 0.25 * u).fill(fillers[i] > 12 ? orange : blue)
                                .frame(width: 1.7 * u, height: fillers[i] * 1.4 * u)
                        }
                        .frame(width: 1.7 * u)
                    }
                }
                .frame(height: 27 * u, alignment: .bottom)
                .overlay(alignment: .topLeading) {
                    Text("Slide 11: 18 ums in 78 seconds,\nmost of them before the equation")
                        .font(.system(size: 0.72 * u)).foregroundColor(Color(white: 0.3)).offset(x: 24.6 * u, y: 1.0 * u)
                }
                .overlay(alignment: .topLeading) {
                    Text("Slide 19: one sentence,\nstarted four times")
                        .font(.system(size: 0.72 * u)).foregroundColor(Color(white: 0.3)).offset(x: 42.2 * u, y: 3.6 * u)
                }
                HStack(spacing: 0) {
                    ForEach([1, 7, 13, 19], id: \.self) { n in
                        Text("Slide \(n)").font(.system(size: 1.3 * u)).foregroundColor(soft).frame(width: 13.2 * u, alignment: .leading)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 2.4 * u) {
                point("Nearly half, on four slides", "Slides 9, 11, 18 and 19 need another pass.", u)
                point("The slow slides were clean", "The ums came on short slides, where the next line was not yet learned.", u)
                point("From seven a minute to five", "Four runs of the same talk, over one week.", u)
            }
            .padding(.top, 2 * u)
        }
    }

    @ViewBuilder private func method(_ u: CGFloat) -> some View {
        title("How a practice run is measured", u)
        HStack(alignment: .top, spacing: 3 * u) {
            step("1", "The slide", "Spot reads the slide number from Figma, so every second belongs to a slide.", u)
            step("2", "The words", "The recording is transcribed on the Mac, with every um left in.", u)
            step("3", "The voices", "Questions are told apart from answers, slide by slide.", u)
        }
        .padding(.top, 3 * u)
    }

    private func step(_ n: String, _ head: String, _ text: String, _ u: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 1.2 * u) {
            Text(n).font(.system(size: 5 * u, weight: .bold)).foregroundColor(orange)
            Text(head).font(.system(size: 2.4 * u, weight: .semibold)).foregroundColor(ink)
            Text(text).font(.system(size: 1.75 * u)).foregroundColor(Color(white: 0.3)).fixedSize(horizontal: false, vertical: true)
        }
        .padding(2.4 * u)
        .frame(width: 27 * u, height: 26 * u, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 1.2 * u).fill(Color(white: 0.93)))
    }

    /// A slide with nothing to read on it: what flips past on the way.
    @ViewBuilder private func plain(_ n: Int, _ u: CGFloat) -> some View {
        let names = ["Why rehearse with a clock", "What the remote can tell you", "Time on each slide", "Words a minute", "Who said what",
                     "The run after that", "What changed", "Next time"]
        title(names[n % names.count], u)
        HStack(alignment: .top, spacing: 4 * u) {
            RoundedRectangle(cornerRadius: 1.2 * u).fill((n % 2 == 0 ? blue : orange).opacity(0.18)).frame(width: 46 * u, height: 27 * u)
            VStack(alignment: .leading, spacing: 1.6 * u) {
                ForEach(0..<5, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 0.5 * u).fill(Color(white: 0.86)).frame(width: CGFloat(34 - (i * 7 + n * 3) % 12) * u, height: 1.5 * u)
                }
            }
            .padding(.top, 1.5 * u)
        }
    }

    private func point(_ head: String, _ text: String, _ u: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0.5 * u) {
            Text(head).font(.system(size: 2.3 * u, weight: .semibold)).foregroundColor(Color(white: 0.12))
            Text(text).font(.system(size: 1.75 * u)).foregroundColor(Color(white: 0.3)).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 30 * u, alignment: .leading)
    }
}
