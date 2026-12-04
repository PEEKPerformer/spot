// What the audience sees: a pointer driven by the remote's motion, a zoom, ink strokes, and
// a blackout. Everything is drawn in a click-through window above the slides, so the system
// cursor never has to move or show.
//
// The two zoom styles magnify a live copy of the screen (video keeps playing inside them),
// taken with ScreenCaptureKit with Spot's own windows left out so the zoom never sees itself.

import AppKit
import QuartzCore
import ScreenCaptureKit

// MARK: - Live copy of the audience screen

final class ScreenFeed: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private var starting = false
    private var wanted = false
    private var config: SCStreamConfiguration?
    private var fast = false
    /// The most recent frame, so a zoom has something to show the instant it opens.
    private(set) var latest: IOSurface?
    private let queue = DispatchQueue(label: "land.bfer.spot.feed", qos: .userInteractive)
    /// Called on the main thread with each new frame.
    var onFrame: ((IOSurface) -> Void)?

    /// The preflight answer is fixed at launch, so a grant made since then is found by asking
    /// ScreenCaptureKit directly (see `recheck`).
    static var allowed: Bool { CGPreflightScreenCaptureAccess() || grantedSinceLaunch }
    private static var grantedSinceLaunch = false
    var running: Bool { stream != nil }

    static func recheck() {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            if let c = content, !c.displays.isEmpty { DispatchQueue.main.async { grantedSinceLaunch = true } }
        }
    }

    func start(_ screen: NSScreen) {
        wanted = true
        guard stream == nil, !starting else { return }
        guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return }
        starting = true
        let scale = screen.backingScaleFactor
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let content = content, let display = content.displays.first(where: { $0.displayID == id }) else {
                    self.starting = false
                    log("screen capture unavailable: \(error?.localizedDescription ?? "display not found")")
                    return
                }
                let me = content.applications.filter { $0.processID == getpid() }
                let cfg = SCStreamConfiguration()
                cfg.width = Int(CGFloat(display.width) * scale)
                cfg.height = Int(CGFloat(display.height) * scale)
                cfg.minimumFrameInterval = self.fast ? CMTime(value: 1, timescale: 30) : CMTime(value: 1, timescale: 2)
                self.config = cfg
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                cfg.queueDepth = 3
                let s = SCStream(filter: SCContentFilter(display: display, excludingApplications: me, exceptingWindows: []),
                                 configuration: cfg, delegate: self)
                do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue) } catch {
                    self.starting = false
                    log("screen capture failed to attach: \(error.localizedDescription)")
                    return
                }
                s.startCapture { err in
                    DispatchQueue.main.async {
                        self.starting = false
                        if let err = err {
                            log("screen capture failed to start: \(err.localizedDescription)")
                        } else if self.wanted {
                            self.stream = s
                        } else {
                            s.stopCapture(completionHandler: nil)
                        }
                    }
                }
            }
        }
    }

    func stop() {
        wanted = false
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        latest = nil
    }

    /// Full frame rate while a zoom is on screen, a trickle otherwise: the feed stays warm
    /// through a session without costing much.
    func setFast(_ on: Bool) {
        guard on != fast else { return }
        fast = on
        guard let s = stream, let cfg = config else { return }
        cfg.minimumFrameInterval = on ? CMTime(value: 1, timescale: 30) : CMTime(value: 1, timescale: 2)
        s.updateConfiguration(cfg) { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sample.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        DispatchQueue.main.async {
            self.latest = surface
            self.onFrame?(surface)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            self.stream = nil
            log("screen capture stopped: \(error.localizedDescription)")
        }
    }
}

// MARK: - Overlay

final class OverlayView: NSView {
    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class Overlay {
    private var window: NSWindow?
    private var screen: NSScreen?
    private let root = CALayer()
    private let zoomed = CALayer()          // the whole screen, magnified
    private let dim = CAShapeLayer()
    private let lens = CALayer()            // a round magnifying glass
    private let lensRing = CAShapeLayer()
    private let trail = CAShapeLayer()
    private let dot = CALayer()
    private let ring = CAShapeLayer()
    private let inkHost = CALayer()
    private let black = CALayer()
    private let dialBox = CALayer()
    private let dialText = CATextLayer()
    private let dialNote = CATextLayer()
    private var dialShown = false
    private let feed = ScreenFeed()
    /// What is content and what is background on the screen, for fitting the frame.
    private var mask: ContentMask?
    private var maskFrom: IOSurface?
    private var snapped: CGRect?
    private var framed = CGRect.zero

    private var settings = Settings()
    private var mode = PointerMode.laser
    private var position = CGPoint.zero        // in the window, points, origin bottom-left
    private var velocity = CGVector.zero
    private var hasPosition = false
    private var pointing = false               // the button is down
    private var visible = false                // something is on screen (may outlast the button)
    private var pinned = false
    private var modeBeforePin: PointerMode?
    /// Zoom strength set from the remote this session; the saved setting when nil.
    private var zoomBoost: Double?
    /// Frame size and line height set from the remote this session.
    private var frameSize: CGSize?
    private var lineBoost: CGFloat?
    private var zoomLevel: CGFloat { CGFloat(max(zoomBoost ?? settings.zoomFactor, 1)) }
    private var linger: DispatchWorkItem?
    private var history: [(CGPoint, CFTimeInterval)] = []
    private var trailTimer: Timer?
    private var stroke: CAShapeLayer?
    private var strokePath: CGMutablePath?
    private var askedForScreen = false
    private(set) var blackedOut = false

    /// Spot is driving the remote, so the screen feed is worth keeping warm.
    var live = false { didSet { if live != oldValue { live ? prewarm() : feed.stop(); updatePresence() } } }
    /// Zoom was asked for but macOS has not allowed screen capture.
    var onNeedsScreenAccess: (() -> Void)?

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.rebuild() }
        feed.onFrame = { [weak self] surface in
            guard let self = self, self.visible else { return }
            if self.mode == .frame {
                // A fresh look at the slide, for a frame that is still being aimed.
                if self.pointing && self.snapping { self.place() }
                return
            }
            guard self.mode.magnifies else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // The magnified view stays clear until there is a picture to put in it. Opening
            // on an empty view shows a black screen for the moment the capture takes to start.
            if self.mode == .lens {
                self.lens.contents = surface
                self.lens.opacity = 1
            } else {
                self.zoomed.contents = surface
                self.zoomed.opacity = 1
            }
            CATransaction.commit()
        }
    }

    func apply(_ s: Settings) {
        let moved = s.audienceScreen != settings.audienceScreen
        let restyled = s.pointerMode != settings.pointerMode
        settings = s
        if restyled || window == nil { mode = s.pointerMode }
        if moved || window == nil { feed.stop(); rebuild() } else { style() }
        prewarm()
    }

    /// One line for troubleshooting (`spot where`).
    var debugState: String {
        "mode=\(mode.rawValue) zoom=\(String(format: "%.2f", Double(zoomLevel))) visible=\(visible) pinned=\(pinned) pointing=\(pointing) pos=\(Int(position.x)),\(Int(position.y)) window=\(window != nil) capture.allowed=\(ScreenFeed.allowed) preflight=\(CGPreflightScreenCaptureAccess()) feed.running=\(feed.running) frame=\(feed.latest != nil) lens.opacity=\(lens.opacity)"
    }

    /// The pointer style in use right now (double-click cycles it without touching the saved setting).
    var currentMode: PointerMode { mode }

    func cycleMode() {
        let list = settings.cycle.isEmpty ? PointerMode.allCases : settings.cycle
        let i = list.firstIndex(of: mode).map { ($0 + 1) % list.count } ?? 0
        let wasVisible = visible
        if wasVisible { show(false, animated: false) }
        mode = list[i]
        pinned = false
        modeBeforePin = nil
        style()
        prewarm()
        if wasVisible && pointing { show(true) }
        // Say which style is now on the button; nothing else shows until it is held.
        flashDial(mode.title, note: "hold the top button")
    }

    private var dialFlash = 0

    /// Show a word or two low on the screen for a moment.
    func flashDial(_ title: String, note: String = "") {
        showDial(title, note: note)
        let mine = dialFlash
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.dialFlash == mine else { return }
            self.showDial(nil)
        }
    }

    // MARK: window

    private func rebuild() {
        let target = Screens.audience(settings.audienceScreen)
        if let w = window, let t = target, screen == t, w.frame == t.frame { style(); return }
        window?.orderOut(nil)
        window = nil
        guard let t = target else { return }
        screen = t
        let w = NSWindow(contentRect: t.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.isReleasedWhenClosed = false
        let v = OverlayView(frame: NSRect(origin: .zero, size: t.frame.size))
        v.wantsLayer = true
        w.contentView = v
        root.frame = v.bounds
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        for l in [zoomed, dim, lens, lensRing, inkHost, trail, ring, dot, black] as [CALayer] {
            l.frame = root.bounds
            root.addSublayer(l)
        }
        // The slide-number dial, low in the middle of the screen.
        let scale = t.backingScaleFactor
        dialBox.bounds = CGRect(x: 0, y: 0, width: 300, height: 120)
        dialBox.position = CGPoint(x: root.bounds.midX, y: root.bounds.height * 0.24)
        dialBox.cornerRadius = 20
        dialBox.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        dialBox.opacity = dialShown ? 1 : 0
        for (layer, size, y) in [(dialText, CGFloat(54), CGFloat(34)), (dialNote, CGFloat(17), CGFloat(8))] {
            layer.frame = CGRect(x: 0, y: y, width: 300, height: size * 1.25)
            layer.alignmentMode = .center
            layer.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            layer.fontSize = size
            layer.foregroundColor = NSColor.white.cgColor
            layer.contentsScale = scale
            if layer.superlayer == nil { dialBox.addSublayer(layer) }
        }
        dialNote.foregroundColor = NSColor.white.withAlphaComponent(0.65).cgColor
        root.addSublayer(dialBox)
        dot.frame = .zero
        lens.frame = .zero
        v.layer?.addSublayer(root)
        window = w
        hasPosition = false
        visible = false
        pinned = false
        style()
        show(false, animated: false)
        black.opacity = blackedOut ? 1 : 0
        updatePresence()
    }

    /// Something is on screen, or may be at any moment.
    private var needed: Bool {
        live || visible || blackedOut || dialShown || stroke != nil || !(inkHost.sublayers ?? []).isEmpty
    }

    /// Keep the overlay window on screen only while it has a job. It covers the whole
    /// display, menu bar included, and a permanent window there, even a clear one that
    /// passes clicks through, gets in the way of tools that manage the menu bar.
    private func updatePresence() {
        guard let w = window else { return }
        if needed {
            if !w.isVisible { w.orderFrontRegardless() }
        } else if w.isVisible {
            // Leave time for a fade to finish.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self = self, !self.needed else { return }
                self.window?.orderOut(nil)
            }
        }
    }

    private func style() {
        let color = NSColor(hex: settings.pointerColor)
        let d = CGFloat(settings.pointerSize)
        let glass = CGFloat(settings.lensSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dim.fillRule = .evenOdd
        let shade = NSColor.black.withAlphaComponent(CGFloat(settings.dimOpacity))
        switch (mode, settings.frameCover) {
        case (.frame, .white): dim.fillColor = NSColor.white.cgColor
        case (.frame, .black): dim.fillColor = NSColor.black.cgColor
        default: dim.fillColor = shade.cgColor
        }
        dot.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        dot.cornerRadius = d / 2
        dot.backgroundColor = color.blended(withFraction: 0.35, of: .white)?.cgColor ?? color.cgColor
        dot.borderColor = color.cgColor
        dot.borderWidth = d * 0.18
        dot.shadowColor = color.cgColor
        dot.shadowOpacity = 1
        dot.shadowRadius = d * 0.9
        dot.shadowOffset = .zero
        trail.fillColor = nil
        trail.strokeColor = color.withAlphaComponent(0.4).cgColor
        trail.lineWidth = d * 0.55
        trail.lineCap = .round
        trail.lineJoin = .round
        ring.fillColor = mode == .cross ? nil : color.withAlphaComponent(0.12).cgColor
        ring.strokeColor = color.cgColor
        ring.lineWidth = mode == .cross ? 2 : max(3, d * 0.3)
        ring.shadowColor = color.cgColor
        ring.shadowOpacity = 0.8
        ring.shadowRadius = 6
        ring.shadowOffset = .zero
        lens.bounds = CGRect(x: 0, y: 0, width: glass, height: glass)
        lens.cornerRadius = glass / 2
        lens.masksToBounds = true
        lens.contentsGravity = .resize
        lens.backgroundColor = NSColor.black.cgColor
        lens.magnificationFilter = .linear
        lensRing.fillColor = nil
        // Round the lens: a white rim with a shadow. Round the frame: a hairline.
        lensRing.strokeColor = mode == .frame ? NSColor.gray.withAlphaComponent(0.5).cgColor : NSColor.white.withAlphaComponent(0.92).cgColor
        lensRing.lineWidth = mode == .frame ? 1 : 3
        lensRing.shadowColor = NSColor.black.cgColor
        lensRing.shadowOpacity = mode == .frame ? 0 : 0.6
        lensRing.shadowRadius = 14
        lensRing.shadowOffset = .zero
        zoomed.contentsGravity = .resize
        zoomed.magnificationFilter = .linear
        zoomed.backgroundColor = NSColor.black.cgColor
        black.backgroundColor = NSColor.black.cgColor
        CATransaction.commit()
        place()
    }

    // MARK: screen feed

    /// The style needs a live copy of the screen: to magnify it, or to find panels in it.
    private var wantsFeed: Bool { mode.magnifies || snapping }
    private var snapping: Bool { mode == .frame && settings.frameSnap && frameSize == nil }

    private func prewarm() {
        guard wantsFeed else {
            if !visible { feed.stop() }
            return
        }
        guard live, let s = screen, ScreenFeed.allowed else { return }
        feed.start(s)
    }

    /// Make sure the feed is running for a zoom that is about to show. False when macOS
    /// has not allowed screen capture; the caller falls back to the spotlight.
    private func needFeed() -> Bool {
        guard ScreenFeed.allowed else {
            if !askedForScreen {
                askedForScreen = true
                CGRequestScreenCaptureAccess()
            }
            ScreenFeed.recheck()
            onNeedsScreenAccess?()
            return false
        }
        if let s = screen { feed.start(s) }
        return true
    }

    // MARK: pointer

    func pointerDown() {
        guard window != nil else { return }
        linger?.cancel()
        if mode.magnifies && !needFeed() { mode = .spotlight; style() }
        if snapping, ScreenFeed.allowed, let s = screen { feed.start(s) }
        if !visible { anchor() }
        pointing = true
        velocity = .zero
        history = []
        if !visible { show(true) } else { place() }
        aim()
        trailTimer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.drawTrail() }
        RunLoop.main.add(t, forMode: .common)
        trailTimer = t
    }

    func pointerUp(sync: Bool = true) {
        guard pointing else { return }
        pointing = false
        trailTimer?.invalidate()
        trailTimer = nil
        trail.path = nil
        if sync { syncCursor() }
        aim()
        if pinned || mode.sticks { return }
        // A zoom can stay up for a moment after the button is released.
        if mode.magnifies && settings.zoomLinger > 0 {
            let work = DispatchWorkItem { [weak self] in self?.show(false) }
            linger = work
            DispatchQueue.main.asyncAfter(deadline: .now() + settings.zoomLinger, execute: work)
        } else {
            show(false)
        }
    }

    /// Switch what holding the top button shows: the zoom lens, or the usual pointer. The
    /// zoom then shows only while the button is held. A short preview confirms the switch.
    func swapZoom() {
        guard window != nil else { return }
        linger?.cancel()
        if pinned { unpin() }
        if mode.magnifies {
            if visible { show(false, animated: false) }
            mode = settings.pointerMode.magnifies ? .laser : settings.pointerMode
        } else {
            guard needFeed() else { return }
            if visible { show(false, animated: false) }
            mode = .lens
        }
        style()
        prewarm()
        if pointing {
            show(true)
            return
        }
        anchor()
        show(true)
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.pointing, !self.pinned else { return }
            self.show(false)
        }
        linger = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    /// Zoom on, hands-free, or off again. While it is on, holding the top button moves it.
    /// Turning it off goes back to whatever pointer style was in use before.
    func togglePin(_ style: PointerMode = .lens) {
        guard window != nil else { return }
        linger?.cancel()
        if pinned {
            unpin()
            return
        }
        guard needFeed() else { return }
        modeBeforePin = mode
        if mode != style {
            if visible { show(false, animated: false) }
            mode = style
            self.style()
        }
        pinned = true
        if !visible {
            if !pointing { anchor() }
            show(true)
        }
    }

    private func unpin() {
        pinned = false
        let back = modeBeforePin ?? settings.pointerMode
        modeBeforePin = nil
        if visible { show(false, animated: !pointing) }
        guard back != mode else { return }
        mode = back
        style()
        prewarm()
        if pointing { show(true) }
    }

    /// A zoom is on screen, so tilting can change its strength.
    var zoomOn: Bool { visible && mode.magnifies }

    /// Tilt from the remote while a zoom is on: up zooms in, down zooms out.
    func nudgeZoom(_ dy: Int) {
        guard zoomOn else { return }
        let z = (zoomBoost ?? settings.zoomFactor) * exp(Double(-dy) * 0.0006)
        zoomBoost = min(max(z, 1.2), 8)
        place()
    }

    /// Drop any zoom that is pinned or lingering (the slide is changing).
    func dismissZoom() {
        linger?.cancel()
        if pinned {
            unpin()
        } else if visible && !pointing && (mode.magnifies || mode.sticks) {
            show(false)
        }
    }

    /// Something is on screen right now.
    var showing: Bool { visible }
    /// Holding Next and moving changes this style: zoom strength, frame size, line height.
    var adjustable: Bool { mode.magnifies || mode == .frame || mode == .line }

    func adjust(_ dx: Int, _ dy: Int) {
        guard visible else { return }
        switch mode {
        case .lens, .zoom:
            nudgeZoom(dy)
        case .frame:
            // Right and left for width, up and down for height.
            // Resizing by hand starts from the fitted frame, where it is.
            if frameSize == nil, let fit = snapped {
                position = CGPoint(x: fit.midX, y: fit.midY)
                frameSize = fit.size
            }
            var s = frameSize ?? CGSize(width: settings.frameWidth, height: settings.frameHeight)
            s.width = min(max(s.width + CGFloat(dx) * 1.2, 80), root.bounds.width)
            s.height = min(max(s.height - CGFloat(dy) * 1.2, 60), root.bounds.height)
            frameSize = s
            place()
        case .line:
            lineBoost = min(max((lineBoost ?? CGFloat(settings.lineHeight)) - CGFloat(dy) * 0.6, 16), root.bounds.height / 2)
            place()
        default:
            break
        }
    }

    /// Close a frame that was left open. False when there was none.
    func dismissSticky() -> Bool {
        guard visible, mode.sticks else { return false }
        linger?.cancel()
        show(false)
        return true
    }

    /// Show the dot that marks the aim, for the styles that have one.
    private func aim() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.opacity = visible && (mode == .laser || mode == .cross || (mode == .frame && pointing)) ? 1 : 0
        CATransaction.commit()
    }

    private func frameRect() -> CGRect {
        if snapping, pointing, let fit = panel() { snapped = fit }
        if snapping, let fit = snapped { return fit }
        let s = frameSize ?? CGSize(width: settings.frameWidth, height: settings.frameHeight)
        return CGRect(x: position.x - s.width / 2, y: position.y - s.height / 2, width: s.width, height: s.height)
    }

    /// The figure or block of text under the pointer, in window coordinates, with a margin.
    private func panel() -> CGRect? {
        guard let surface = feed.latest, root.bounds.width > 0 else { return nil }
        if maskFrom !== surface {
            surface.lock(options: .readOnly, seed: nil)
            mask = ContentMask.from(bgra: UnsafeRawPointer(surface.baseAddress), width: surface.width, height: surface.height,
                                    bytesPerRow: surface.bytesPerRow, step: max(1, surface.width / 480))
            surface.unlock(options: .readOnly, seed: nil)
            maskFrom = surface
        }
        guard let m = mask else { return nil }
        let size = root.bounds.size
        let x = Int(position.x / size.width * CGFloat(m.width)), y = Int((1 - position.y / size.height) * CGFloat(m.height))
        let gap = max(2, Int((settings.frameSnapGap / 100 * Double(m.width)).rounded()))
        guard let box = Panels.block(in: m, x: min(max(x, 0), m.width - 1), y: min(max(y, 0), m.height - 1), gap: gap) else { return nil }
        // Too small to be a panel, or so large that it is the whole slide: not a useful fit.
        let share = Double(box.width * box.height) / Double(m.width * m.height)
        guard box.width >= 6, box.height >= 4, share < 0.8 else { return nil }
        let sx = size.width / CGFloat(m.width), sy = size.height / CGFloat(m.height)
        let fit = CGRect(x: CGFloat(box.x0) * sx, y: size.height - CGFloat(box.y1) * sy, width: CGFloat(box.width) * sx, height: CGFloat(box.height) * sy)
        return fit.insetBy(dx: -14, dy: -12).intersection(root.bounds)
    }

    // MARK: slide dial

    /// A large number low on the screen while a slide is being dialled. Nil hides it.
    func showDial(_ title: String?, note: String = "") {
        dialFlash += 1                    // a dial put up on purpose is not taken down by an old flash
        dialShown = title != nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let title = title {
            dialText.string = title
            dialNote.string = note
        }
        dialBox.opacity = dialShown ? 1 : 0
        CATransaction.commit()
        updatePresence()
    }

    /// Raw motion from the remote. Positive dy is downward, like a mouse.
    func move(_ dx: Int, _ dy: Int) {
        guard let w = window else { return }
        // Low-pass the velocity to take the tremor out of a hand held in the air, and
        // slow small movements down a little so fine pointing is easier.
        let keep = CGFloat(min(max(settings.steadiness, 0), 0.95)) * 0.85
        velocity.dx = velocity.dx * keep + CGFloat(dx) * (1 - keep)
        velocity.dy = velocity.dy * keep + CGFloat(dy) * (1 - keep)
        let speed = hypot(velocity.dx, velocity.dy)
        var gain = CGFloat(settings.pointerSpeed) * (w.frame.width / 1920) * (1.1 + min(speed, 40) / 40 * 1.3)
        // Inside a magnified view the same hand movement would cover far too much ground.
        if visible && mode.magnifies { gain /= zoomLevel.squareRoot() }
        position.x = min(max(position.x + velocity.dx * gain, 0), w.frame.width)
        position.y = min(max(position.y - velocity.dy * gain, 0), w.frame.height)
        if pointing {
            history.append((position, CACurrentMediaTime()))
            place()
        }
        if let path = strokePath, let s = stroke {
            path.addLine(to: position)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            s.path = path
            dot.position = position
            CATransaction.commit()
        }
    }

    /// Start from the system cursor when it is on the audience screen, otherwise the middle.
    private func anchor() {
        guard let w = window else { return }
        if settings.cursorFollows || !hasPosition {
            let m = NSEvent.mouseLocation
            if w.frame.contains(m) {
                position = CGPoint(x: m.x - w.frame.minX, y: m.y - w.frame.minY)
            } else if !hasPosition {
                position = CGPoint(x: w.frame.width / 2, y: w.frame.height / 2)
            }
        }
        hasPosition = true
    }

    /// Put the hidden system cursor where the pointer ended, so a click lands on what was pointed at.
    private func syncCursor() {
        guard settings.cursorFollows, let w = window, let primary = NSScreen.screens.first else { return }
        let global = CGPoint(x: w.frame.minX + position.x, y: primary.frame.height - (w.frame.minY + position.y))
        CGWarpMouseCursorPosition(global)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// The part of the screen the full-screen zoom shows, in unit coordinates.
    private func zoomRect() -> CGRect {
        let z = zoomLevel
        let size = root.bounds.size
        guard size.width > 0, size.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let w = 1 / z
        let x = min(max(position.x / size.width - w / 2, 0), 1 - w)
        let y = min(max(position.y / size.height - w / 2, 0), 1 - w)
        return CGRect(x: x, y: y, width: w, height: w)
    }

    private func hole(_ radius: CGFloat) -> CGPath {
        let p = CGMutablePath()
        p.addRect(root.bounds)
        p.addEllipse(in: CGRect(x: position.x - radius, y: position.y - radius, width: 2 * radius, height: 2 * radius))
        return p
    }

    private func place() {
        let size = root.bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = position
        switch mode {
        case .laser:
            break
        case .ring:
            let r = CGFloat(settings.spotlightRadius) * 0.4
            ring.path = CGPath(ellipseIn: CGRect(x: position.x - r, y: position.y - r, width: 2 * r, height: 2 * r), transform: nil)
        case .spotlight:
            dim.path = hole(CGFloat(settings.spotlightRadius))
        case .frame:
            let r = frameRect()
            let p = CGMutablePath()
            p.addRect(root.bounds)
            p.addRoundedRect(in: r, cornerWidth: min(10, r.width / 2), cornerHeight: min(10, r.height / 2))
            let rim = CGPath(roundedRect: r, cornerWidth: min(10, r.width / 2), cornerHeight: min(10, r.height / 2), transform: nil)
            // A fitted frame hops from panel to panel, so let it glide. One that follows
            // the hand must not lag.
            if snapping, visible, r != framed, let from = dim.presentation()?.path ?? dim.path, let rimFrom = lensRing.presentation()?.path ?? lensRing.path {
                for (layer, old, new) in [(dim, from, p as CGPath), (lensRing, rimFrom, rim)] {
                    let glide = CABasicAnimation(keyPath: "path")
                    glide.fromValue = old
                    glide.toValue = new
                    glide.duration = 0.14
                    glide.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    layer.add(glide, forKey: "path")
                }
            }
            framed = r
            dim.path = p
            lensRing.path = rim
        case .line:
            let h = lineBoost ?? CGFloat(settings.lineHeight)
            let p = CGMutablePath()
            p.addRect(root.bounds)
            p.addRect(CGRect(x: 0, y: position.y - h / 2, width: size.width, height: h))
            dim.path = p
        case .cross:
            let p = CGMutablePath()
            p.move(to: CGPoint(x: 0, y: position.y))
            p.addLine(to: CGPoint(x: size.width, y: position.y))
            p.move(to: CGPoint(x: position.x, y: 0))
            p.addLine(to: CGPoint(x: position.x, y: size.height))
            ring.path = p
        case .lens:
            let glass = CGFloat(settings.lensSize)
            let z = zoomLevel
            lens.position = position
            if size.width > 0 && size.height > 0 {
                // The layer's unit space matches the window's: origin bottom-left (checked on screen).
                let w = glass / z / size.width, h = glass / z / size.height
                lens.contentsRect = CGRect(x: position.x / size.width - w / 2, y: position.y / size.height - h / 2, width: w, height: h)
            }
            lensRing.path = CGPath(ellipseIn: CGRect(x: position.x - glass / 2, y: position.y - glass / 2, width: glass, height: glass), transform: nil)
            if settings.lensDim { dim.path = hole(glass / 2) }
        case .zoom:
            // No dot here: the view is centred on the pointer, so a dot would only ever sit in
            // the middle of the screen.
            zoomed.contentsRect = zoomRect()
        }
        CATransaction.commit()
    }

    private func drawTrail() {
        let now = CACurrentMediaTime()
        history.removeAll { now - $0.1 > 0.22 }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if mode == .laser && settings.trail && history.count > 1 {
            let p = CGMutablePath()
            p.addLines(between: history.map { $0.0 })
            trail.path = p
        } else {
            trail.path = nil
        }
        CATransaction.commit()
    }

    private func show(_ on: Bool, animated: Bool = true) {
        visible = on
        if on { place() }
        let m = mode
        if m.magnifies {
            feed.setFast(on)
            if on, let frame = feed.latest {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if m == .lens { lens.contents = frame } else { zoomed.contents = frame }
                CATransaction.commit()
            }
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? (on ? (m == .frame ? 0.2 : 0.08) : 0.25) : 0)
        trail.opacity = on && m == .laser ? 1 : 0
        ring.opacity = on && (m == .ring || m == .cross) ? 1 : 0
        lens.opacity = on && m == .lens && feed.latest != nil ? 1 : 0
        lensRing.opacity = on && (m == .lens || m == .frame) ? 1 : 0
        dim.opacity = on && (m == .spotlight || m == .frame || m == .line || (m == .lens && settings.lensDim)) ? 1 : 0
        dot.opacity = on && (m == .laser || m == .cross || (m == .frame && pointing)) ? 1 : 0
        if m != .zoom { zoomed.opacity = 0 }
        CATransaction.commit()
        if m == .zoom {
            // Glide in from the whole screen to the magnified part, and back out again.
            let full = CGRect(x: 0, y: 0, width: 1, height: 1)
            if on {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                zoomed.contentsRect = full
                zoomed.opacity = feed.latest != nil ? 1 : 0
                CATransaction.commit()
                CATransaction.flush()
            }
            CATransaction.begin()
            CATransaction.setAnimationDuration(animated ? 0.28 : 0)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
            if on {
                zoomed.contentsRect = zoomRect()
            } else {
                let layer = zoomed
                CATransaction.setCompletionBlock { [weak self] in
                    guard let self = self, !self.visible else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.opacity = 0
                    layer.contents = nil
                    CATransaction.commit()
                }
                zoomed.contentsRect = full
            }
            CATransaction.commit()
        }
        if !on {
            trail.path = nil
            snapped = nil
            // A size set by hand lasts for one frame; the next one fits itself again.
            if settings.frameSnap { frameSize = nil }
            if m != .zoom { lens.contents = nil }
            if !live { feed.stop() }
        }
        updatePresence()
    }

    // MARK: ink

    func inkDown() {
        guard window != nil else { return }
        if !visible { anchor() }
        velocity = .zero
        let color = NSColor(hex: settings.pointerColor)
        let s = CAShapeLayer()
        s.frame = root.bounds
        s.fillColor = nil
        s.strokeColor = color.cgColor
        s.lineWidth = CGFloat(settings.inkWidth)
        s.lineCap = .round
        s.lineJoin = .round
        s.shadowColor = NSColor.black.cgColor
        s.shadowOpacity = 0.35
        s.shadowRadius = 2
        s.shadowOffset = .zero
        let p = CGMutablePath()
        p.move(to: position)
        s.path = p
        inkHost.addSublayer(s)
        stroke = s
        strokePath = p
        updatePresence()
        // A small dot shows where the pen is.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = position
        dot.opacity = 1
        CATransaction.commit()
    }

    func inkUp() {
        guard let s = stroke else { return }
        stroke = nil
        strokePath = nil
        if !(visible && mode == .laser) { dot.opacity = 0 }
        syncCursor()
        let fade = settings.inkFade
        DispatchQueue.main.asyncAfter(deadline: .now() + fade) {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.6)
            CATransaction.setCompletionBlock { [weak self] in
                s.removeFromSuperlayer()
                self?.updatePresence()
            }
            s.opacity = 0
            CATransaction.commit()
        }
    }

    func clearInk() {
        inkHost.sublayers?.forEach { $0.removeFromSuperlayer() }
        updatePresence()
    }

    // MARK: blackout

    func setBlackout(_ on: Bool) {
        guard on != blackedOut else { return }
        blackedOut = on
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.35)
        black.opacity = on ? 1 : 0
        CATransaction.commit()
        updatePresence()
    }

    /// Release everything (end of a session).
    func reset() {
        linger?.cancel()
        pinned = false
        modeBeforePin = nil
        zoomBoost = nil
        frameSize = nil
        lineBoost = nil
        pointerUp()
        if visible { show(false, animated: false) }
        if stroke != nil { inkUp() }
        clearInk()
        setBlackout(false)
        mode = settings.pointerMode
        style()
        if !live { feed.stop() }
    }
}
