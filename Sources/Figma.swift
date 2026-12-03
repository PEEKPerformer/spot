// Reads which slide Figma is on, straight from the Figma desktop app.
//
// Figma is an Electron app, and once its web accessibility is switched on it exposes:
//   presenting   a text element "36 / 110" (current slide / deck size), in the audience
//                window and the presenter view alike
//   editing      a heading "Slide 36" for the selected slide (no deck size)
// Spot needs the Accessibility permission to read either. Nothing is sent to Figma and
// nothing in the deck is touched.

import AppKit
import ApplicationServices
import Combine

final class FigmaWatcher: ObservableObject {
    @Published private(set) var slide: Int?
    @Published private(set) var total: Int?
    @Published private(set) var presenting = false
    @Published private(set) var running = false
    @Published private(set) var trusted = AXIsProcessTrusted()

    /// Seconds between looks. Short during a session, lazy otherwise.
    var interval: TimeInterval = 2 { didSet { if interval != oldValue { schedule() } } }

    private let queue = DispatchQueue(label: "land.bfer.spot.figma", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var pid: pid_t = 0
    private var cached: AXUIElement?
    private var cachedIsCounter = false
    private static let counter = try! NSRegularExpression(pattern: #"^\s*(\d+)\s*/\s*(\d+)\s*$"#)
    private static let heading = try! NSRegularExpression(pattern: #"^Slide (\d+)$"#)

    func start() { schedule() }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Look now, e.g. just after a button press, instead of waiting for the next tick.
    func poke(after delay: TimeInterval = 0.15) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.look() }
    }

    /// Ask for the permission and open the pane where it is switched on. Recent macOS
    /// titles that pane "Device Control and Data Access" rather than "Accessibility".
    func requestAccess() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func schedule() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: interval)
        t.setEventHandler { [weak self] in self?.look() }
        t.resume()
        timer = t
    }

    private func publish(_ slide: Int?, _ total: Int?, presenting: Bool, running: Bool, trusted: Bool) {
        DispatchQueue.main.async {
            if self.slide != slide { self.slide = slide }
            if self.total != total { self.total = total }
            if self.presenting != presenting { self.presenting = presenting }
            if self.running != running { self.running = running }
            if self.trusted != trusted { self.trusted = trusted }
        }
    }

    private func look() {
        guard AXIsProcessTrusted() else {
            publish(nil, nil, presenting: false, running: false, trusted: false)
            return
        }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.figma.Desktop" }) else {
            pid = 0
            cached = nil
            publish(nil, nil, presenting: false, running: false, trusted: true)
            return
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if app.processIdentifier != pid {
            pid = app.processIdentifier
            cached = nil
            AXUIElementSetMessagingTimeout(root, 0.6)
            // Chromium keeps its accessibility tree off until something asks for it.
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        // Fast path: the element found last time usually still holds the answer. A heading
        // from the editor is not trusted this way, because presenting adds a counter elsewhere.
        if cachedIsCounter, let e = cached, let hit = parse(e), hit.total != nil {
            publish(hit.slide, hit.total, presenting: true, running: true, trusted: true)
            return
        }
        cached = nil
        let found = scan(root)
        publish(found?.slide, found?.total, presenting: found?.total != nil, running: true, trusted: true)
    }

    private func text(_ e: AXUIElement, _ name: String) -> String? {
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func parse(_ e: AXUIElement) -> (slide: Int, total: Int?)? {
        for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            guard let s = text(e, name), !s.isEmpty else { continue }
            let range = NSRange(s.startIndex..., in: s)
            if let m = Self.counter.firstMatch(in: s, range: range),
               let a = Int((s as NSString).substring(with: m.range(at: 1))),
               let b = Int((s as NSString).substring(with: m.range(at: 2))), a >= 1, a <= b {
                return (a, b)
            }
            if let m = Self.heading.firstMatch(in: s, range: range), let a = Int((s as NSString).substring(with: m.range(at: 1))) {
                return (a, nil)
            }
        }
        return nil
    }

    /// Walk Figma's windows for the slide counter, or failing that the editor's heading.
    private func scan(_ root: AXUIElement) -> (slide: Int, total: Int?)? {
        var windows: AnyObject?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windows) == .success,
              var pending = windows as? [AXUIElement] else { return nil }
        var visited = 0
        var editor: (Int, AXUIElement)?
        while !pending.isEmpty && visited < 4000 {
            let e = pending.removeFirst()
            visited += 1
            let role = text(e, kAXRoleAttribute) ?? ""
            if role == "AXStaticText", let hit = parse(e), hit.total != nil {
                cached = e
                cachedIsCounter = true
                return hit
            }
            if role == "AXHeading", editor == nil, let hit = parse(e), hit.total == nil {
                editor = (hit.slide, e)
            }
            var kids: AnyObject?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let k = kids as? [AXUIElement] {
                pending.append(contentsOf: k)
            }
        }
        cachedIsCounter = false
        return editor.map { ($0.0, nil) }
    }
}
