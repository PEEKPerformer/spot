// Reads which slide Figma is on, straight from the Figma desktop app.
//
// Figma is an Electron app, and once its web accessibility is switched on it exposes:
//   presenting   a text element "36 / 110" (current slide / deck size), in the audience
//                window and the presenter view alike, and a page URL under /deck/<key>
//   editing      a heading "Slide 36" for the selected slide, a page URL under
//                /slides/<key>, and slide-list rows such as "Slide 35, beginning of
//                section containing 7 slides" for the rows currently scrolled into view
// Spot needs the Accessibility permission to read any of it. Nothing is sent to Figma and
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
    /// The deck in front: the key from its URL, and its title.
    @Published private(set) var deckKey = ""
    @Published private(set) var deckName = ""
    /// Sections seen in the slide list so far: first slide -> number of slides. The list
    /// only reports rows that are scrolled into view, so this fills in as you scroll.
    @Published private(set) var sectionStarts: [Int: Int] = [:]

    /// Seconds between looks. Short during a session, lazy otherwise.
    var interval: TimeInterval = 2 { didSet { if interval != oldValue { schedule() } } }

    private struct Reading {
        var slide: Int?
        var total: Int?
        var presenting = false
        var key = ""
        var name = ""
        var sections: [Int: Int] = [:]
    }

    private let queue = DispatchQueue(label: "land.bfer.spot.figma", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private(set) var pid: pid_t = 0
    /// The size of the deck, as last seen in present mode. The editor does not report it.
    private(set) var knownTotal: Int?
    private var counterElement: AXUIElement?
    private var last = Reading()
    private var looks = 0
    private var misses = 0
    private static let counter = try! NSRegularExpression(pattern: #"^\s*(\d+)\s*/\s*(\d+)\s*$"#)
    private static let heading = try! NSRegularExpression(pattern: #"^Slide (\d+)$"#)
    private static let sectionRow = try! NSRegularExpression(pattern: #"^Slide (\d+), beginning of section containing (\d+) slide"#)

    func start() { schedule() }

    /// Stand-in values, for showing the interface without Figma (`spot showcase`).
    func pretend(slide: Int, total: Int, deck: String) {
        self.slide = slide
        self.total = total
        deckName = deck
        running = true
    }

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

    private func publish(_ r: Reading, running: Bool, trusted: Bool) {
        DispatchQueue.main.async {
            if self.slide != r.slide { self.slide = r.slide }
            if self.total != r.total { self.total = r.total }
            if let t = r.total { self.knownTotal = t }
            if self.presenting != r.presenting { self.presenting = r.presenting }
            if self.running != running { self.running = running }
            if self.trusted != trusted { self.trusted = trusted }
            if self.deckName != r.name { self.deckName = r.name }
            if self.deckKey != r.key {
                self.deckKey = r.key
                self.sectionStarts = r.sections
            } else if !r.sections.isEmpty {
                let merged = self.sectionStarts.merging(r.sections) { _, new in new }
                if merged != self.sectionStarts { self.sectionStarts = merged }
            }
        }
    }

    private func look() {
        guard AXIsProcessTrusted() else {
            publish(Reading(), running: false, trusted: false)
            return
        }
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.figma.Desktop" }) else {
            pid = 0
            counterElement = nil
            last = Reading()
            publish(last, running: false, trusted: true)
            return
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if app.processIdentifier != pid {
            pid = app.processIdentifier
            counterElement = nil
            AXUIElementSetMessagingTimeout(root, 0.6)
            // Chromium keeps its accessibility tree off until something asks for it.
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        // Fast path: while presenting, the counter element found last time usually still
        // holds the answer. Every tenth look walks the whole tree again anyway, to notice
        // a change of deck.
        looks += 1
        if looks % 10 != 0, let e = counterElement, let hit = parse(e), let total = hit.total {
            last.slide = hit.slide
            last.total = total
            last.presenting = true
            last.sections = [:]
            publish(last, running: true, trusted: true)
            return
        }
        counterElement = nil
        let found = scan(root)
        // Figma's tree is briefly empty while a page loads. Do not let one bad look
        // wipe out a slide number that was good a moment ago.
        if found.slide == nil && last.slide != nil && misses < 3 {
            misses += 1
            return
        }
        misses = 0
        last = found
        publish(last, running: true, trusted: true)
    }

    private func text(_ e: AXUIElement, _ name: String) -> String? {
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func strings(_ e: AXUIElement) -> [String] {
        [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { text(e, $0) }.filter { !$0.isEmpty }
    }

    private func ints(_ regex: NSRegularExpression, _ s: String) -> [Int]? {
        guard let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        let found = (1..<m.numberOfRanges).compactMap { Int((s as NSString).substring(with: m.range(at: $0))) }
        return found.count == m.numberOfRanges - 1 ? found : nil
    }

    private func parse(_ e: AXUIElement) -> (slide: Int, total: Int?)? {
        for s in strings(e) {
            if let n = ints(Self.counter, s), n[0] >= 1, n[0] <= n[1] { return (n[0], n[1]) }
            if let n = ints(Self.heading, s) { return (n[0], nil) }
        }
        return nil
    }

    /// Walk Figma's windows once and collect everything of interest.
    private func scan(_ root: AXUIElement) -> Reading {
        var out = Reading()
        var windows: AnyObject?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windows) == .success,
              var pending = windows as? [AXUIElement] else { return out }
        var visited = 0
        var editorSlide: Int?
        while !pending.isEmpty && visited < 4000 {
            let e = pending.removeFirst()
            visited += 1
            switch text(e, kAXRoleAttribute) ?? "" {
            case "AXWindow":
                if out.name.isEmpty, let t = text(e, kAXTitleAttribute), !t.isEmpty {
                    var name = t
                    if name.hasPrefix("Audience · ") { name.removeFirst("Audience · ".count) }
                    for tail in [" - Figma Slides", " – Figma Slides"] where name.hasSuffix(tail) { name.removeLast(tail.count) }
                    out.name = name
                }
            case "AXWebArea":
                var v: AnyObject?
                if AXUIElementCopyAttributeValue(e, "AXURL" as CFString, &v) == .success, let url = v as? URL,
                   url.host?.hasSuffix("figma.com") == true {
                    let parts = url.pathComponents
                    if parts.count >= 3, parts[1] == "deck" || parts[1] == "slides" {
                        out.key = parts[2]
                        if parts[1] == "deck" { out.presenting = true }
                    }
                }
            case "AXStaticText":
                if out.total == nil, let hit = parse(e), let total = hit.total {
                    out.slide = hit.slide
                    out.total = total
                    out.presenting = true
                    counterElement = e
                }
            case "AXHeading":
                if editorSlide == nil, let hit = parse(e), hit.total == nil { editorSlide = hit.slide }
            case "AXCheckBox":
                for s in strings(e) {
                    if let n = ints(Self.sectionRow, s) { out.sections[n[0]] = n[1] }
                }
            default:
                break
            }
            var kids: AnyObject?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let k = kids as? [AXUIElement] {
                pending.append(contentsOf: k)
            }
        }
        if out.slide == nil { out.slide = editorSlide }
        return out
    }
}
