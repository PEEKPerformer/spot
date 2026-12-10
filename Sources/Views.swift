// The presenter's private head-up display and the settings window.

import AppKit
import AVFoundation
import IOKit.hid
import SwiftUI

// MARK: - Head-up display

struct HUDView: View {
    @ObservedObject var session: Session
    @ObservedObject var remote: Remote

    private var paceColor: Color {
        guard let p = session.pace else { return .secondary }
        if p > 30 { return .red }
        if p > 3 { return .orange }
        return .green
    }

    private var timeColor: Color {
        guard let left = session.remaining else { return .white }
        if left <= 0 { return .red }
        if left <= 60 { return .orange }
        return .white
    }

    private var showWarnings: Bool { !session.warnings.isEmpty && (session.armed || session.elapsed < 12) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            clockRow
            if let talk = session.talk, talk.target > 0 { progressBar(talk) }
            paceRow
            if !session.notice.isEmpty {
                Text(session.notice).font(.system(size: 12)).foregroundColor(.yellow)
            }
            if showWarnings {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(session.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle.fill")
                    }
                }
                .font(.system(size: 11)).foregroundColor(.orange)
            }
            footer
        }
        .padding(14)
        .frame(width: 320)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.86)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
    }

    private var clockRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(mmss(session.elapsed))
                .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundColor(timeColor)
            Spacer()
            if let left = session.remaining {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(left >= 0 ? mmss(left) : "+" + mmss(left))
                        .font(.system(size: 20, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundColor(timeColor)
                    Text(session.feedback ? (left >= 0 ? "unused" : "over") : (left >= 0 ? "left" : "over")).font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }

    private func progressBar(_ talk: Talk) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.15))
                Capsule().fill(timeColor.opacity(0.9))
                    .frame(width: geo.size.width * CGFloat(min(session.elapsed / talk.target, 1)))
                if let plan = session.plan, !session.pastEnd {
                    // Where the plan says the current slide should end.
                    Rectangle().fill(Color.white)
                        .frame(width: 2, height: 10)
                        .offset(x: geo.size.width * CGFloat(min(plan.leave(session.position) / talk.target, 1)) - 1)
                }
            }
        }
        .frame(height: 6)
    }

    private var paceRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                if session.pace != nil {
                    Label(session.paceText, systemImage: "metronome.fill").foregroundColor(paceColor)
                }
                if !session.positionText.isEmpty {
                    Text(session.positionText).foregroundColor(.secondary)
                }
                Spacer()
                if session.feedback {
                    Label("Feedback \(mmss(session.feedbackElapsed))", systemImage: "bubble.left.and.bubble.right.fill").foregroundColor(.cyan)
                } else if session.mode == .rehearsing {
                    Label("Rehearsing", systemImage: "record.circle").foregroundColor(.red)
                }
            }
            HStack(spacing: 10) {
                if let slack = session.slack {
                    // How long this slide can still take before the talk is behind.
                    Text(slack > 0 ? "Next slide in \(mmss(slack))" : "Move on: plan is on slide \(session.expected ?? 0)")
                        .foregroundColor(slack > 10 ? .secondary : paceColor)
                }
                Spacer()
                if !session.sectionText.isEmpty {
                    Text(session.sectionText).foregroundColor(.secondary).lineLimit(1)
                }
            }
        }
        .font(.system(size: 13, weight: .medium))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if remote.connected {
                Label(remote.battery.map { "\($0)%" } ?? "Remote", systemImage: "battery.75")
                    .foregroundColor((remote.battery ?? 100) <= 20 ? .red : .secondary)
            } else {
                Label("Remote asleep or not connected", systemImage: "exclamationmark.triangle.fill").foregroundColor(.red)
            }
            if session.recording {
                Label("Recording", systemImage: "mic.fill").foregroundColor(.red)
            }
            Spacer()
            Text(Date(), style: .time).foregroundColor(.secondary)
        }
        .font(.system(size: 11))
    }
}

final class HUD {
    private var panel: NSPanel?
    private var host: NSHostingController<HUDView>?
    private var home: NSScreen?
    /// The panel's top-left corner, where it was last put (by Spot or by a drag).
    private var corner: NSPoint?

    func show(on screen: NSScreen, session: Session, remote: Remote) {
        panel?.orderOut(nil)
        let host = NSHostingController(rootView: HUDView(session: session, remote: remote))
        // Spot sizes the window itself (see `fit`). Left to SwiftUI, the window keeps its
        // bottom edge and grows upwards, off the top of the screen.
        host.sizingOptions = []
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: Self.measure(host)),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        // Keep the clock out of screen sharing and recordings.
        if ProcessInfo.processInfo.environment["SPOT_HUD_CAPTURABLE"] == nil { p.sharingType = .none }
        host.view.autoresizingMask = [.width, .height]
        p.contentView = host.view
        // A corner remembered from another screen does not apply to this one.
        if let c = corner, !screen.frame.insetBy(dx: -1, dy: -1).contains(NSPoint(x: c.x + 10, y: c.y - 10)) { corner = nil }
        self.host = host
        home = screen
        panel = p
        lastSet = nil
        fit()
        p.orderFrontRegardless()
    }

    private var lastSet: NSRect?

    /// The size the panel's content wants. Never nothing: a panel of no size cannot be seen
    /// or dragged.
    private static func measure(_ host: NSHostingController<HUDView>) -> NSSize {
        let s = host.sizeThatFits(in: NSSize(width: 600, height: 2000))
        return NSSize(width: max(ceil(s.width), 200), height: max(ceil(s.height), 80))
    }

    /// Size the panel to its content, holding its top-left corner where it is, and keep
    /// all of it on the screen. The content changes height as lines come and go, so this
    /// is called regularly while the panel is up.
    func fit() {
        guard let p = panel, let host = host else { return }
        // If the frame is not what was last set, the panel has been dragged: follow it.
        if let last = lastSet, p.frame != last { corner = NSPoint(x: p.frame.minX, y: p.frame.maxY) }
        let size = Self.measure(host)
        let middle = NSPoint(x: p.frame.midX, y: p.frame.midY)
        let screen = (lastSet == nil ? nil : NSScreen.screens.first { $0.frame.contains(middle) }) ?? home ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let want = corner ?? NSPoint(x: area.maxX - size.width - 24, y: area.maxY - 24)
        let x = min(max(want.x, area.minX + 6), max(area.minX + 6, area.maxX - size.width - 6))
        let top = max(min(want.y, area.maxY - 6), min(area.maxY - 6, area.minY + size.height + 6))
        let frame = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        corner = NSPoint(x: x, y: top)
        if p.frame != frame { p.setFrame(frame, display: true) }
        lastSet = frame
    }

    var windowNumber: Int? { panel?.windowNumber }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        host = nil
    }
}

// MARK: - Settings

/// The pieces of the app the settings window can drive.
protocol AppActions: AnyObject {
    func startSession(_ mode: Session.Mode)
    func stopSession()
    func testBuzz()
    func testTaps()
    func testNudge()
    func demoPointer()
}

enum SettingsTab: Int { case talks, pointer, buttons, presenting, setup, review, trends }

struct SettingsView: View {
    @ObservedObject var store: Store
    @ObservedObject var session: Session
    @ObservedObject var remote: Remote
    @ObservedObject var figma: FigmaWatcher
    @ObservedObject var focus: FocusControl
    @ObservedObject var transcriber: Transcriber
    weak var actions: AppActions?
    @State var tab = 0
    /// Open the Review tab on its across-runs view.
    var opensOnTrends = false

    var body: some View {
        TabView(selection: $tab) {
            TalksTab(store: store, session: session, figma: figma, actions: actions)
                .tabItem { Text("Talks") }.tag(SettingsTab.talks.rawValue)
            ReviewTab(store: store, transcriber: transcriber, across: opensOnTrends)
                .tabItem { Text("Review") }.tag(SettingsTab.review.rawValue)
            PointerTab(store: store, actions: actions)
                .tabItem { Text("Pointer") }.tag(SettingsTab.pointer.rawValue)
            ButtonsTab(store: store)
                .tabItem { Text("Buttons") }.tag(SettingsTab.buttons.rawValue)
            SessionTab(store: store)
                .tabItem { Text("Presenting") }.tag(SettingsTab.presenting.rawValue)
            SetupTab(store: store, remote: remote, figma: figma, focus: focus, actions: actions)
                .tabItem { Text("Setup") }.tag(SettingsTab.setup.rawValue)
        }
        .padding(16)
        .frame(width: 720, height: 820)
    }
}

/// A caption under a control.
struct Note: View {
    let text: String
    var color: Color = .secondary
    init(_ text: String, color: Color = .secondary) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.caption).foregroundColor(color).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 470, alignment: .leading)
    }
}

/// One labelled line in a hand-laid form.
struct Row<Content: View>: View {
    let label: String
    let content: Content
    init(_ label: String, @ViewBuilder content: () -> Content) { self.label = label; self.content = content() }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).frame(width: 120, alignment: .trailing)
            content
            Spacer(minLength: 0)
        }
    }
}

// MARK: Talks

struct TalksTab: View {
    @ObservedObject var store: Store
    @ObservedObject var session: Session
    @ObservedObject var figma: FigmaWatcher
    weak var actions: AppActions?

    private var index: Int? { store.talks.firstIndex { $0.id == store.settings.selectedTalk } }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 6) {
                List(selection: Binding(get: { store.settings.selectedTalk }, set: { store.settings.selectedTalk = $0 })) {
                    ForEach(store.talks) { t in
                        VStack(alignment: .leading) {
                            Text(t.name)
                            Text(mmss(t.target) + (t.hasRehearsal ? ", rehearsed" : t.sections.isEmpty ? "" : ", \(t.sections.count) sections"))
                                .font(.caption).foregroundColor(.secondary)
                        }.tag(Optional(t.id))
                    }
                }
                .frame(width: 170)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35)))
                HStack {
                    Button(action: add) { Image(systemName: "plus") }
                    Button(action: remove) { Image(systemName: "minus") }.disabled(index == nil)
                    Spacer()
                }
            }
            if let i = index {
                ScrollView {
                    TalkEditor(talk: $store.talks[i], store: store, session: session, figma: figma, actions: actions)
                        .padding(.trailing, 8)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("No talk selected").font(.headline)
                    Text("Without a talk, presenting just runs a clock. Add a talk to set a length and a last slide, and the remote will tell you when you fall behind.")
                        .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Start Presenting") { actions?.startSession(.presenting) }.disabled(session.active)
                    Spacer()
                }
            }
        }
    }

    private func add() {
        var t = Talk()
        // A new talk made while a deck is open belongs to that deck.
        if !figma.deckKey.isEmpty {
            t.figmaKey = figma.deckKey
            t.figmaName = figma.deckName
            if !figma.deckName.isEmpty { t.name = figma.deckName }
        }
        store.talks.append(t)
        store.settings.selectedTalk = t.id
    }

    private func remove() {
        guard let i = index else { return }
        store.talks.remove(at: i)
        store.settings.selectedTalk = store.talks.first?.id
    }
}

struct TalkEditor: View {
    @Binding var talk: Talk
    @ObservedObject var store: Store
    @ObservedObject var session: Session
    @ObservedObject var figma: FigmaWatcher
    weak var actions: AppActions?

    private var cues: Binding<String> {
        Binding(get: { talk.cueMinutes.map { $0 == $0.rounded() ? String(Int($0)) : String($0) }.joined(separator: ", ") },
                set: { talk.cueMinutes = $0.split(whereSeparator: { ", ".contains($0) }).compactMap { Double($0) }.sorted(by: >) })
    }

    private var figmaLine: String {
        if !figma.trusted { return "Spot cannot read Figma yet: see the Setup tab." }
        if !figma.running { return "Figma is not open. Pace needs the Figma desktop app, or a rehearsal." }
        guard let s = figma.slide else { return "Figma is open, but no deck is in front." }
        return figma.total.map { "Figma is presenting slide \(s) of \($0)." } ?? "Figma is on slide \(s) (not presenting yet)."
    }

    private var slideLine: String {
        let n = talk.mainSlides > 0 ? talk.mainSlides : (figma.total ?? 0)
        guard n > 0 else { return "0 means the whole deck. Slides after this one (backup, questions) are not paced." }
        return "\(mmss(talk.target / Double(n))) per slide over \(n) slides." + (talk.mainSlides > 0 ? " Slides after \(n) are not paced." : "")
    }

    private var linkLine: String {
        if talk.figmaKey.isEmpty {
            return "Not linked, so it is used for whichever deck you present while it is selected."
                + (figma.deckName.isEmpty ? "" : " Open in Figma: \"\(figma.deckName)\".")
        }
        return "Belongs to \"\(talk.figmaName.isEmpty ? talk.figmaKey : talk.figmaName)\". Presenting that deck picks this talk."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Row("Name") { TextField("", text: $talk.name).frame(width: 280) }
            Row("Figma deck") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if !figma.deckKey.isEmpty && figma.deckKey != talk.figmaKey {
                            Button("Link to the Open Deck") {
                                talk.figmaKey = figma.deckKey
                                talk.figmaName = figma.deckName
                            }
                            .help(figma.deckName)
                        }
                        if !talk.figmaKey.isEmpty { Button("Unlink") { talk.figmaKey = ""; talk.figmaName = "" } }
                    }
                    Note(linkLine)
                    Note(figmaLine, color: figma.trusted ? .secondary : .red)
                }
            }
            if talk.sections.isEmpty {
                Row("Length (minutes)") {
                    TextField("", value: $talk.targetMinutes, format: .number).frame(width: 70)
                    Stepper("", value: $talk.targetMinutes, in: 1...240).labelsHidden()
                }
                Row("Ends on slide") {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            TextField("", value: $talk.mainSlides, format: .number).frame(width: 70)
                            if let s = figma.slide { Button("Use \(s)") { talk.mainSlides = s }.help("Set to the slide Figma is on now") }
                        }
                        Note(slideLine)
                    }
                }
            }
            Row("Sections") { SectionsEditor(talk: $talk, figma: figma) }
            Row("Buzz, minutes left") {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("", text: cues).frame(width: 140)
                    Note("Soft taps that give the minutes left: a long one for each 10, a medium one for 5, a short one for each minute. One drawn-out tap when time is up.")
                }
            }
            Row("Nudge") {
                VStack(alignment: .leading, spacing: 4) {
                    Stepper(talk.nudgeSeconds > 0 ? "when \(Int(talk.nudgeSeconds)) s behind" : "off", value: $talk.nudgeSeconds, in: 0...120, step: 5)
                    Note(talk.nudgeSeconds > 0 ? "Two soft taps as you press Next, if you reach the new slide that late. Never in the middle of a slide, and at most once every two minutes." : "Pace nudges are off.")
                }
            }
            Divider()
            Row("Rehearsal") { rehearsal }
            Row("") {
                Button(session.mode == .presenting ? "Stop Presenting" : "Start Presenting") {
                    session.mode == .presenting ? actions?.stopSession() : actions?.startSession(.presenting)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(session.mode == .rehearsing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rehearsal: some View {
        VStack(alignment: .leading, spacing: 4) {
            if talk.hasRehearsal {
                Text(talk.rehearsedBySlide ? "Reached slide \(talk.steps.count + 1) in \(mmss(talk.rehearsedDuration))"
                                           : "\(talk.steps.count) presses of Next in \(mmss(talk.rehearsedDuration))")
                Toggle("Scale it to the talk length", isOn: $talk.scaleToTarget)
                Note("While a rehearsal is saved, pace follows your own timing instead of the slide budget.")
            } else {
                Note("Optional. Rehearse once to pace against your own timing instead of the slide budget.")
            }
            HStack {
                Button(session.mode == .rehearsing ? "Finish Rehearsal" : "Rehearse") {
                    session.mode == .rehearsing ? actions?.stopSession() : actions?.startSession(.rehearsing)
                }.disabled(session.mode == .presenting)
                if talk.hasRehearsal {
                    Button("Clear") { talk.steps = []; talk.rehearsedDuration = 0 }
                }
                if let run = store.lastRun, run.talk == talk.id, !run.steps.isEmpty, run.steps != talk.steps {
                    Button("Use Last Run (\(mmss(run.duration)))") {
                        talk.steps = run.steps
                        talk.rehearsedDuration = run.duration
                        talk.rehearsedBySlide = run.bySlide
                    }
                }
            }
        }
    }
}

struct SectionsEditor: View {
    @Binding var talk: Talk
    @ObservedObject var figma: FigmaWatcher

    /// Figma's own sections, as far as the slide list has shown them: an unbroken run
    /// from the earliest one seen.
    private var detected: [(last: Int, count: Int)] {
        let starts = figma.sectionStarts.keys.sorted()
        guard var at = starts.first else { return [] }
        var out: [(Int, Int)] = at > 1 ? [(at - 1, at - 1)] : []
        while let n = figma.sectionStarts[at] {
            out.append((at + n - 1, n))
            at += n
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach($talk.sections) { $s in
                HStack(spacing: 6) {
                    TextField("Name", text: $s.name).labelsHidden().frame(width: 140)
                    Text("to slide").fixedSize()
                    TextField("", value: $s.lastSlide, format: .number).labelsHidden().frame(width: 44)
                    Text("in").fixedSize()
                    TextField("", value: $s.minutes, format: .number).labelsHidden().frame(width: 44)
                    Text("min").fixedSize()
                    Button { talk.sections.removeAll { $0.id == s.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
                .fixedSize()
            }
            HStack {
                Button("Add Section") { add() }
                if !detected.isEmpty {
                    Button("Use Figma's \(detected.count) Sections") { adopt() }
                        .help("Sections Figma has shown in its slide list so far, up to slide \(detected.last?.last ?? 0)")
                }
            }
            if talk.sections.isEmpty {
                Note("Optional. Give each part of the talk its own minutes, shared by its slides. Sections then set the length and the last slide."
                     + (figma.running && figma.total == nil ? " Scroll Figma's slide list top to bottom and its sections appear here." : ""))
            } else {
                Note("\(mmss(talk.target)) in all, ending on slide \(talk.lastSlide)."
                     + (detected.isEmpty ? "" : " Figma has shown sections up to slide \(detected.last?.last ?? 0); scroll its slide list to see more."))
            }
        }
    }

    private func add() {
        let done = talk.lastSlide
        var s = TalkSection()
        s.name = "Section \(talk.sections.count + 1)"
        s.lastSlide = max(done + 1, figma.slide ?? (done + 5))
        // Carry the current pace over when turning a flat talk into sections.
        if talk.sections.isEmpty && talk.mainSlides > 0 {
            s.lastSlide = figma.slide.map { min($0, talk.mainSlides) } ?? talk.mainSlides
            s.minutes = (talk.targetMinutes * Double(s.lastSlide) / Double(talk.mainSlides) * 2).rounded() / 2
        }
        talk.sections.append(s)
    }

    private func adopt() {
        // Keep the pace the talk already had, one minute a slide if it had none.
        let per = talk.lastSlide > 0 ? talk.target / 60 / Double(talk.lastSlide) : 1
        talk.sections = detected.enumerated().map { i, d in
            TalkSection(name: "Section \(i + 1)", lastSlide: d.last, minutes: max(0.5, (Double(d.count) * per * 2).rounded() / 2))
        }
    }
}

// MARK: Review

struct ReviewTab: View {
    @ObservedObject var store: Store
    @ObservedObject var transcriber: Transcriber
    @State private var selected: UUID?
    @State var across = false

    private var run: RunRecord? { store.runs.first { $0.id == selected } ?? store.runs.last }
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return f
    }()

    private func kind(_ r: RunRecord) -> String {
        r.mode == "rehearsing" ? ", rehearsal" : r.practice ? ", practice" : ""
    }

    var body: some View {
        if store.runs.isEmpty {
            VStack(spacing: 8) {
                Text("No runs yet").font(.headline)
                Text("After you present or rehearse, this shows how long each slide took against its budget.")
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(alignment: .top, spacing: 14) {
                List(selection: Binding(get: { run?.id }, set: { selected = $0 })) {
                    ForEach(store.runs.reversed()) { r in
                        VStack(alignment: .leading) {
                            HStack(spacing: 4) {
                                Text(Self.stamp.string(from: r.date))
                                if RunFolder.hasAudio(r) { Image(systemName: RunFolder.transcribed(r) ? "text.bubble" : "mic").font(.caption) }
                            }
                            Text("\(r.talkName.isEmpty ? "No talk" : r.talkName), \(mmss(r.duration))" + kind(r))
                                .font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }.tag(Optional(r.id))
                    }
                }
                .frame(width: 190)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35)))
                if let r = run {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("", selection: $across) {
                            Text("This run").tag(false)
                            Text("Across runs").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 220)
                        if across {
                            TrendsView(runs: Trends.comparable(to: r, in: store.runs), name: r.talkName)
                        } else {
                            RunDetail(run: r, store: store, transcriber: transcriber)
                        }
                    }
                }
            }
        }
    }
}

struct RunDetail: View {
    let run: RunRecord
    @ObservedObject var store: Store
    @ObservedObject var transcriber: Transcriber

    private var unit: String { run.positionsAreSlides ? "Slide" : "Step" }
    private func plan(_ i: Int) -> Double? { i < run.planSeconds.count ? run.planSeconds[i] : nil }
    private func over(_ i: Int) -> Double { plan(i).map { run.slideSeconds[i] - $0 } ?? 0 }
    private var scale: Double { max(run.slideSeconds.max() ?? 1, run.planSeconds.max() ?? 1, 1) }

    private var summary: String {
        guard run.target > 0 else { return "\(mmss(run.duration)) on the clock." }
        let d = run.duration - run.target
        return "\(mmss(run.duration)) used of \(mmss(run.target)): " + (abs(d) < 5 ? "on time." : d > 0 ? "\(mmss(d)) over." : "\(mmss(d)) to spare.")
    }

    private var worst: String {
        let ranked = run.slideSeconds.indices.filter { over($0) > 5 }.sorted { over($0) > over($1) }.prefix(3)
        guard !ranked.isEmpty else { return run.planSeconds.isEmpty ? "No plan was in force, so there is nothing to compare against." : "No slide ran more than 5 s over its budget." }
        return "Ran longest over budget: " + ranked.map { "\(unit.lowercased()) \($0 + 1) (+\(mmss(over($0))))" }.joined(separator: ", ") + "."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(run.talkName.isEmpty ? "No talk" : run.talkName).font(.headline)
            Text(summary)
            Note(worst)
            if let folder = RunFolder.url(run) { recording(folder) }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    // Slides that were skipped or never reached are left out.
                    ForEach(run.slideSeconds.indices.filter { run.slideSeconds[$0] >= 0.5 }, id: \.self) { i in row(i) }
                }
                .padding(.trailing, 8)
            }
            HStack {
                Note("Bar: time on the slide. Line: its budget.")
                Spacer()
                Button("Delete Run") {
                    if let folder = RunFolder.url(run) { NSWorkspace.shared.recycle([folder]) }
                    store.runs.removeAll { $0.id == run.id }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The recording of a practice run: transcribe it, or open what was made from it.
    private func recording(_ folder: URL) -> some View {
        let done = RunFolder.transcribed(run)
        let audio = RunFolder.hasAudio(run)
        let working = transcriber.busy == folder.path
        let missing = Transcriber.ready(store.settings.whisperModel, engine: store.settings.engine)
        let voiced = done && RunFolder.voiced(folder)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                if working {
                    ProgressView().controlSize(.small)
                    Text(transcriber.labelling ? "Telling the voices apart…" : "Transcribing…")
                } else if audio {
                    Button(done ? "Transcribe Again" : "Transcribe") { transcriber.start(folder, settings: store.settings) }
                        .disabled(transcriber.busy != nil || missing != nil)
                    if done && !voiced && Diarizer.tool != nil {
                        Button("Label Voices") { transcriber.start(folder, settings: store.settings, voicesOnly: true) }
                            .disabled(transcriber.busy != nil)
                    }
                }
                Button("Open Notes") { NSWorkspace.shared.open(RunFolder.notes(folder)) }
                Button("Show Folder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
            if !transcriber.problem.isEmpty && !working {
                Note(transcriber.problem, color: .red)
            } else if let missing = missing, audio, !done {
                Note(missing, color: .orange)
            } else {
                Note(!audio ? "Timings saved; no audio was recorded."
                     : voiced ? "Transcribed, with the voices told apart. The notes give what was said on each slide, and by whom."
                     : done ? "Transcribed. The notes give what was said on each slide."
                     : "Audio recorded. Transcribing is done on this Mac and can take a minute or two.")
            }
        }
        // Look at the files again when a transcription lands.
        .id(transcriber.finished)
    }

    private func row(_ i: Int) -> some View {
        let actual = run.slideSeconds[i]
        let budget = plan(i)
        let late = over(i) > max(5, (budget ?? 0) * 0.1)
        let width = 250.0
        return HStack(spacing: 8) {
            Text("\(unit) \(i + 1)").frame(width: 62, alignment: .trailing).foregroundColor(.secondary)
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.secondary.opacity(0.12)).frame(width: width, height: 12)
                Rectangle().fill(budget == nil ? Color.accentColor : late ? Color.orange : Color.green)
                    .frame(width: max(1, width * actual / scale), height: 12)
                if let b = budget {
                    Rectangle().fill(Color.primary).frame(width: 2, height: 16).offset(x: width * b / scale - 1)
                }
            }
            Text(mmss(actual)).monospacedDigit().frame(width: 44, alignment: .trailing)
            if budget != nil {
                Text(abs(over(i)) < 1 ? "" : (over(i) > 0 ? "+" : "-") + mmss(over(i)))
                    .monospacedDigit().foregroundColor(late ? .orange : .secondary).frame(width: 52, alignment: .leading)
            }
        }
        .font(.system(size: 12))
    }
}

/// How the same talk went over several runs: is it settling on its length, and which
/// slides are long every time rather than once.
struct TrendsView: View {
    let runs: [RunRecord]
    let name: String

    private var rows: [SlideTrend] { Trends.rows(runs) }
    private var unit: String { runs.last?.positionsAreSlides == true ? "slide" : "step" }
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return f
    }()

    private var findings: [String] {
        let repeat2 = rows.filter { $0.runs >= 2 }
        var out: [String] = []
        let over = repeat2.filter { $0.over > 5 }.sorted { $0.over > $1.over }.prefix(3)
        if !over.isEmpty {
            out.append("Long every time: " + over.map { "\(unit) \($0.position + 1) (median +\(mmss($0.over)))" }.joined(separator: ", ") + ".")
        }
        let loose = repeat2.filter { $0.spread > 10 }.sorted { $0.spread > $1.spread }.prefix(3)
        if !loose.isEmpty {
            out.append("Least settled: " + loose.map { "\(unit) \($0.position + 1) (\(mmss($0.low)) to \(mmss($0.high)))" }.joined(separator: ", ") + ".")
        }
        if out.isEmpty && !repeat2.isEmpty { out.append("No \(unit) is over budget on the median, and none varies by more than 10 s.") }
        return out
    }

    var body: some View {
        if runs.count < 2 {
            VStack(alignment: .leading, spacing: 6) {
                Text(name.isEmpty ? "No talk" : name).font(.headline)
                Text("One run of this talk so far. Trends appear from the second run.").foregroundColor(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(name.isEmpty ? "No talk" : name): \(runs.count) runs").font(.headline)
                totals
                ForEach(findings, id: \.self) { Note($0) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(rows) { row($0) }
                    }
                    .padding(.trailing, 8)
                }
                Note("Bar: median time. Thin line: shortest to longest. Tick: budget.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var totals: some View {
        let recent = Array(runs.suffix(6))
        let top = max(recent.map { max($0.duration, $0.target) }.max() ?? 1, 1)
        let width = 250.0
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(recent) { r in
                HStack(spacing: 8) {
                    Text(Self.day.string(from: r.date)).frame(width: 110, alignment: .trailing).foregroundColor(.secondary)
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.secondary.opacity(0.12)).frame(width: width, height: 10)
                        Rectangle().fill(r.target > 0 && r.duration > r.target + 5 ? Color.orange : Color.accentColor)
                            .frame(width: max(1, width * r.duration / top), height: 10)
                        if r.target > 0 { Rectangle().fill(Color.primary).frame(width: 2, height: 14).offset(x: width * r.target / top - 1) }
                    }
                    Text(mmss(r.duration)).monospacedDigit()
                }
                .font(.system(size: 12))
            }
        }
    }

    private func row(_ t: SlideTrend) -> some View {
        let scale = max(rows.map { max($0.high, $0.budget ?? 0) }.max() ?? 1, 1)
        let width = 250.0
        let late = t.runs >= 2 && t.over > max(5, (t.budget ?? 0) * 0.1)
        return HStack(spacing: 8) {
            Text("\(unit.capitalized) \(t.position + 1)").frame(width: 62, alignment: .trailing).foregroundColor(.secondary)
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.secondary.opacity(0.12)).frame(width: width, height: 12)
                Rectangle().fill(t.budget == nil ? Color.accentColor : late ? Color.orange : Color.green)
                    .frame(width: max(1, width * t.median / scale), height: 12)
                Rectangle().fill(Color.primary.opacity(0.75))
                    .frame(width: max(1, width * (t.high - t.low) / scale), height: 2).offset(x: width * t.low / scale)
                if let b = t.budget {
                    Rectangle().fill(Color.primary).frame(width: 2, height: 16).offset(x: width * b / scale - 1)
                }
            }
            Text(mmss(t.median)).monospacedDigit().frame(width: 40, alignment: .trailing)
            Text(t.runs > 1 ? "\(mmss(t.low)) to \(mmss(t.high))" : "1 run").monospacedDigit().foregroundColor(.secondary)
        }
        .font(.system(size: 12))
    }
}

// MARK: Pointer

struct PointerTab: View {
    @ObservedObject var store: Store
    weak var actions: AppActions?

    private var color: Binding<Color> {
        Binding(get: { Color(NSColor(hex: store.settings.pointerColor)) },
                set: { store.settings.pointerColor = NSColor($0).hex })
    }

    var body: some View {
        Form {
            Picker("Style", selection: $store.settings.pointerMode) {
                ForEach(PointerMode.allCases) { Text($0.title).tag($0) }
            }.frame(maxWidth: 300)
            ForEach([Array(PointerMode.allCases.prefix(4)), Array(PointerMode.allCases.dropFirst(4))], id: \.self) { row in
                HStack(spacing: 12) {
                    ForEach(row) { m in
                        Toggle(m.title, isOn: Binding(
                            get: { store.settings.cycle.contains(m) },
                            set: { on in
                                var c = store.settings.cycle.filter { $0 != m }
                                if on { c.append(m) }
                                store.settings.cycle = PointerMode.allCases.filter { c.contains($0) }
                            }))
                    }
                }
            }
            if store.settings.doubleClick == .cyclePointer || store.settings.holdNext == .cyclePointer || store.settings.holdBack == .cyclePointer {
                Note("Ticked styles are the ones \"Switch pointer style\" steps through. The name of each shows on screen for a moment as you switch.")
            } else {
                HStack {
                    Note("These ticks do nothing yet: no button is set to \"Switch pointer style\". Double-click currently does \"\(store.settings.doubleClick.title)\".", color: .orange)
                    Button("Use Double-Click") { store.settings.doubleClick = .cyclePointer }
                }
            }
            ColorPicker("Colour", selection: color, supportsOpacity: false)
            Slider(value: $store.settings.pointerSize, in: 8...40) { Text("Dot size") }
            Slider(value: $store.settings.spotlightRadius, in: 60...400) { Text("Spotlight size") }
            Slider(value: $store.settings.dimOpacity, in: 0.2...0.9) { Text("Dimming") }
            Toggle("Laser leaves a short trail", isOn: $store.settings.trail)
            Divider().padding(.vertical, 4)
            Slider(value: $store.settings.zoomFactor, in: 1.5...6) { Text(String(format: "Zoom %.1fx", store.settings.zoomFactor)) }
            Slider(value: $store.settings.lensSize, in: 160...700) { Text("Lens size") }
            Slider(value: $store.settings.zoomLinger, in: 0...10) {
                Text(store.settings.zoomLinger < 0.25 ? "Zoom ends on release" : String(format: "Zoom stays %.1f s", store.settings.zoomLinger))
            }
            Toggle("Darken everything outside the lens", isOn: $store.settings.lensDim)
            Note("Zoom shows live video of the screen. While the zoom is the top button's style, hold Next and tilt up or down to zoom in or out.")
            Divider().padding(.vertical, 4)
            HStack {
                Picker("Frame covers the rest in", selection: $store.settings.frameCover) {
                    ForEach(FrameCover.allCases) { Text($0.title).tag($0) }
                }.frame(maxWidth: 300)
            }
            Toggle("Frame fits the figure or text block under the pointer", isOn: $store.settings.frameSnap)
            Slider(value: $store.settings.frameSnapGap, in: 0.4...4) { Text("Fit detail") }
                .disabled(!store.settings.frameSnap)
            Note("Fit detail is the narrowest gap that counts as separating two panels. Lower picks out smaller pieces.")
            Slider(value: $store.settings.frameWidth, in: 120...1600) { Text("Frame width") }
            Slider(value: $store.settings.frameHeight, in: 80...1000) { Text("Frame height") }
            Note("Experimental. Frame opens a box on part of the slide and covers the rest, to walk through a busy slide piece by piece. It stays open when you let go; hold the top button to move it, hold Next and move the remote to resize it, double-click or change slide to close it. Line leaves one band clear and Crosshair draws two lines through the pointer; both show only while held.")
            Divider().padding(.vertical, 4)
            Slider(value: $store.settings.pointerSpeed, in: 0.3...3) { Text("Speed") }
            Slider(value: $store.settings.steadiness, in: 0...0.95) { Text("Steadiness") }
            Note("Steadiness filters out hand tremor. Higher is smoother but lags a little.")
            Toggle("Move the hidden cursor to where I pointed, so a click lands there", isOn: $store.settings.cursorFollows)
            Picker("Audience display", selection: $store.settings.audienceScreen) {
                Text("Automatic (external display if there is one)").tag("auto")
                ForEach(NSScreen.screens.map { $0.localizedName }, id: \.self) { Text($0).tag($0) }
            }
            Button("Show Me (3 seconds)") { actions?.demoPointer() }
        }
    }
}

// MARK: Buttons

struct ButtonsTab: View {
    @ObservedObject var store: Store

    var body: some View {
        Form {
            Picker("Next and Back type", selection: $store.settings.navKeys) {
                ForEach(NavKeys.allCases) { Text($0.title).tag($0) }
            }
            if store.settings.navKeys != .native {
                Note(AXIsProcessTrusted()
                     ? "Spot types these keys for the remote. If Spot is not running, the buttons do nothing."
                     : "Needs the Accessibility permission (see Setup). Until then the buttons do nothing.",
                     color: AXIsProcessTrusted() ? .secondary : .red)
            } else {
                Note("The remote types the arrows itself, so slides advance even if Spot is not running.")
            }
            Divider().padding(.vertical, 4)
            Picker("Hold Next", selection: $store.settings.holdNext) {
                ForEach(HoldAction.allCases) { Text($0.title).tag($0) }
            }
            Picker("Hold Next, keeping still", selection: $store.settings.holdNextStill) {
                ForEach(StillAction.allCases) { Text($0.title).tag($0) }
            }.disabled(!store.settings.holdNext.needsMotion)
            Picker("Hold Back", selection: $store.settings.holdBack) {
                ForEach(HoldAction.allCases) { Text($0.title).tag($0) }
            }
            Picker("Hold Back, keeping still", selection: $store.settings.holdBackStill) {
                ForEach(StillAction.allCases) { Text($0.title).tag($0) }
            }.disabled(!store.settings.holdBack.needsMotion)
            Note("Drawing, the slide jump and volume work by moving the remote while the button is held. A short hold with the remote kept still is then free for a second job. The slide jump works in Figma's present mode: move right for later slides, left for earlier, and let go to jump.")
            Picker("Double-click the top button", selection: $store.settings.doubleClick) {
                ForEach(DoubleAction.allCases) { Text($0.title).tag($0) }
            }
            Note("Holding the top button shows the pointer, and a single click of it is a normal mouse click. "
                 + (store.settings.doubleClick == .cyclePointer
                    ? "A double-click steps to the next of the styles ticked in the Pointer tab, and shows its name for a moment. "
                    : store.settings.doubleClick == .zoomSwap
                    ? "A double-click swaps that pointer for the zoom lens and back; the zoom shows only while the button is held. "
                    : "")
                 + "While a zoom is the style, holding Next shows it too, and tilting changes its strength.")
            Divider().padding(.vertical, 4)
            Slider(value: $store.settings.inkFade, in: 1...15) { Text("Ink fades after \(Int(store.settings.inkFade)) s") }
            Slider(value: $store.settings.inkWidth, in: 2...14) { Text("Ink width") }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: Presenting

struct SessionTab: View {
    @ObservedObject var store: Store

    var body: some View {
        Form {
            Toggle("Record what I say during sessions", isOn: $store.settings.practice)
            Toggle("Keep recording on after today", isOn: $store.settings.recordAlways)
                .disabled(!store.settings.practice)
            Toggle("Transcribe each recording when the session ends", isOn: $store.settings.autoTranscribe)
                .disabled(!store.settings.practice)
            Toggle("Tell the voices apart when transcribing", isOn: $store.settings.labelVoices)
                .disabled(Diarizer.tool == nil)
            Picker("Transcribe with", selection: $store.settings.engine) {
                ForEach(Engine.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 360)
            Note("Each session is recorded from the microphone and saved with its slide timings, and the Review tab can turn it into what was said on each slide. Unless it is kept on, recording switches itself off the next day. The microphone hears everyone in the room and anyone on a call's speakers.")
            Divider().padding(.vertical, 4)
            Toggle("Start and stop with Figma's present mode", isOn: $store.settings.autoSession)
            Note("Ctrl+Option+P starts or stops a session by hand.")
            Divider().padding(.vertical, 4)
            Section {
                Toggle("Hide the cursor", isOn: $store.settings.hideCursor)
                Toggle("Show it while I use the mouse or trackpad", isOn: $store.settings.revealOnMouse)
                    .disabled(!store.settings.hideCursor)
                Toggle("Keep the Mac and display awake", isOn: $store.settings.keepAwake)
                Toggle("Turn on Do Not Disturb", isOn: $store.settings.doNotDisturb)
                Toggle("Start the clock on the first press of Next", isOn: $store.settings.armedStart)
                Toggle("Show the head-up display on my screen", isOn: $store.settings.showHUD)
                Toggle("Show it even when the display is mirrored (the audience sees it)", isOn: $store.settings.hudOnSingleScreen)
                    .disabled(!store.settings.showHUD)
                Toggle("Show the clock in the menu bar", isOn: $store.settings.menuBarTimer)
            } header: { Text("During a session").font(.headline) }
            Divider().padding(.vertical, 4)
            Picker("Control the remote", selection: $store.settings.ownership) {
                ForEach(Ownership.allCases) { Text($0.title).tag($0) }
            }
            Note("Logi Options+ cannot share the remote, so Spot stops it while in control and starts it again afterwards. Its mouse and keyboard features pause meanwhile.")
            Divider().padding(.vertical, 4)
            TextField("Shortcut at start", text: $store.settings.startShortcut).frame(maxWidth: 400)
            TextField("Shortcut at end", text: $store.settings.stopShortcut).frame(maxWidth: 400)
            Note("Optional. Names of Shortcuts to run, for example one that turns a Focus on.")
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: Setup

struct PermissionRow: View {
    let title: String
    let granted: Bool
    let why: String
    let pane: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundColor(granted ? .green : .orange).font(.system(size: 18))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Note(why)
            }
            Spacer()
            if !granted {
                Button("Open Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
                }
            }
        }
    }
}

struct SetupTab: View {
    @ObservedObject var store: Store
    @ObservedObject var remote: Remote
    @ObservedObject var figma: FigmaWatcher
    @ObservedObject var focus: FocusControl
    weak var actions: AppActions?

    var body: some View {
        // The grants change outside the app, so look again every couple of seconds.
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Permissions").font(.headline)
                PermissionRow(title: "Input Monitoring",
                              granted: remote.connected || IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted,
                              why: "Lets Spot talk to the remote. Without it nothing works.", pane: "Privacy_ListenEvent")
                PermissionRow(title: "Accessibility",
                              granted: AXIsProcessTrusted(),
                              why: "Lets Spot read the slide number from Figma. Recent macOS lists it under \"Device Control and Data Access\".",
                              pane: "Privacy_Accessibility")
                PermissionRow(title: "Screen Recording",
                              granted: ScreenFeed.allowed,
                              why: "Lets the zoom show a live, magnified copy of the screen. Nothing is recorded or saved. macOS asks once more the first time a zoom opens.",
                              pane: "Privacy_ScreenCapture")
                PermissionRow(title: "Microphone",
                              granted: Recorder.permission == .authorized,
                              why: "Lets Spot record what is said during a session. Only used when recording is switched on.",
                              pane: "Privacy_Microphone")
                Note("In each pane, switch Spot on. If macOS offers to quit and reopen Spot, accept: it restarts itself.")
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: focus.installed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundColor(focus.installed ? .green : .orange).font(.system(size: 18))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Do Not Disturb").fontWeight(.medium)
                        // How it is done only matters while the Shortcuts still have to be added.
                        Note(!focus.problem.isEmpty ? focus.problem
                             : focus.installed ? "A session switches Do Not Disturb on, and off again when it ends."
                             : "macOS only lets an app switch a Focus through the Shortcuts app. Spot uses two one-step Shortcuts, \"\(FocusControl.onName)\" and \"\(FocusControl.offName)\".",
                             color: focus.problem.isEmpty ? .secondary : .red)
                    }
                    Spacer()
                    if !focus.installed {
                        Button(focus.installing ? "Waiting for You to Add Them…" : "Add the Shortcuts…") { focus.install() }
                            .disabled(focus.installing)
                    }
                }
                HStack(alignment: .top, spacing: 10) {
                    let missing = Transcriber.ready(store.settings.whisperModel, engine: store.settings.engine)
                    Image(systemName: missing == nil ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundColor(missing == nil ? .green : .orange).font(.system(size: 18))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Transcription").fontWeight(.medium)
                        Note(missing ?? (Transcriber.usesCohere(store.settings.engine)
                             ? "\(Transcriber.cohere?.name ?? "Cohere Transcribe") runs on this Mac and writes speech as spoken, fillers included. Nothing is sent anywhere."
                             : "Whisper runs on this Mac, with the model \(Transcriber.model(store.settings.whisperModel)?.lastPathComponent ?? ""). Nothing is sent anywhere."
                               + (Transcriber.cohere == nil && store.settings.engine != .whisper ? " Cohere Transcribe is better at fillers and far voices: run ./get-cohere.sh in the Spot folder." : "")))
                    }
                    Spacer()
                }
                HStack(alignment: .top, spacing: 10) {
                    let have = Diarizer.tool != nil
                    Image(systemName: have ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundColor(have ? .green : .secondary).font(.system(size: 18))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Voices").fontWeight(.medium)
                        Note(have ? "A transcript also says who is speaking: you, and each other voice by number. This too runs on the Mac."
                             : "Optional. With NVIDIA's nemo-speech installed, a transcript also says who is speaking. In Terminal: \(Diarizer.install)")
                    }
                    Spacer()
                }
                Divider()
                Text("Remote").font(.headline)
                LabeledRow("Status", remote.connected ? "Connected over Bluetooth" : "Asleep or not connected: press a button to wake it")
                LabeledRow("Battery", remote.battery.map { "\($0)%" + (remote.charging ? ", charging" : "") } ?? "Unknown")
                LabeledRow("Firmware", remote.firmware.isEmpty ? "Unknown" : remote.firmware)
                LabeledRow("Logi Options+", !OptionsPlus.installed ? "Not installed"
                           : OptionsPlus.running ? "Running" : OptionsPlus.stoppedByUs ? "Stopped by Spot" : "Not running")
                LabeledRow("Figma", !figma.trusted ? "Cannot be read yet" : !figma.running ? "Not open"
                           : figma.slide.map { "Slide \($0)" + (figma.total.map { " of \($0), presenting" } ?? "") } ?? "Open, no deck in front")
                HStack {
                    Text("Buzz strength")
                    Slider(value: $store.settings.buzzStrength, in: 40...255).frame(width: 260)
                    Button("Test Buzz") { actions?.testBuzz() }.disabled(!remote.connected)
                }
                HStack {
                    Text("Soft taps")
                    Slider(value: $store.settings.tapStrength, in: 20...160).frame(width: 260)
                    Button("Test (25 min)") { actions?.testTaps() }.disabled(!remote.connected)
                    Button("Test (running late)") { actions?.testNudge() }.disabled(!remote.connected)
                }
                Divider()
                Text("Buzz guide").font(.headline)
                Text("""
                     Buzzes, at things you do yourself:
                     1 short: clock started, cursor hidden
                     2 short: clock paused, talk ended, cursor shown
                     Soft taps, from the clock:
                     2 quick taps as you press Next: you reached this slide late
                     Minutes left, at each time cue and on a time check: a long tap for each 10, a medium one for 5, a short one for each minute. Above 10 minutes it rounds to the nearest 5
                     1 drawn-out tap: time is up
                     """)
                    .font(.system(size: 12)).foregroundColor(.secondary)
            }
            .padding(.trailing, 8)
            }
        }
    }
}

struct LabeledRow: View {
    let label: String, value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }
    var body: some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading)
            Text(value).foregroundColor(.secondary)
            Spacer()
        }
    }
}
