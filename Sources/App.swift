// The menu-bar app: wires the remote, the clock, the overlay and the settings together.

import AppKit
import Carbon.HIToolbox
import Combine
import IOKit.hid
import IOKit.pwr_mgt
import SwiftUI

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, AppActions {
    let store = Store.shared
    let remote = Remote()
    let session = Session()
    let cursor = CursorHider()
    let overlay = Overlay()
    let hud = HUD()
    let figma = FigmaWatcher()
    let focus = FocusControl()
    let recorder = Recorder()
    let transcriber = Transcriber()
    /// Writes traces of the remote's reports (`spot capture`).
    let tracer = TraceRecorder()
    /// A capture is running: Spot holds the remote away from Options+ and does not act on
    /// the buttons, so the trace holds only what the person was asked to do.
    private var capturing = false
    private var captureOwns = false
    /// When the last command of a capture came. A capture whose terminal has gone is ended.
    private var captureTouched = Date()

    private var item: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var bag = Set<AnyCancellable>()
    private var signals: [DispatchSourceSignal] = []
    private var cursorBefore = false
    private var awake: IOPMAssertionID = 0
    private var lastToggle = Date.distantPast
    private var taking = false
    private var askedForAccessibility = false
    /// The running session was started by Figma entering present mode.
    private var autoStarted = false
    private var autoStop: DispatchWorkItem?
    /// Where the running practice session is being saved, and how long after its start
    /// the recording began.
    private var runFolder: URL?
    private var audioOffset = 0.0
    private var practiceWas = false
    private static let itemName = "SpotClock"
    private var shownFace = ""
    private var writtenState = ""
    private static let micNotice = "The microphone hears nothing"
    private var mouseMonitor: Any?
    private var lastMouse = Date.distantPast
    /// In a session: keep the cursor hidden except while the mouse or trackpad is in use.
    private var autoHide = false
    /// The session is keeping the cursor hidden (and the user has not overridden that).
    private var sessionHides = false
    private var ownMouseMonitor: Any?
    private var menuOpen = false
    private var lastSlideChange = Date()
    /// Log every button event. On while the app is young; turn off with SPOT_QUIET=1.
    private let verbose = ProcessInfo.processInfo.environment["SPOT_QUIET"] == nil
    private var appliedNav = false
    private var tilt = 0
    private var lastVolume = Date.distantPast
    private var askedForAccess = false
    private var demo: Timer?

    // MARK: launch

    func applicationDidFinishLaunching(_ note: Notification) {
        makeItem()

        // A crash mid-talk must not leave Options+ off for good.
        if store.settings.ownership != .always { OptionsPlus.restore() }

        // A crash mid-talk must not leave Do Not Disturb on either.
        focus.end()
        focus.refresh()
        practiceWas = store.settings.practice
        expirePractice()
        overlay.apply(store.settings)
        remote.strength = UInt8(store.settings.buzzStrength)
        remote.softStrength = UInt8(min(max(store.settings.tapStrength, 20), 255))
        session.onBuzz = { [unowned self] in self.remote.buzz($0) }
        wireRemote()

        store.$settings.receive(on: DispatchQueue.main).sink { [unowned self] _ in self.settingsChanged() }.store(in: &bag)
        remote.$connected.receive(on: DispatchQueue.main).sink { [unowned self] _ in self.refresh() }.store(in: &bag)
        // Keep the screen feed warm only while Spot is driving the remote.
        remote.$owned.receive(on: DispatchQueue.main).sink { [unowned self] owned in
            self.overlay.live = owned && !self.capturing
            self.tracer.note("owned: \(owned ? "yes" : "no")")
        }.store(in: &bag)
        remote.hid.tap = { [unowned self] bytes, outgoing in self.tracer.report(bytes, outgoing: outgoing) }
        remote.onDecoded = { [unowned self] what in self.tracer.decoded(what) }
        overlay.onNeedsScreenAccess = { [unowned self] in
            log("zoom needs Screen Recording permission, using the spotlight instead")
            if self.session.active { self.session.notice = "Zoom needs Screen Recording: see Settings, Pointer" }
        }

        figma.$slide.combineLatest(figma.$total, figma.$presenting).receive(on: DispatchQueue.main)
            .sink { [unowned self] slide, total, presenting in
                if self.verbose, self.session.active, !self.jumping, slide != self.session.slide {
                    log("figma: " + (slide.map { "slide \($0)" + (total.map { " of \($0)" } ?? "") } ?? "no slide"))
                }
                if slide != self.session.slide {
                    self.lastSlideChange = Date()
                    if self.session.active { self.overlay.dismissZoom() }
                }
                if !self.jumping { self.session.setSlide(slide, total: total, presenting: presenting) }
            }.store(in: &bag)
        figma.$presenting.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [unowned self] on in self.figmaPresenting(on) }.store(in: &bag)
        figma.start()

        registerHotKeys()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [unowned self] _ in
            if self.session.active { self.showHUD() }
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(command(_:)), name: Notification.Name("\(appLabel).cmd"),
            object: nil, suspensionBehavior: .deliverImmediately)

        every(0.5) { [unowned self] in
            if self.session.active && self.sessionHides {
                // Hidden while presenting, except while the mouse is in use (if that option
                // is on) and while one of Spot's own windows is open and needs a pointer.
                let ownWindow = self.settingsWindow?.isVisible == true || self.menuOpen
                let idle = Date().timeIntervalSince(self.lastMouse) > 2.5
                let hide = !ownWindow && (!self.autoHide || idle)
                if hide != self.cursor.hidden { self.cursor.set(hide) }
            }
            self.cursor.reassert()
            self.refresh()
            if self.session.active {
                self.hud.fit()
                let w = (self.session.armed || self.session.elapsed < 12) ? self.preflight() : []
                if w != self.session.warnings { self.session.warnings = w }
            }
            if self.session.recording {
                // A muted or wrong microphone would waste the whole rehearsal: say so early.
                let quiet = self.session.running && self.recorder.silentFor > 20
                if quiet && self.session.notice.isEmpty {
                    self.session.notice = Self.micNotice
                } else if !quiet && self.session.notice == Self.micNotice {
                    self.session.notice = ""
                }
            }
        }
        every(600) { [unowned self] in self.remote.readBattery() }
        every(30) { [unowned self] in
            // A feedback session left running after everyone has gone: no slide has changed
            // for a quarter of an hour and Figma is not presenting.
            guard self.session.active, self.session.feedback, !self.figma.presenting,
                  Date().timeIntervalSince(self.lastSlideChange) > 900 else { return }
            log("no slide change for 15 minutes after the talk: ending the session")
            self.stopSession()
        }
        every(20) { [unowned self] in
            if self.capturing && Date().timeIntervalSince(self.captureTouched) > 45 {
                log("capture: nothing heard from the command line, ending it")
                self.endCapture()
            }
            self.guardOwnership()
        }
        every(3) { [unowned self] in self.checkAccess() }

        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [unowned self] in self.cleanUp(); exit(0) }
            src.resume()
            signals.append(src)
        }
        updateOwnership()
        refresh()
        log("Spot started")
    }

    private func makeItem() {
        // A new menu-bar item is put at the far left, which is the first place to be cut off
        // by a notch or swept into a menu-bar manager's hidden section. Ask for a place near
        // the right instead. macOS remembers where it is dragged after that, and forgets
        // again whenever the item is removed.
        let place = "NSStatusItem Preferred Position \(Self.itemName)"
        if UserDefaults.standard.object(forKey: place) == nil { UserDefaults.standard.set(170, forKey: place) }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = Self.itemName
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        shownFace = ""
    }

    /// Take the icon out of the menu bar and put it back, for when it has been left in a
    /// place where it does not draw.
    func reseatItem() {
        NSStatusBar.system.removeStatusItem(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.makeItem()
            self.refresh()
            log("menu-bar item put back")
        }
    }

    /// End the talk and start taking feedback, or go back to the talk if that was too early.
    func toggleFeedback() {
        guard session.active else { return }
        if session.feedback { session.resumeTalk() } else { session.endTalk() }
        lastSlideChange = Date()
        refresh()
    }

    /// Show Spot's menu at the mouse, without going through the menu bar.
    func popUpMenu() {
        guard let menu = item.menu, !menuOpen else { return }
        menuOpen = true
        if cursor.hidden { cursor.set(false) }
        NSApp.activate(ignoringOtherApps: true)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)     // returns when the menu closes
        menuOpen = false
    }

    func applicationWillTerminate(_ note: Notification) { cleanUp() }

    /// Opening Spot again (Finder, Spotlight search, the Dock) shows the settings window.
    /// That is the way in when a menu-bar manager is hiding the icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    private func every(_ seconds: TimeInterval, _ body: @escaping () -> Void) {
        let t = Timer(timeInterval: seconds, repeats: true) { _ in body() }
        RunLoop.main.add(t, forMode: .common)
    }

    /// Put everything back: cursor, sleep, the remote's routing, Options+.
    private func cleanUp() {
        if session.active { stopSession() }
        focus.end()
        focus.settle()
        cursor.set(false)
        try? "visible".write(to: stateURL, atomically: true, encoding: .utf8)
        if remote.owned { remote.setOwned(false) }
        OptionsPlus.restore()
        log("Spot stopped")
    }

    // Opening a device that is also a keyboard needs Input Monitoring. A grant only takes
    // effect in a fresh process, so exit once it lands and let launchd start us again.
    private func checkAccess() {
        guard !remote.connected, remote.hid.openStatus != kIOReturnSuccess else { return }
        remote.needsPermission = true
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted {
            // At most once every five minutes, so a grant that somehow does not help cannot loop.
            let marker = cacheDir.appendingPathComponent("\(appLabel).restarted")
            let last = (try? marker.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == appLabel,
                  last.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
            FileManager.default.createFile(atPath: marker.path, contents: nil)
            log("Input Monitoring granted, restarting to pick it up")
            cleanUp()
            exit(75)
        } else if !askedForAccess {
            askedForAccess = true
            log("waiting for Input Monitoring permission (System Settings > Privacy & Security)")
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
    }

    // MARK: remote

    private func wireRemote() {
        remote.onClick = { [unowned self] b in
            if self.capturing { return }
            if self.verbose { log("\(b.rawValue) click") }
            if self.overlay.blackedOut { self.overlay.setBlackout(false) }
            self.overlay.dismissZoom()
            if b == .next { self.session.advance() } else { self.session.retreat() }
            // Figma has just changed slide; read the new number now and once more when it has settled.
            self.figma.poke()
            self.figma.poke(after: 0.6)
            if self.remote.navDiverted, let codes = self.store.settings.navKeys.codes {
                self.postKey(b == .next ? codes.0 : codes.1)
            }
        }
        remote.onHold = { [unowned self] b, down in
            if self.capturing { return }
            if self.verbose { log("\(b.rawValue) hold \(down ? "down" : "up")") }
            if b == .pointer {
                if down { self.overlay.pointerDown() } else { self.overlay.pointerUp() }
            } else if down {
                self.holdBegan(b)
            } else {
                self.holdEnded(b)
            }
        }
        remote.onMotion = { [unowned self] b, dx, dy in
            if self.capturing { return }
            if b == .pointer {
                self.overlay.move(dx, dy)
            } else {
                self.holdMoved(dx, dy)
            }
        }
        remote.onDouble = { [unowned self] in
            if self.capturing { return }
            if self.verbose { log("pointer double-click") }
            // A frame left open is closed by a double-click, before anything else it does.
            if self.overlay.dismissSticky() { return }
            switch self.store.settings.doubleClick {
            case .none: break
            case .cyclePointer: self.overlay.cycleMode()
            case .blackout: self.overlay.setBlackout(!self.overlay.blackedOut)
            case .toggleCursor: self.toggleCursor("remote")
            case .zoomSwap: self.overlay.swapZoom()
            case .pinZoom: self.overlay.togglePin(.lens)
            case .pinFull: self.overlay.togglePin(.zoom)
            }
        }
    }

    // MARK: holding Next or Back

    /// One hold of Next or Back, from press to release.
    private struct Hold {
        enum Kind {
            case startClock         // armed: the hold starts the clock
            case adjust             // changes the pointer style: zoom strength, frame size
            case motion             // an action that works by moving the remote
            case instant            // an action that fires on the press
        }
        var button: RemoteButton
        var kind: Kind
        var action = HoldAction.none
        var began = Date()
        var dx = 0, dy = 0
        /// The motion action is under way (the remote has moved far enough).
        var started = false
        var showedPointer = false
    }
    private var hold: Hold?

    private func holdBegan(_ b: RemoteButton) {
        let action = b == .next ? store.settings.holdNext : store.settings.holdBack
        // While armed, holding Next starts the clock without moving the slides.
        if b == .next && session.armed {
            hold = Hold(button: b, kind: .startClock)
            session.startClock()
        } else if b == .next && overlay.adjustable {
            // When the top button's style can be adjusted (zoom strength, frame size, line
            // height), holding Next shows it and moving the remote adjusts it.
            var h = Hold(button: b, kind: .adjust)
            h.showedPointer = !overlay.showing
            if h.showedPointer { overlay.pointerDown() }
            hold = h
        } else if action.needsMotion {
            // Wait to see whether the remote moves. If it does not, this is a "still" hold.
            hold = Hold(button: b, kind: .motion, action: action)
        } else {
            hold = Hold(button: b, kind: .instant, action: action)
            perform(action, true)
        }
    }

    private func holdMoved(_ dx: Int, _ dy: Int) {
        guard var h = hold else { return }
        defer { hold = h }
        switch h.kind {
        case .startClock, .instant:
            break
        case .adjust:
            overlay.adjust(dx, dy)
        case .motion:
            h.dx += dx
            h.dy += dy
            // A hand holding the remote "still" drifts by a few dozen counts in a second.
            if !h.started && abs(h.dx) + abs(h.dy) > 90 {
                h.started = true
                switch h.action {
                case .draw: overlay.inkDown()
                case .jump: jumpDialBegan()
                case .volume: tilt = 0
                default: break
                }
            }
            guard h.started else { return }
            switch h.action {
            case .draw: overlay.move(dx, dy)
            case .jump: jumpDialMoved(dx)
            case .volume: tiltVolume(dy)
            default: break
            }
        }
    }

    private func holdEnded(_ b: RemoteButton) {
        guard let h = hold, h.button == b else { return }
        hold = nil
        switch h.kind {
        case .startClock:
            break
        case .adjust:
            if h.showedPointer { overlay.pointerUp(sync: false) }
        case .instant:
            perform(h.action, false)
        case .motion:
            if h.started {
                switch h.action {
                case .draw: overlay.inkUp()
                case .jump: jumpDialEnded()
                default: break
                }
            } else {
                // Held and kept still, for however long: the button's other job.
                performStill(b == .next ? store.settings.holdNextStill : store.settings.holdBackStill)
            }
        }
    }

    private func performStill(_ action: StillAction) {
        switch action {
        case .none: break
        case .timeCheck: timeCheck()
        case .blackout: overlay.setBlackout(!overlay.blackedOut)
        case .toggleCursor: toggleCursor("remote")
        case .endTalk: toggleFeedback()
        }
    }

    /// Tap out the minutes left (or, with no length set, the minutes gone), softly: see
    /// `Buzz.minutes`. One drawn-out tap means time is up.
    func timeCheck() {
        guard session.active, !session.feedback else {
            remote.buzz(.tick)
            return
        }
        if let left = session.remaining {
            remote.buzz(left <= 0 ? .over : .minutes(left))
            log("time check: \(left <= 0 ? "time is up" : mmss(left) + " left")")
        } else {
            remote.buzz(.minutes(session.elapsed))
            log("time check: \(mmss(session.elapsed)) gone")
        }
    }

    // MARK: jumping to a slide

    private var dialValue = 0.0
    private var dialFrom = 0
    private var jumpTimer: Timer?
    /// Slides are being stepped through on the way to a jump's target; the session does not
    /// need to hear about each one.
    private var jumping = false

    private var deckSize: Int {
        max(figma.total ?? figma.knownTotal ?? 0, session.talk?.lastSlide ?? 0, figma.slide ?? 1)
    }

    private func jumpDialBegan() {
        guard let now = figma.slide, figma.presenting else {
            remote.buzz(.tick)
            return
        }
        dialFrom = now
        dialValue = Double(now)
        showDial()
    }

    private func jumpDialMoved(_ dx: Int) {
        guard dialFrom > 0 else { return }
        // Right for later slides, left for earlier. A slow turn steps one at a time, a
        // quick sweep covers a lot of ground.
        dialValue += Double(dx) * (0.007 + 0.0001 * Double(abs(dx)))
        dialValue = min(max(dialValue, 1), Double(max(deckSize, 1)))
        showDial()
    }

    private func showDial() {
        let n = Int(dialValue.rounded())
        var note = "of \(deckSize)"
        if let section = session.talk?.section(forSlide: n) { note = section.name }
        else if let last = session.talk?.lastSlide, last > 0, n > last { note = "backup, of \(deckSize)" }
        overlay.showDial("Slide \(n)", note: note)
    }

    private func jumpDialEnded() {
        overlay.showDial(nil)
        guard dialFrom > 0 else { return }
        let target = Int(dialValue.rounded())
        let from = dialFrom
        dialFrom = 0
        if target != from { jump(to: target) }
    }

    /// Go to a slide by pressing the arrow keys for Figma, watching the slide number until
    /// it reads the target. Slides with builds need more than one press each, which is why
    /// this counts slides and not presses.
    func jump(to target: Int) {
        // Only in present mode. In the editor the arrow keys nudge whatever is selected.
        guard AXIsProcessTrusted(), figma.pid != 0, figma.slide != nil, figma.presenting else {
            log("no jump: Figma is not in present mode")
            remote.buzz(.tick)
            return
        }
        log("jumping from slide \(figma.slide ?? 0) to \(target)")
        jumpTimer?.invalidate()
        jumping = true
        let before = figma.interval
        figma.interval = 0.08
        var presses = 0, stuck = 0, last = figma.slide
        let t = Timer(timeInterval: 0.075, repeats: true) { [weak self] timer in
            guard let self = self else { return }
            let now = self.figma.slide
            if now != last { stuck = 0; last = now } else { stuck += 1 }
            guard let here = now, here != target, presses < 600, stuck < 30, self.figma.presenting else {
                timer.invalidate()
                self.figma.interval = before
                self.jumping = false
                self.session.setSlide(self.figma.slide, total: self.figma.total, presenting: self.figma.presenting)
                self.lastSlideChange = Date()
                log("jump ended on slide \(now.map(String.init) ?? "?") after \(presses) presses")
                return
            }
            // Only press again once the last press has had its effect, or has had time to.
            if stuck == 0 || stuck % 3 == 0 || presses == 0 {
                let code: CGKeyCode = here < target ? 124 : 123          // right, left arrow
                for down in [true, false] {
                    CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.postToPid(self.figma.pid)
                }
                presses += 1
                self.figma.poke(after: 0.02)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        jumpTimer = t
    }

    private func perform(_ action: HoldAction, _ down: Bool) {
        switch action {
        case .none: break
        case .draw, .jump, .volume: break          // these start when the remote moves
        case .blackout: if down { overlay.setBlackout(!overlay.blackedOut) }
        case .toggleCursor: if down { toggleCursor("remote") }
        case .clock: if down { session.toggleClock() }
        case .endTalk: if down { toggleFeedback() }
        case .pinZoom: if down { overlay.togglePin(.lens) }
        case .pinFull: if down { overlay.togglePin(.zoom) }
        case .cyclePointer: if down { overlay.cycleMode() }
        }
    }

    /// Tilting up while holding raises the volume, down lowers it.
    private func tiltVolume(_ dy: Int) {
        tilt -= dy
        guard abs(tilt) >= 50, Date().timeIntervalSince(lastVolume) > 0.08 else { return }
        let change = tilt / 50 * 3
        tilt %= 50
        lastVolume = Date()
        NSAppleScript(source: "set volume output volume ((output volume of (get volume settings)) + \(change))")?
            .executeAndReturnError(nil)
    }

    private func postKey(_ code: CGKeyCode) {
        guard AXIsProcessTrusted() else {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            return
        }
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
        }
    }

    // MARK: ownership

    private var shouldOwn: Bool {
        if capturing { return captureOwns }
        switch store.settings.ownership {
        case .always: return true
        case .presenting: return session.active
        case .never: return false
        }
    }

    private func updateOwnership() {
        // A capture routes the buttons itself, step by step.
        if capturing { return }
        let own = shouldOwn
        let nav = own && store.settings.navKeys != .native
        remote.navDiverted = nav
        if own && !remote.owned {
            guard !taking else { appliedNav = nav; return }
            taking = true
            if session.active && OptionsPlus.running { session.notice = "Taking over the remote from Logi Options+…" }
            OptionsPlus.stop { [weak self] in
                guard let self = self else { return }
                self.taking = false
                guard self.shouldOwn else { OptionsPlus.restore(); return }
                self.remote.setOwned(true)
                if self.session.active { self.session.notice = self.session.armed ? Session.armedNotice : "" }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.remote.verify() }
            }
        } else if !own && remote.owned {
            remote.setOwned(false)
            OptionsPlus.restore()
        } else if own && nav != appliedNav {
            remote.apply()
        }
        appliedNav = nav
    }

    /// Options+ can come back on its own (login, its settings app being opened). While Spot
    /// is meant to be in control, stop it again and rewrite the routing.
    private func guardOwnership() {
        guard shouldOwn, !taking else { return }
        if OptionsPlus.installed && OptionsPlus.running {
            log("Logi Options+ is running again, stopping it")
            taking = true
            OptionsPlus.stop { [weak self] in
                guard let self = self else { return }
                self.taking = false
                if self.shouldOwn { self.remote.apply() } else { OptionsPlus.restore() }
            }
        } else {
            remote.verify()
        }
    }

    private func settingsChanged() {
        let s = store.settings
        if s.practice && !practiceWas && s.practiceDay != Self.today { store.settings.practiceDay = Self.today }
        practiceWas = s.practice
        overlay.apply(s)
        remote.strength = UInt8(min(max(s.buzzStrength, 0), 255))
        remote.softStrength = UInt8(min(max(s.tapStrength, 20), 255))
        if s.navKeys != .native && !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        updateOwnership()
        if session.active { showHUD() }
        refresh()
    }

    // MARK: sessions

    func startSession(_ mode: Session.Mode) {
        guard !session.active else { return }
        expirePractice()
        let s = store.settings
        session.start(mode, talk: talkForOpenDeck(), armed: s.armedStart)
        runFolder = nil
        audioOffset = 0
        if s.practice, let folder = RunFolder.create(talk: session.talk?.name ?? "") {
            runFolder = folder
            recorder.start(to: RunFolder.audio(folder), began: { [weak self] at in
                guard let self = self else { return }
                // The answer to the permission prompt can arrive after the session has gone.
                guard self.session.active, self.runFolder == folder else { self.recorder.stop(); return }
                self.audioOffset = at.timeIntervalSince(self.session.began ?? at)
                self.session.recording = true
                log("recording to \(folder.lastPathComponent)")
            }, denied: { [weak self] in
                self?.session.notice = "No microphone access: this run is not recorded"
                log("microphone unavailable, not recording")
            })
        }
        hold = nil
        autoStarted = false
        cursorBefore = cursor.hidden
        if s.hideCursor {
            cursor.set(true)
            sessionHides = true
            autoHide = s.revealOnMouse
            // The remote never moves the system cursor while Spot controls it, so any
            // movement here is the real mouse or trackpad.
            let moved: () -> Void = { [weak self] in
                guard let self = self else { return }
                self.lastMouse = Date()
                if self.sessionHides && self.autoHide && self.cursor.hidden { self.cursor.set(false) }
            }
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { _ in moved() }
            // A global monitor never sees events that go to Spot's own windows.
            ownMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown]) { event in
                moved()
                return event
            }
        }
        if s.keepAwake {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Spot is presenting" as CFString, &awake)
        }
        if s.doNotDisturb { focus.begin() }
        focus.refresh()
        runShortcut(s.startShortcut)
        figma.interval = 0.4
        session.warnings = preflight()
        showHUD()
        updateOwnership()
        refresh()
    }

    func stopSession() {
        guard session.active else { return }
        let mode = session.mode
        recorder.stop()
        var record = session.stop()
        if let folder = runFolder {
            runFolder = nil
            record.practice = true
            if record.duration >= 5 || record.wallDuration >= 30 {
                record.folder = folder.path
                record.audioOffset = audioOffset
                RunFolder.save(record)
                if store.settings.autoTranscribe && RunFolder.hasAudio(record) { transcriber.start(folder, settings: store.settings) }
            } else {
                try? FileManager.default.removeItem(at: folder)      // an accidental start
            }
        }
        autoStarted = false
        autoStop?.cancel()
        demo?.invalidate()
        overlay.reset()
        hud.hide()
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
        if let m = ownMouseMonitor { NSEvent.removeMonitor(m) }
        mouseMonitor = nil
        ownMouseMonitor = nil
        autoHide = false
        sessionHides = false
        cursor.set(cursorBefore)
        if awake != 0 {
            IOPMAssertionRelease(awake)
            awake = 0
        }
        focus.end()
        runShortcut(store.settings.stopShortcut)
        figma.interval = 2
        store.add(record)
        if mode == .rehearsing && !record.steps.isEmpty { saveRehearsal(record) }
        // After a rehearsal, go straight to how the time was spent. Never after a real talk:
        // a window must not pop up in front of an audience.
        // With recording always on there is no telling practice from the real thing, so then
        // the review waits to be opened.
        let practising = mode == .rehearsing || (record.practice && !store.settings.recordAlways)
        if practising && (record.duration >= 5 || !record.folder.isEmpty) { openSettings(tab: SettingsTab.review.rawValue) }
        updateOwnership()
        refresh()
    }

    private func saveRehearsal(_ run: RunRecord) {
        var talk = store.selectedTalk ?? {
            let f = DateFormatter()
            f.dateFormat = "MMM d, h:mm a"
            var t = Talk()
            t.name = "Talk, \(f.string(from: Date()))"
            t.targetMinutes = max(1, (run.duration / 60).rounded(.up))
            return t
        }()
        talk.steps = run.steps
        talk.rehearsedDuration = run.duration
        talk.rehearsedBySlide = run.bySlide
        store.update(talk)
        store.settings.selectedTalk = talk.id
        log("rehearsal saved to \"\(talk.name)\": \(run.steps.count) \(run.bySlide ? "slide changes" : "presses") in \(mmss(run.duration))")
    }

    /// The talk for a session: the one linked to the deck Figma has open, else the selected
    /// one, unless that belongs to a different deck.
    private func talkForOpenDeck() -> Talk? {
        let key = figma.deckKey
        if !key.isEmpty, let linked = store.talks.first(where: { $0.figmaKey == key }) {
            if store.settings.selectedTalk != linked.id { store.settings.selectedTalk = linked.id }
            return linked
        }
        guard let chosen = store.selectedTalk else { return nil }
        return chosen.figmaKey.isEmpty || key.isEmpty ? chosen : nil
    }

    /// Figma entered or left present mode.
    private func figmaPresenting(_ on: Bool) {
        autoStop?.cancel()
        guard store.settings.autoSession else { return }
        if on {
            guard !session.active else { return }
            log("Figma is presenting \"\(figma.deckName)\": starting a session")
            startSession(.presenting)
            autoStarted = true
        } else if session.active && autoStarted {
            // Figma's page reloads on the way into present mode, so wait before believing it has left.
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.figma.presenting, self.session.active, self.autoStarted else { return }
                // After the talk people leave present mode to click around the deck. The
                // session, and the recording, carry on until it is stopped or goes quiet.
                if self.session.feedback {
                    log("Figma left present mode during feedback: the session stays on")
                    return
                }
                log("Figma left present mode: ending the session")
                self.stopSession()
            }
            autoStop = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        }
    }

    /// Practice mode lasts for the day it was switched on.
    private func expirePractice() {
        let s = store.settings
        guard s.practice, !s.recordAlways, s.practiceDay != Self.today else { return }
        log("recording was switched on \(s.practiceDay.isEmpty ? "earlier" : s.practiceDay): switching it off")
        practiceWas = false
        store.settings.practice = false
    }

    private static var today: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    /// What could go wrong with this session, checked before the clock starts.
    private func preflight() -> [String] {
        var out: [String] = []
        let s = store.settings
        if s.practice {
            out.append(Recorder.permission == .denied || Recorder.permission == .restricted
                       ? "Recording is on, but there is no microphone access: see Settings, Setup"
                       : "This session is being recorded")
        }
        if !remote.connected {
            out.append("Remote asleep: press a button to wake it")
        } else if let b = remote.battery, b <= 20 {
            out.append("Remote battery at \(b)%")
        }
        if !figma.trusted {
            out.append("Cannot read Figma: see Settings, Setup")
        } else if !figma.running {
            out.append("Figma is not open: pace counts presses of Next")
        }
        if session.talk == nil {
            out.append("No talk for this deck: clock only")
        } else if session.plan == nil, figma.slide != nil, session.talk?.lastSlide == 0, figma.total == nil {
            out.append("No last slide set: pace starts at the first slide change")
        }
        if s.doNotDisturb && !focus.installed { out.append("Do Not Disturb is not set up: see Settings, Setup") }
        let wantsZoom = [.zoomSwap, .pinZoom, .pinFull].contains(s.doubleClick) || s.pointerMode.magnifies
        if wantsZoom && !ScreenFeed.allowed { out.append("Zoom needs Screen Recording: see Settings, Setup") }
        return out
    }

    /// With one display the clock panel shares the screen with the slides. That is fine on
    /// a laptop by itself, where the panel is left out of anything shared to a call, and
    /// not fine when the display is mirrored to a projector.
    private var hudFitsSingleScreen: Bool {
        let s = store.settings
        if s.hudOnSingleScreen { return true }
        guard let screen = Screens.audience(s.audienceScreen) else { return false }
        return !Screens.mirrored(screen)
    }

    private func showHUD() {
        let s = store.settings
        guard s.showHUD else { hud.hide(); return }
        if let screen = Screens.presenter(s.audienceScreen) {
            hud.show(on: screen, session: session, remote: remote)
        } else if hudFitsSingleScreen, let screen = Screens.audience(s.audienceScreen) {
            hud.show(on: screen, session: session, remote: remote)
        } else {
            hud.hide()
        }
    }

    private func runShortcut(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        p.arguments = ["run", name]
        p.standardInput = FileHandle.nullDevice
        try? p.run()
    }

    // MARK: cursor

    func toggleCursor(_ source: String) {
        // The remote and a keystroke Options+ sends for the same press can both land here.
        guard Date().timeIntervalSince(lastToggle) > 0.4 else { return }
        setCursorHidden(!cursor.hidden, source)
    }

    func setCursorHidden(_ hide: Bool, _ source: String) {
        lastToggle = Date()
        // A manual choice during a session sticks: shown stays shown, hidden goes back to automatic.
        if session.active {
            sessionHides = hide
            autoHide = hide && store.settings.hideCursor && store.settings.revealOnMouse
        }
        guard hide != cursor.hidden else { return }
        cursor.set(hide)
        log("cursor \(hide ? "hidden" : "shown") (\(source))")
        refresh()
        remote.buzz(hide ? .tick : .double)
    }

    // MARK: AppActions

    func testBuzz() { remote.buzz(.long) }
    func testTaps() { remote.buzz(.minutes(27 * 60)) }
    func testNudge() { remote.buzz(.behind) }

    /// Draw a figure of eight with the pointer so a setting can be judged without the remote.
    func demoPointer() {
        demo?.invalidate()
        overlay.pointerDown()
        let begin = Date()
        let t = Timer(timeInterval: 0.01, repeats: true) { [weak self] timer in
            guard let self = self else { return }
            let e = Date().timeIntervalSince(begin)
            if e > 3 {
                timer.invalidate()
                self.overlay.pointerUp(sync: false)
                return
            }
            let a = e * 2 * .pi / 1.5
            self.overlay.move(Int((cos(a) * 9).rounded()), Int((cos(2 * a) * 7).rounded()))
        }
        RunLoop.main.add(t, forMode: .common)
        demo = t
    }

    // MARK: menu

    private func refresh() {
        let name: String
        switch session.mode {
        case .presenting: name = "play.rectangle.fill"
        case .rehearsing: name = "record.circle"
        case .idle: name = cursor.hidden ? "cursorarrow.slash" : "cursorarrow.rays"
        }
        var text = ""
        if session.feedback {
            text = "Q " + mmss(session.feedbackElapsed)
        } else if session.active && store.settings.menuBarTimer {
            if let left = session.remaining {
                text = left >= 0 ? mmss(left) : "+" + mmss(left)
            } else {
                text = mmss(session.elapsed)
            }
        }
        let face = name + "|" + text
        if face != shownFace {
            shownFace = face
            item.button?.image = statusImage(symbol: name, text: text)
        }
        let state = cursor.hidden ? "hidden" : "visible"
        if state != writtenState {
            writtenState = state
            try? state.write(to: stateURL, atomically: true, encoding: .utf8)
        }
    }

    /// The icon, with the clock drawn into it during a session. The clock is part of the
    /// picture and not the item's title on purpose: menu-bar managers (Thaw, Ice, Bartender)
    /// tell items apart by their title, so a title that changes every second looks to them
    /// like a stream of new items, each filed under "hidden".
    private func statusImage(symbol: String, text: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        guard let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: "Spot")?.withSymbolConfiguration(config) else { return nil }
        guard !text.isEmpty else {
            icon.isTemplate = true
            return icon
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                                                    .foregroundColor: NSColor.black]
        let label = (text as NSString).size(withAttributes: attrs)
        let size = NSSize(width: ceil(icon.size.width + 5 + label.width), height: ceil(max(icon.size.height, label.height)))
        let image = NSImage(size: size, flipped: false) { _ in
            icon.draw(in: NSRect(x: 0, y: (size.height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height))
            (text as NSString).draw(at: NSPoint(x: icon.size.width + 5, y: (size.height - label.height) / 2), withAttributes: attrs)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Spot"
        return image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
            return i
        }
        if session.mode == .rehearsing {
            _ = add("Finish Rehearsal (\(mmss(session.elapsed)))", #selector(menuStop))
        } else {
            _ = add(session.active ? "Stop Presenting (\(mmss(session.elapsed)))" : "Start Presenting",
                    #selector(menuPresent), "p", [.control, .option])
            if !session.active { _ = add("Rehearse", #selector(menuRehearse)) }
            if session.active {
                _ = add(session.feedback ? "Back to the Talk" : "End Talk, Start Feedback", #selector(menuFeedback), "e", [.control, .option])
            }
        }
        if session.active, let line = Optional(session.paceText), !line.isEmpty {
            menu.addItem(withTitle: line, action: nil, keyEquivalent: "")
        }

        let talks = NSMenu()
        let none = talks.addItem(withTitle: "No talk (just a clock)", action: #selector(menuTalk(_:)), keyEquivalent: "")
        none.target = self
        none.state = store.selectedTalk == nil ? .on : .off
        for t in store.talks {
            let i = talks.addItem(withTitle: "\(t.name)  (\(mmss(t.target))\(t.hasRehearsal ? ", rehearsed" : ""))",
                                  action: #selector(menuTalk(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = t.id
            i.state = t.id == store.settings.selectedTalk ? .on : .off
        }
        let practice = add("Record Sessions", #selector(menuPractice))
        practice.state = store.settings.practice ? .on : .off
        practice.isEnabled = !session.active
        let talkItem = menu.addItem(withTitle: "Talk: \(store.selectedTalk?.name ?? "none")", action: nil, keyEquivalent: "")
        talkItem.submenu = talks
        talkItem.isEnabled = !session.active

        menu.addItem(.separator())
        let styles = NSMenu()
        for m in PointerMode.allCases {
            let i = styles.addItem(withTitle: m.title, action: #selector(menuStyle(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = m.rawValue
            i.state = m == store.settings.pointerMode ? .on : .off
        }
        menu.addItem(withTitle: "Pointer", action: nil, keyEquivalent: "").submenu = styles
        _ = add(cursor.hidden ? "Show Cursor" : "Hide Cursor", #selector(menuCursor), "c", [.control, .option])

        menu.addItem(.separator())
        let status: String
        if remote.connected {
            status = "Spotlight: " + (remote.battery.map { "\($0)%" } ?? "connected") + (remote.owned ? ", controlled by Spot" : "")
        } else if remote.needsPermission {
            status = "Spotlight: needs Input Monitoring"
        } else {
            status = "Spotlight: not connected"
        }
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        if let s = figma.slide {
            menu.addItem(withTitle: "Figma: slide \(s)" + (figma.total.map { " of \($0)" } ?? ""), action: nil, keyEquivalent: "")
        } else if !figma.trusted {
            menu.addItem(withTitle: "Figma: needs Accessibility", action: nil, keyEquivalent: "")
        }
        if !store.runs.isEmpty { _ = add("Review Last Run", #selector(menuReview)) }
        _ = add("Settings…", #selector(menuSettings), ",", [.command])
        menu.addItem(.separator())
        _ = add("Quit Spot", #selector(menuQuit), "q", [.command])
    }

    @objc private func menuPresent() { if session.active { stopSession() } else { startSession(.presenting) } }
    @objc private func menuRehearse() { startSession(.rehearsing) }
    @objc private func menuStop() { stopSession() }
    @objc private func menuCursor() { toggleCursor("menu") }
    @objc private func menuSettings() { openSettings() }
    @objc private func menuFeedback() { toggleFeedback() }
    @objc private func menuPractice() { store.settings.practice.toggle() }
    @objc private func menuReview() { openSettings(tab: SettingsTab.review.rawValue) }
    @objc private func menuTalk(_ sender: NSMenuItem) { store.settings.selectedTalk = sender.representedObject as? UUID }
    @objc private func menuStyle(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let m = PointerMode(rawValue: raw) { store.settings.pointerMode = m }
    }

    @objc private func menuQuit() {
        cleanUp()
        // Under launchd the job restarts on exit; unloading it is what actually quits.
        if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == appLabel {
            OptionsPlus.launchctl(["bootout", "gui/\(getuid())/\(appLabel)"])
        }
        exit(0)
    }

    func openSettings(tab: Int = 0) {
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 820),
                             styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Spot"
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        settingsWindow?.contentView = NSHostingView(
            rootView: SettingsView(store: store, session: session, remote: remote, figma: figma, focus: focus,
                                   transcriber: transcriber, actions: self,
                                   tab: tab == SettingsTab.trends.rawValue ? SettingsTab.review.rawValue : tab,
                                   opensOnTrends: tab == SettingsTab.trends.rawValue))
        focus.refresh()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: traces

    /// Hold the remote away from Options+, with its buttons left in their built-in mode, so
    /// a trace can show the remote as it comes before showing what Spot changes.
    private func beginCapture() {
        guard !session.active, !capturing else { return }
        capturing = true
        captureOwns = false
        captureTouched = Date()
        overlay.live = false
        log("capture: taking the remote from Logi Options+")
        OptionsPlus.stop { [weak self] in
            guard let self = self, self.capturing else { return }
            self.remote.navDiverted = false
            if self.remote.owned { self.remote.setOwned(false) } else { self.remote.apply() }
        }
    }

    /// Route the buttons for the next step of a capture: "builtin" leaves them all with the
    /// remote, "owned" takes what Spot takes by default, and "diverted" takes the Next and
    /// Back clicks as well. Options+ stays stopped throughout: starting it again here would
    /// put its conversation with the remote into the trace.
    private func setCaptureMode(_ mode: String) {
        guard capturing else { return }
        captureOwns = mode != "builtin"
        remote.navDiverted = mode == "diverted"
        if remote.owned == captureOwns { remote.apply() } else { remote.setOwned(captureOwns) }
    }

    /// The report descriptor goes beside the traces, as rows of hex.
    private func writeDescriptor() {
        guard tracer.recording, let d = remote.hid.descriptor, !d.isEmpty else { return }
        let rows = stride(from: 0, to: d.count, by: 16).map { at in
            d[at..<min(at + 16, d.count)].map { String(format: "%02x", $0) }.joined(separator: " ")
        }
        let head = ["# The HID report descriptor of the Logitech Spotlight (046D:B503) over Bluetooth LE,",
                    "# as macOS gives it: \(d.count) bytes. It lays out every report the remote sends and takes."]
        let url = URL(fileURLWithPath: tracer.path).deletingLastPathComponent().appendingPathComponent("report-descriptor.hex")
        try? ((head + rows).joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func endCapture() {
        guard capturing else { return }
        tracer.stop()
        capturing = false
        captureOwns = false
        remote.navDiverted = false
        if shouldOwn {
            // A capture that was cut off can leave the remote taken, with other routing.
            let was = remote.owned
            updateOwnership()
            if was { remote.apply() }
        } else {
            if remote.owned { remote.setOwned(false) }
            OptionsPlus.restore()
        }
        log("capture: done")
    }

    /// `path` arrives percent-encoded, because commands are split at spaces.
    private func startTrace(_ path: String, title: String) {
        guard capturing, let plain = path.removingPercentEncoding else { return }
        // So that the header lists them and the readings can name them. Asked before the
        // file is open, and only if not known already.
        if remote.connected { for id in [Feature.featureSet, Feature.name, Feature.firmware] { _ = try? remote.hid.index(of: id) } }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        tracer.start(URL(fileURLWithPath: plain), title: title, header: [
            ("device", "Logitech Spotlight, 046D:B503, over Bluetooth LE"),
            ("firmware", remote.firmware.isEmpty ? "unknown" : remote.firmware),
            ("captured", "\(stamp.string(from: Date())) with Spot \(version)"),
            ("owned", remote.owned ? "yes" : "no"),
            ("next and back", remote.navDiverted ? "sent to software" : "typed by the remote"),
        ], features: remote.hid.known, own: HidPP.swId)
    }

    // MARK: commands and hot keys

    @objc private func command(_ note: Notification) {
        let parts = ((note.object as? String) ?? "").split(separator: " ").map(String.init)
        guard let verb = parts.first else { return }
        if verb.hasPrefix("capture.") || verb.hasPrefix("trace.") { captureTouched = Date() }
        switch verb {
        case "cursor.hide": setCursorHidden(true, "command")
        case "cursor.show": setCursorHidden(false, "command")
        case "cursor.toggle": setCursorHidden(!cursor.hidden, "command")
        case "present.start": startSession(.presenting)
        case "rehearse.start": startSession(.rehearsing)
        case "present.stop", "rehearse.stop": stopSession()
        case "settings": openSettings(tab: parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
        case "settings.close": settingsWindow?.orderOut(nil)
        case "demo": demoPointer()
        case "feedback": toggleFeedback()
        case "timecheck": timeCheck()
        case "nudge": testNudge()
        case "capture.begin": beginCapture()
        case "capture.mode": if parts.count > 1 { setCaptureMode(parts[1]) }
        case "capture.describe":
            remote.describeItself()
            writeDescriptor()
            tracer.note(Trace.allAsked)
        case "capture.buzz":
            let kind = parts.count > 1 ? parts[1] : "tap"
            remote.buzz(kind == "long" ? .long : kind == "short" ? .tick : Buzz(pulses: [], millis: [Buzz.one]))
        case "capture.end": endCapture()
        case "trace.start": if parts.count > 1 { startTrace(parts[1], title: parts.dropFirst(2).joined(separator: " ")) }
        case "trace.note": tracer.note(parts.dropFirst().joined(separator: " "))
        case "trace.stop": tracer.stop()
        case "jump": if parts.count > 1, let n = Int(parts[1]) { jump(to: n) }
        case "reseat": reseatItem()
        case "menu": popUpMenu()
        case "practice.on": store.settings.practice = true
        case "practice.off": store.settings.practice = false
        case "practice.always":
            store.settings.recordAlways = true
            store.settings.practice = true
        case "where":
            let w = item.button?.window
            log("overlay: \(overlay.debugState)")
            log("figma: slide=\(String(describing: figma.slide)) total=\(String(describing: figma.total)) presenting=\(figma.presenting) deck=\(figma.deckName)")
            log("focus: active=\(String(describing: FocusControl.active)) installed=\(focus.installed) owed=\(focus.owed)")
            log("menu-bar item: visible=\(item.isVisible) frame=\(w.map { NSStringFromRect($0.frame) } ?? "none") screen=\(w?.screen?.localizedName ?? "none") onscreen=\(w?.occlusionState.contains(.visible) ?? false)")
        case "sim": if parts.count > 1 { remote.simulate(parts[1], parts.dropFirst(2).compactMap { Int($0) }) }
        case "quit": menuQuit()
        default: log("unknown command \(verb)")
        }
    }

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<AppController>.fromOpaque(ctx!).takeUnretainedValue()
            switch id.id {
            case 1: me.toggleCursor("hotkey")
            case 2: me.menuPresent()
            case 3: me.openSettings()
            case 5: me.toggleFeedback()
            default: DispatchQueue.main.async { me.popUpMenu() }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        // C: cursor. P: present. S: settings. M: the menu itself, under the mouse, for when
        // the menu-bar icon is out of sight.
        for (n, code) in [(UInt32(1), kVK_ANSI_C), (UInt32(2), kVK_ANSI_P), (UInt32(3), kVK_ANSI_S), (UInt32(4), kVK_ANSI_M),
                          (UInt32(5), kVK_ANSI_E)] {
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey),
                                         EventHotKeyID(signature: 0x53504F54, id: n), GetApplicationEventTarget(), 0, &ref)
            if st != noErr { log("could not register hot key \(n) (status \(st))") }
        }
    }
}
