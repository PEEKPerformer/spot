// The presenter's private head-up display and the settings window.

import AppKit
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                        Text(left >= 0 ? "left" : "over").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            if let talk = session.talk, talk.target > 0 {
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
            HStack(spacing: 10) {
                if session.pace != nil {
                    Label(session.paceText, systemImage: "metronome.fill").foregroundColor(paceColor)
                }
                if !session.positionText.isEmpty {
                    Text(session.positionText).foregroundColor(.secondary)
                }
                if let e = session.expected, (session.pace ?? 0) > 3 {
                    Text("plan: \(e)").foregroundColor(.secondary)
                }
                Spacer()
                if session.mode == .rehearsing {
                    Label("Rehearsing", systemImage: "record.circle").foregroundColor(.red)
                }
            }
            .font(.system(size: 13, weight: .medium))
            if !session.notice.isEmpty {
                Text(session.notice).font(.system(size: 12)).foregroundColor(.yellow)
            }
            HStack(spacing: 10) {
                if remote.connected {
                    Label(remote.battery.map { "\($0)%" } ?? "Remote", systemImage: "battery.75")
                        .foregroundColor((remote.battery ?? 100) <= 20 ? .red : .secondary)
                } else {
                    Label("Remote not connected", systemImage: "exclamationmark.triangle.fill").foregroundColor(.red)
                }
                Spacer()
                Text(Date(), style: .time).foregroundColor(.secondary)
            }
            .font(.system(size: 11))
        }
        .padding(14)
        .frame(width: 300)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.86)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
    }
}

final class HUD {
    private var panel: NSPanel?

    func show(on screen: NSScreen, session: Session, remote: Remote) {
        hide()
        let host = NSHostingView(rootView: HUDView(session: session, remote: remote))
        let size = host.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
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
        p.contentView = host
        let f = screen.visibleFrame
        p.setFrameOrigin(NSPoint(x: f.maxX - size.width - 24, y: f.maxY - size.height - 24))
        p.orderFrontRegardless()
        panel = p
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

// MARK: - Settings

/// The pieces of the app the settings window can drive.
protocol AppActions: AnyObject {
    func startSession(_ mode: Session.Mode)
    func stopSession()
    func testBuzz()
    func demoPointer()
}

struct SettingsView: View {
    @ObservedObject var store: Store
    @ObservedObject var session: Session
    @ObservedObject var remote: Remote
    @ObservedObject var figma: FigmaWatcher
    weak var actions: AppActions?
    @State var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            TalksTab(store: store, session: session, figma: figma, actions: actions)
                .tabItem { Label("Talks", systemImage: "timer") }.tag(0)
            PointerTab(store: store, actions: actions)
                .tabItem { Label("Pointer", systemImage: "scope") }.tag(1)
            ButtonsTab(store: store)
                .tabItem { Label("Buttons", systemImage: "button.programmable") }.tag(2)
            SessionTab(store: store)
                .tabItem { Label("Presenting", systemImage: "play.rectangle") }.tag(3)
            DeviceTab(store: store, remote: remote, actions: actions)
                .tabItem { Label("Remote", systemImage: "dot.radiowaves.left.and.right") }.tag(4)
        }
        .padding(16)
        .frame(width: 660, height: 640)
    }
}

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
                            Text("\(mmss(t.target))" + (t.hasRehearsal ? ", rehearsed" : "")).font(.caption).foregroundColor(.secondary)
                        }.tag(Optional(t.id))
                    }
                }
                .frame(width: 180)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35)))
                HStack {
                    Button(action: add) { Image(systemName: "plus") }
                    Button(action: remove) { Image(systemName: "minus") }.disabled(index == nil)
                    Spacer()
                }
            }
            if let i = index {
                TalkEditor(talk: $store.talks[i], store: store, session: session, figma: figma, actions: actions)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("No talk selected").font(.headline)
                    Text("Without a talk, presenting just runs a clock. Add a talk to set a length, get buzzes as time runs down, and rehearse it so the remote can tell you when you fall behind.")
                        .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Start Presenting") { actions?.startSession(.presenting) }.disabled(session.active)
                    Spacer()
                }
            }
        }
    }

    private func add() {
        let t = Talk()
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

    private var figmaLine: String {
        if !figma.trusted { return "To read the slide number from Figma, switch Spot on in the settings pane this button opens." }
        if !figma.running { return "Figma is not open. Pace needs the Figma desktop app, or a rehearsal." }
        guard let s = figma.slide else { return "Figma is open, but no deck is in front." }
        return figma.total.map { "Figma is presenting slide \(s) of \($0)." } ?? "Figma is on slide \(s) (not presenting yet)."
    }

    private var slideLine: String {
        let n = talk.mainSlides > 0 ? talk.mainSlides : (figma.total ?? 0)
        guard n > 0 else { return "0 means the whole deck. Slides after this one (backup, questions) are not paced." }
        return "\(mmss(talk.target / Double(n))) per slide over \(n) slides." + (talk.mainSlides > 0 ? " Slides after \(n) are not paced." : "")
    }

    private var cues: Binding<String> {
        Binding(get: { talk.cueMinutes.map { $0 == $0.rounded() ? String(Int($0)) : String($0) }.joined(separator: ", ") },
                set: { talk.cueMinutes = $0.split(whereSeparator: { ", ".contains($0) }).compactMap { Double($0) }.sorted(by: >) })
    }

    var body: some View {
        Form {
            TextField("Name", text: $talk.name)
            HStack {
                TextField("Length (minutes)", value: $talk.targetMinutes, format: .number).frame(width: 190)
                Stepper("", value: $talk.targetMinutes, in: 1...240).labelsHidden()
            }
            TextField("Buzz with minutes left", text: cues)
            Text("One long buzz at each of these, three long buzzes when time is up.")
                .font(.caption).foregroundColor(.secondary)
            HStack {
                TextField("Talk ends on slide", value: $talk.mainSlides, format: .number).frame(width: 190)
                if let s = figma.slide { Button("Use \(s)") { talk.mainSlides = s }.help("Set to the slide Figma is on now") }
            }
            Text(slideLine).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(figmaLine).font(.caption).foregroundColor(figma.trusted ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                if !figma.trusted { Button("Grant…") { figma.requestAccess() } }
            }

            Divider().padding(.vertical, 4)
            if talk.hasRehearsal {
                Text(talk.rehearsedBySlide ? "Rehearsed: reached slide \(talk.steps.count + 1) in \(mmss(talk.rehearsedDuration))"
                                           : "Rehearsed: \(talk.steps.count) presses of Next in \(mmss(talk.rehearsedDuration))")
                Toggle("Scale the rehearsal to the talk length", isOn: $talk.scaleToTarget)
                Stepper("Nudge when \(Int(talk.nudgeSeconds)) s behind", value: $talk.nudgeSeconds, in: 0...120, step: 5)
                Text(talk.nudgeSeconds > 0 ? "Two short buzzes when you first fall that far behind, three each time it doubles."
                                           : "Pace nudges are off.")
                    .font(.caption).foregroundColor(.secondary)
            } else {
                Stepper("Nudge when \(Int(talk.nudgeSeconds)) s behind", value: $talk.nudgeSeconds, in: 0...120, step: 5)
                Text("Pace is even across the slides. Rehearse to pace against your own timing instead.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(session.mode == .rehearsing ? "Finish Rehearsal" : "Rehearse") {
                    session.mode == .rehearsing ? actions?.stopSession() : actions?.startSession(.rehearsing)
                }.disabled(session.mode == .presenting)
                if talk.hasRehearsal {
                    Button("Clear Rehearsal") { talk.steps = []; talk.rehearsedDuration = 0 }
                }
                if let run = store.lastRun, run.talk == talk.id, !run.steps.isEmpty, run.steps != talk.steps {
                    Button("Use Last Run (\(mmss(run.duration)))") {
                        talk.steps = run.steps
                        talk.rehearsedDuration = run.duration
                        talk.rehearsedBySlide = run.bySlide
                    }
                }
            }
            Button(session.mode == .presenting ? "Stop Presenting" : "Start Presenting") {
                session.mode == .presenting ? actions?.stopSession() : actions?.startSession(.presenting)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(session.mode == .rehearsing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PointerTab: View {
    @ObservedObject var store: Store
    weak var actions: AppActions?

    private var color: Binding<Color> {
        Binding(get: { Color(NSColor(hex: store.settings.pointerColor)) },
                set: { store.settings.pointerColor = NSColor($0).hex })
    }

    private var screenAllowed: Bool { CGPreflightScreenCaptureAccess() }

    private func requestScreen() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        Form {
            Picker("Style", selection: $store.settings.pointerMode) {
                ForEach(PointerMode.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            HStack(spacing: 12) {
                ForEach(PointerMode.allCases) { m in
                    Toggle(m.title, isOn: Binding(
                        get: { store.settings.cycle.contains(m) },
                        set: { on in
                            var c = store.settings.cycle.filter { $0 != m }
                            if on { c.append(m) }
                            store.settings.cycle = PointerMode.allCases.filter { c.contains($0) }
                        }))
                }
            }
            Text("Ticked styles are the ones \"Switch pointer style\" steps through.")
                .font(.caption).foregroundColor(.secondary)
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
            HStack {
                Text(screenAllowed ? "Zoom shows live video of the screen. A button can also switch it on hands-free: see Buttons."
                                   : "Zoom needs Screen Recording permission for Spot. Until then it falls back to the spotlight.")
                    .font(.caption).foregroundColor(screenAllowed ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                if !screenAllowed { Button("Grant…") { requestScreen() } }
            }
            Divider().padding(.vertical, 4)
            Slider(value: $store.settings.pointerSpeed, in: 0.3...3) { Text("Speed") }
            Slider(value: $store.settings.steadiness, in: 0...0.95) { Text("Steadiness") }
            Text("Steadiness filters out hand tremor. Higher is smoother but lags a little.")
                .font(.caption).foregroundColor(.secondary)
            Toggle("Move the hidden cursor to where I pointed, so a click lands there", isOn: $store.settings.cursorFollows)
            Picker("Audience display", selection: $store.settings.audienceScreen) {
                Text("Automatic (external display if there is one)").tag("auto")
                ForEach(NSScreen.screens.map { $0.localizedName }, id: \.self) { Text($0).tag($0) }
            }
            Button("Show Me (3 seconds)") { actions?.demoPointer() }
        }
    }
}

struct ButtonsTab: View {
    @ObservedObject var store: Store

    var body: some View {
        Form {
            Picker("Next and Back type", selection: $store.settings.navKeys) {
                ForEach(NavKeys.allCases) { Text($0.title).tag($0) }
            }
            if store.settings.navKeys != .native {
                Text(AXIsProcessTrusted()
                     ? "Spot types these keys for the remote. If Spot is not running, the buttons do nothing."
                     : "Needs Accessibility permission for Spot (System Settings, Privacy & Security). Until then the buttons do nothing.")
                    .font(.caption).foregroundColor(AXIsProcessTrusted() ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The remote types the arrows itself, so slides advance even if Spot is not running.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Divider().padding(.vertical, 4)
            Picker("Hold Next", selection: $store.settings.holdNext) {
                ForEach(HoldAction.allCases) { Text($0.title).tag($0) }
            }
            Picker("Hold Back", selection: $store.settings.holdBack) {
                ForEach(HoldAction.allCases) { Text($0.title).tag($0) }
            }
            Picker("Double-click the top button", selection: $store.settings.doubleClick) {
                ForEach(DoubleAction.allCases) { Text($0.title).tag($0) }
            }
            Text("Holding the top button always shows the pointer. A single click of it is a normal mouse click. With a zoom switched on, holding the top button moves the zoom, and the next slide change switches it off.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 4)
            Slider(value: $store.settings.inkFade, in: 1...15) { Text("Ink fades after \(Int(store.settings.inkFade)) s") }
            Slider(value: $store.settings.inkWidth, in: 2...14) { Text("Ink width") }
        }
    }
}

struct SessionTab: View {
    @ObservedObject var store: Store

    var body: some View {
        Form {
            Section {
                Toggle("Hide the cursor", isOn: $store.settings.hideCursor)
                Toggle("Show it while I use the mouse or trackpad", isOn: $store.settings.revealOnMouse)
                    .disabled(!store.settings.hideCursor)
                Toggle("Keep the Mac and display awake", isOn: $store.settings.keepAwake)
                Toggle("Start the clock on the first press of Next", isOn: $store.settings.armedStart)
                Toggle("Show the head-up display on my screen", isOn: $store.settings.showHUD)
                Toggle("Show it with a single display too (the audience sees it)", isOn: $store.settings.hudOnSingleScreen)
                    .disabled(!store.settings.showHUD)
                Toggle("Show the clock in the menu bar", isOn: $store.settings.menuBarTimer)
            } header: { Text("When I start presenting").font(.headline) }
            Divider().padding(.vertical, 4)
            Picker("Control the remote", selection: $store.settings.ownership) {
                ForEach(Ownership.allCases) { Text($0.title).tag($0) }
            }
            Text("Logi Options+ cannot share the remote, so Spot stops it while in control and starts it again afterwards. Its mouse and keyboard features pause meanwhile.")
                .font(.caption).foregroundColor(.secondary).lineLimit(3).frame(maxWidth: 400, alignment: .leading)
            Divider().padding(.vertical, 4)
            TextField("Shortcut at start", text: $store.settings.startShortcut).frame(maxWidth: 400)
            TextField("Shortcut at end", text: $store.settings.stopShortcut).frame(maxWidth: 400)
            Text("Optional. Names of Shortcuts to run, for example one that turns a Focus on.")
                .font(.caption).foregroundColor(.secondary)
        }
    }
}

struct DeviceTab: View {
    @ObservedObject var store: Store
    @ObservedObject var remote: Remote
    weak var actions: AppActions?

    var body: some View {
        Form {
            if remote.connected {
                LabeledRow("Status", "Connected over Bluetooth")
                LabeledRow("Battery", remote.battery.map { "\($0)%" + (remote.charging ? ", charging" : "") } ?? "Unknown")
                LabeledRow("Firmware", remote.firmware.isEmpty ? "Unknown" : remote.firmware)
            } else if remote.needsPermission {
                Text("Spot needs Input Monitoring permission to talk to the remote.").foregroundColor(.red)
                Text("System Settings, Privacy & Security, Input Monitoring, turn on Spot.").foregroundColor(.secondary)
            } else {
                Text("Remote not connected. Press a button to wake it.").foregroundColor(.secondary)
            }
            LabeledRow("Logi Options+", !OptionsPlus.installed ? "Not installed"
                       : OptionsPlus.running ? "Running" : OptionsPlus.stoppedByUs ? "Stopped by Spot" : "Not running")
            Divider().padding(.vertical, 4)
            Slider(value: $store.settings.buzzStrength, in: 40...255) { Text("Buzz strength") }
            Button("Test Buzz") { actions?.testBuzz() }.disabled(!remote.connected)
            Divider().padding(.vertical, 4)
            Text("Buzz guide").font(.headline)
            Text("""
                 1 short: clock started, cursor hidden
                 2 short: behind pace, clock paused, cursor shown
                 3 short: well behind pace
                 1 long: a time cue (minutes left)
                 3 long: time is up
                 """)
                .font(.system(size: 12)).foregroundColor(.secondary)
        }
    }
}

struct LabeledRow: View {
    let label: String, value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }
    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
    }
}
