// Spot: a presenter's companion for the Logitech Spotlight.
//
// With no arguments (or "daemon") this is the menu-bar app. The same binary is also the
// command line for it:
//
//   spot present start|stop      spot rehearse start|stop
//   spot cursor hide|show|toggle spot settings [tab]      spot demo
//   spot buzz [length 0-10] [intensity 0-255]             spot battery | status | listen
//   spot practice on|off         spot runs                spot transcribe [folder]
//   spot voices [folder]
//   spot capture [folder] [steps]   record traces of the remote (PROTOCOL.md)
//   spot sim <event> [dx dy]     feed a fake button event to the running app
//   spot install | uninstall     start at login (LaunchAgent)

import AppKit
import IOKit.hid

func fail(_ s: String) -> Never {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    exit(1)
}

/// Holds an exclusive lock for the app's lifetime. Returns nil when another copy has it.
func takeLock() -> Int32? {
    try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { return nil }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        close(fd)
        return nil
    }
    return fd
}

func appRunning() -> Bool {
    guard let fd = takeLock() else { return true }
    flock(fd, LOCK_UN)
    close(fd)
    return false
}

func tell(_ message: String) {
    guard appRunning() else { fail("Spot is not running. Start it with: spot install (or run spot with no arguments)") }
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name("\(appLabel).cmd"), object: message, userInfo: nil, deliverImmediately: true)
    // Give the notification time to leave before this process exits.
    Thread.sleep(forTimeInterval: 0.15)
}

func openDevice() -> HidPP {
    let h = HidPP()
    guard h.waitForDevice() else {
        if h.openStatus != kIOReturnSuccess {
            fail("Cannot open the Spotlight: this terminal needs Input Monitoring permission.")
        }
        fail("Spotlight not found. Press a button to wake it and check it is paired over Bluetooth.")
    }
    return h
}

func batteryText(_ r: [UInt8]) -> String {
    let states = ["discharging", "charging", "almost full", "full", "slow charge", "battery fault", "thermal fault"]
    return "\(r[0])% (\(Int(r[2]) < states.count ? states[Int(r[2])] : "status \(r[2])"))"
}

func executablePath() -> String {
    var size = UInt32(MAXPATHLEN)
    var buf = [CChar](repeating: 0, count: Int(size))
    _NSGetExecutablePath(&buf, &size)
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
if let verb = args.first, verb != "daemon" { HidPP.swId = 0x0C }

switch args.first ?? "daemon" {
case "daemon":
    guard let lock = takeLock() else {
        // Already running: a second launch just brings up its settings window.
        tell("settings")
        exit(0)
    }
    _ = lock
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = AppController()
    app.delegate = controller
    app.run()

case "cursor":
    guard args.count == 2, ["hide", "show", "toggle"].contains(args[1]) else { fail("usage: spot cursor hide|show|toggle") }
    tell("cursor.\(args[1])")
    Thread.sleep(forTimeInterval: 0.2)
    print("cursor", (try? String(contentsOf: stateURL, encoding: .utf8)) ?? "unknown")

case "present", "rehearse":
    guard args.count == 2, ["start", "stop"].contains(args[1]) else { fail("usage: spot \(args[0]) start|stop") }
    tell("\(args[0]).\(args[1])")

case "settings":
    tell(args.count > 1 ? (args[1] == "close" ? "settings.close" : "settings \(args[1])") : "settings")

case "practice", "record":
    guard args.count == 2, ["on", "off", "always"].contains(args[1]) else { fail("usage: spot record on|off|always") }
    tell("practice.\(args[1])")

case "tell":
    // Pass a raw command to the running app, for trying things out.
    tell(args.dropFirst().joined(separator: " "))

case "capture":
    // Record what the remote sends, one short file for each thing it can do, for people who
    // want to study the protocol and for the tests. See PROTOCOL.md.
    //
    //   spot capture [folder] [step numbers]     with numbers, only those steps are done again
    struct Step {
        var name, title, ask: String
        var seconds: Int
        /// How the buttons must be routed when the step begins: "builtin" (all left with the
        /// remote), "owned" (what Spot takes by default) or "diverted" (Next and Back too).
        var mode: String
        var commands: [(String, Double)] = []
        /// The routing the step leaves behind, when it changes it.
        var leaves: String? = nil
        /// Events that Spot must have decoded for the step to count as done.
        var needs: [String] = []
        /// The remote is known to send nothing here, so a silent file is not a failed one.
        var quiet = false
    }
    let steps = [
        Step(name: "01-connect", title: "What Spot asks the remote when it connects, and what the remote says about itself",
             ask: "Nothing to do.", seconds: 7, mode: "builtin", commands: [("capture.describe", 5)]),
        Step(name: "02-next-back-builtin", title: "Next and Back before Spot takes them: the remote types arrow keys",
             ask: "Press Next once, then Back once.", seconds: 7, mode: "builtin"),
        Step(name: "03-top-button-builtin", title: "The top button before Spot takes it",
             ask: "Click the top button once. Then hold it for two seconds and let go.", seconds: 9, mode: "builtin"),
        Step(name: "04-hold-next-back-builtin", title: "Holding Next, then Back, before Spot takes them",
             ask: "Hold Next for two seconds and let go. Then do the same with Back.", seconds: 10, mode: "builtin", quiet: true),
        Step(name: "05-take-over", title: "Spot routes the held buttons and the double-click to itself",
             ask: "Nothing to do.", seconds: 5, mode: "builtin", commands: [("capture.mode owned", 3)], leaves: "owned"),
        Step(name: "06-next-back", title: "Next and Back while Spot holds the remote: still typed by the remote",
             ask: "Press Next once, then Back once.", seconds: 7, mode: "owned", needs: ["click next", "click back"]),
        Step(name: "07-click-top", title: "A single click of the top button while Spot holds the remote",
             ask: "Click the top button once.", seconds: 5, mode: "owned"),
        Step(name: "08-hold-top", title: "Holding the top button with the remote still",
             ask: "Hold the top button for two seconds, keeping the remote still, then let go.", seconds: 7, mode: "owned",
             needs: ["hold pointer down", "hold pointer up"]),
        Step(name: "09-hold-top-move", title: "Holding the top button and moving: the pointer",
             ask: "Hold the top button, draw one slow circle in the air, then let go.", seconds: 8, mode: "owned",
             needs: ["hold pointer down", "motion pointer", "hold pointer up"]),
        Step(name: "10-double-click", title: "A double-click of the top button",
             ask: "Double-click the top button.", seconds: 5, mode: "owned", needs: ["double"]),
        Step(name: "11-hold-next-move", title: "Holding Next and moving: ink, and the zoom strength",
             ask: "Hold Next, move the remote up and then down, then let go.", seconds: 8, mode: "owned",
             needs: ["hold next down", "motion next", "hold next up"]),
        Step(name: "12-hold-back-sweep", title: "Holding Back and sweeping: the slide dial",
             ask: "Hold Back, sweep the remote left and then right, then let go.", seconds: 8, mode: "owned",
             needs: ["hold back down", "motion back", "hold back up"]),
        Step(name: "13-take-next-back", title: "Spot routes the Next and Back clicks to itself as well",
             ask: "Nothing to do.", seconds: 5, mode: "owned", commands: [("capture.mode diverted", 3)], leaves: "diverted"),
        Step(name: "14-next-back-taken", title: "Next and Back, clicked and held, when Spot has taken the clicks too",
             ask: "Press Next once, then Back once. Then hold Next for two seconds and let go.", seconds: 10, mode: "diverted",
             needs: ["click next", "click back", "hold next down", "hold next up"]),
        Step(name: "15-vibrate", title: "Three vibrations: a 60 ms tap, the usual 232 ms, and one second",
             ask: "Nothing to do. The remote buzzes three times.", seconds: 7, mode: "diverted",
             commands: [("capture.buzz tap", 1.2), ("capture.buzz short", 1.6), ("capture.buzz long", 2.4)]),
        Step(name: "16-give-back", title: "Spot gives the buttons back",
             ask: "Nothing to do.", seconds: 5, mode: "diverted", commands: [("capture.mode builtin", 3)], leaves: "builtin"),
    ]
    let rest = Array(args.dropFirst())
    let wanted = Set(rest.compactMap { Int($0) })
    let folder = URL(fileURLWithPath: rest.first { Int($0) == nil } ?? "traces").standardizedFileURL
    func number(_ s: Step) -> Int { Int(s.name.prefix(2)) ?? 0 }
    let chosen = steps.filter { wanted.isEmpty || wanted.contains(number($0)) }
    guard !chosen.isEmpty, wanted.count == (wanted.isEmpty ? 0 : chosen.count) else { fail("The steps are numbered 1 to \(steps.count).") }
    guard appRunning() else { fail("Spot is not running. Start it with: spot install") }
    do {
        let h = HidPP()
        guard h.waitForDevice(2), (try? h.feature(Feature.battery, 0)) != nil else {
            fail("The remote is asleep or not paired. Press any button on it, then run this again.")
        }
    }
    func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
    /// One file: start it, say what to do, give the time to do it, close it.
    func record(_ s: Step) {
        let path = folder.appendingPathComponent(s.name + ".txt").path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        tell("trace.start \(path) \(s.title)")
        tell("trace.note \(s.ask)")
        print("\n\(s.name)\n  \(s.ask)")
        var used = 0.0
        for (command, wait) in s.commands { tell(command); pause(wait); used += wait + 0.15 }
        for left in stride(from: s.seconds - Int(used), to: 0, by: -1) {
            print("  \(left) ", terminator: "\r")
            fflush(stdout)
            pause(1)
        }
        tell("trace.stop")
    }
    let length = 10 + chosen.reduce(0) { $0 + $1.seconds }
    print("""
    This records \(chosen.count == steps.count ? "the remote" : "\(chosen.count) of the \(steps.count) steps") into
    \(folder.path)
    and takes about \(length < 90 ? "\(length) seconds" : "\((length + 30) / 60) minutes").

    While it runs, Logi Options+ is stopped and Spot does not act on the buttons. In some
    steps the top button is a mouse click and Next and Back type arrow keys, so keep this
    window in front and the mouse pointer over it. Each step says what to press and counts
    down the seconds you have for it.
    """)
    // Ctrl+C must not leave Spot in the middle of a capture, with Options+ stopped.
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    interrupt.setEventHandler {
        tell("capture.end")
        print("\n\nStopped. Logi Options+ is starting again.")
        exit(130)
    }
    interrupt.resume()
    tell("capture.begin")
    print("\nStopping Logi Options+…")
    pause(10)
    var mode = "builtin"
    for s in chosen {
        // Reached out of order, when only some steps are done again. No file is open, so
        // this is not recorded.
        if s.mode != mode {
            tell("capture.mode \(s.mode)")
            pause(3)
        }
        record(s)
        mode = s.leaves ?? s.mode
    }
    tell("capture.end")
    tcflush(STDIN_FILENO, TCIFLUSH)          // the arrow keys the remote typed at this window
    print("\n\nDone. Logi Options+ is starting again.\n")

    // Say what was recorded, and which steps did not come out.
    var again: [Int] = []
    for s in chosen {
        let label = s.name.padding(toLength: 28, withPad: " ", startingAt: 0)
        guard let text = try? String(contentsOf: folder.appendingPathComponent(s.name + ".txt"), encoding: .utf8) else {
            print("  \(label)not recorded")
            again.append(number(s))
            continue
        }
        let reports = Trace.parse(text).lines.filter { $0.kind == .fromRemote }.count
        let played = Remote.replay(text)
        var wrong: String?
        if reports == 0 {
            wrong = s.quiet ? nil : "the remote sent nothing"
        } else if Trace.endsHeld(text) {
            wrong = "a button was still down when the time ran out"
        } else if played.got != played.expected {
            wrong = "it does not play back as it was recorded (was a button down when it began?)"
        } else if s.commands.contains(where: { $0.0 == "capture.describe" }) && !text.contains(Trace.allAsked) {
            wrong = "the time ran out before the remote had answered everything"
        } else if let missing = s.needs.first(where: { need in !played.expected.contains { $0.hasPrefix(need) } }) {
            wrong = "Spot saw no '\(missing)'"
        }
        print("  \(label)\(reports) reports from the remote, \(played.expected.count) events"
              + (wrong.map { "  <- " + $0 } ?? (reports == 0 ? "  (it sends nothing for these holds)" : "")))
        if wrong != nil { again.append(number(s)) }
    }
    let descriptor = FileManager.default.fileExists(atPath: folder.appendingPathComponent("report-descriptor.hex").path)
    if chosen.contains(where: { number($0) == 1 }) { print("  report-descriptor.hex        \(descriptor ? "written" : "macOS did not give the descriptor")") }
    if again.isEmpty {
        print("\nEvery step came out.")
    } else {
        print("\nDo these again: ./spot capture \(again.map(String.init).joined(separator: " "))")
    }
    print("Read the files before you share them. The unit's own id is blanked, and nothing but the remote's reports is in them.")

case "showcase":
    // Pictures for the README, on made-up data. See Showcase.swift and shots.sh.
    guard args.count == 3 else { fail("usage: spot showcase stills|pointer <folder>") }
    Showcase.run(args[1], args[2])

case "runs":
    // Recorded practice runs, newest last, with what each folder holds.
    let folders = ((try? FileManager.default.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    if folders.isEmpty { print("No recorded runs yet. Switch on practice mode: spot practice on") }
    for f in folders {
        let has = { (name: String) in FileManager.default.fileExists(atPath: f.appendingPathComponent(name).path) }
        print(f.path)
        print("    " + (has("audio.m4a") ? "audio" : "no audio") + (has("transcript.json") ? ", transcribed: rehearsal.md" : ", not transcribed")
              + (RunFolder.voiced(f) ? ", voices told apart" : ""))
    }

case "transcribe":
    // Works without the app running: everything it needs is in the run's folder.
    let folders = ((try? FileManager.default.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    // "--whisper" or "--cohere" picks the model for this one run.
    let forced = args.dropFirst().compactMap { $0.hasPrefix("--") ? Engine(rawValue: String($0.dropFirst(2))) : nil }.first
    let named = args.dropFirst().first { !$0.hasPrefix("--") }
    let target = named.map { URL(fileURLWithPath: $0) } ?? folders.last { FileManager.default.fileExists(atPath: RunFolder.audio($0).path) }
    guard let folder = target else { fail("No recorded run to transcribe.") }
    let settings = Store.shared.settings
    let engine = forced ?? settings.engine
    print("Transcribing \(folder.lastPathComponent) with \(Transcriber.usesCohere(engine) ? Transcriber.cohere?.name ?? "Cohere Transcribe" : "Whisper")…")
    let began = Date()
    switch Transcriber.transcribe(folder, model: settings.whisperModel, language: settings.whisperLanguage, voices: settings.labelVoices, engine: engine) {
    case .words(let n, let voices):
        print(String(format: "%d words%@ in %.0f s", n, voices > 0 ? ", \(voices) voices" : "", Date().timeIntervalSince(began)))
        if voices == 0 && settings.labelVoices && Diarizer.tool == nil { print("Voices not told apart: nemo-speech is not installed (\(Diarizer.install))") }
        print(RunFolder.notes(folder).path)
    case .failed(let why):
        fail(why)
    }

case "voices":
    // Tell the voices apart in a run that is already transcribed.
    let folders = ((try? FileManager.default.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    let target = args.count > 1 ? URL(fileURLWithPath: args[1]) : folders.last { FileManager.default.fileExists(atPath: RunFolder.transcript($0).path) }
    guard let folder = target else { fail("No transcribed run to label.") }
    print("Telling the voices apart in \(folder.lastPathComponent)…")
    let began = Date()
    switch Transcriber.label(folder) {
    case .words(let n, let voices):
        print(String(format: "%d words, %d voices, in %.0f s", n, voices, Date().timeIntervalSince(began)))
        print(RunFolder.notes(folder).path)
    case .failed(let why):
        fail(why)
    }

case "jump":
    guard args.count == 2, Int(args[1]) != nil else { fail("usage: spot jump <slide number>") }
    tell("jump \(args[1])")

case "demo", "quit", "where", "reseat", "menu", "feedback", "timecheck", "nudge":
    tell(args[0])

case "sim":
    guard args.count >= 2 else { fail("usage: spot sim next|back|double|pointer.down|pointer.up|next.down|next.up|back.down|back.up|move dx dy") }
    tell(args.joined(separator: " "))

case "buzz":
    let h = openDevice()
    let length = args.count > 1 ? UInt8(args[1]) ?? 0 : 0
    let intensity = args.count > 2 ? UInt8(args[2]) ?? 128 : 128
    do { _ = try h.feature(Feature.presenter, 1, [min(length, 10), 0xE8, intensity]) } catch { fail("\(error)") }

case "battery":
    let h = openDevice()
    do { print(batteryText(try h.feature(Feature.battery, 0))) } catch { fail("\(error)") }

case "status":
    let running = appRunning()
    print("app:      ", running ? "running" : "not running")
    if running { print("cursor:   ", (try? String(contentsOf: stateURL, encoding: .utf8)) ?? "unknown") }
    print("options+: ", !OptionsPlus.installed ? "not installed" : OptionsPlus.running ? "running"
          : OptionsPlus.stoppedByUs ? "stopped by Spot" : "not running")
    let h = HidPP()
    if h.waitForDevice(2), let r = try? h.feature(Feature.battery, 0) {
        print("spotlight: connected, battery", batteryText(r))
        if let reprog = try? h.index(of: Feature.reprog) {
            let names: [(UInt16, String)] = [(0xD8, "pointer hold"), (0xD9, "next"), (0xDA, "next hold"),
                                             (0xDB, "back"), (0xDC, "back hold"), (0xDF, "double-click")]
            let routed = names.compactMap { cid, name -> String? in
                guard let rep = try? h.call(reprog, 2, [0, UInt8(cid)]), rep[2] & 1 == 1 else { return nil }
                return name
            }
            print("routed to software:", routed.isEmpty ? "nothing (plain keyboard and mouse)" : routed.joined(separator: ", "))
        }
    } else {
        print("spotlight: not reachable")
    }

case "listen":
    let h = openDevice()
    let names: [UInt16: String] = [0xD8: "pointer hold", 0xD9: "next click", 0xDA: "next hold",
                                   0xDB: "back click", 0xDC: "back hold", 0xDF: "pointer double-click"]
    let reprog = try? h.index(of: Feature.reprog)
    h.onEvent = { feat, fn, data in
        let hex = data.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")
        var note = ""
        if feat == reprog && fn == 0 {
            let cids = stride(from: 0, to: 8, by: 2).map { UInt16(data[$0]) << 8 | UInt16(data[$0 + 1]) }.filter { $0 != 0 }
            note = cids.isEmpty ? "  released" : "  " + cids.map { names[$0] ?? String(format: "0x%04x", $0) }.joined(separator: " + ")
        }
        log(String(format: "feature %2d fn %d: ", feat, fn) + hex + note)
    }
    h.onReport = { b in log("report " + b.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")) }
    print("Listening. Press buttons on the Spotlight. Ctrl+C to stop.")
    CFRunLoopRun()

case "install":
    // Copy the app to /Applications and run it from there, started by launchd.
    //
    // It has to be /Applications. While a menu-bar manager has anything hidden, macOS 27
    // stops drawing the menu-bar icon of an app that runs from anywhere else, the user's
    // own ~/Applications included: the icon keeps a position and is simply not painted
    // (thaw-app/Thaw#1326, #1142). And the copy must never be started from a terminal,
    // because macOS then files its icon under the terminal for good.
    let built = URL(fileURLWithPath: executablePath()).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let apps = URL(fileURLWithPath: "/Applications")
    guard FileManager.default.isWritableFile(atPath: apps.path) else { fail("Cannot write to /Applications. Copy Spot.app there by hand, then run its spot install.") }
    let home = apps.appendingPathComponent("Spot.app")
    let old = homeDir.appendingPathComponent("Applications/Spot.app")          // where earlier versions went
    OptionsPlus.launchctl(["bootout", "gui/\(getuid())/\(appLabel)"])
    // A copy started some other way (opened from Finder, say) outlives the launchd job.
    if appRunning() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("\(appLabel).cmd"), object: "quit", userInfo: nil, deliverImmediately: true)
    }
    for _ in 0..<40 where appRunning() { Thread.sleep(forTimeInterval: 0.25) }
    if appRunning() { fail("Spot is still running and would not quit. Quit it and run install again.") }
    if built.standardizedFileURL != home.standardizedFileURL {
        guard built.pathExtension == "app" else { fail("Run install from inside Spot.app (build it first with ./build.sh).") }
        try? FileManager.default.removeItem(at: home)
        if built.standardizedFileURL != old.standardizedFileURL { try? FileManager.default.removeItem(at: old) }
        do { try FileManager.default.copyItem(at: built, to: home) } catch { fail("Could not copy Spot.app to \(home.path): \(error.localizedDescription)") }
    }
    let plist: [String: Any] = [
        "Label": appLabel,
        "ProgramArguments": [home.appendingPathComponent("Contents/MacOS/spot").path, "daemon"],
        "RunAtLoad": true,
        // Always restart: macOS quits the app when a privacy permission is granted.
        // "Quit Spot" unloads the job, so quitting still means quitting.
        "KeepAlive": true,
        "LimitLoadToSessionType": "Aqua",
        "ProcessType": "Interactive",
        "StandardOutPath": logURL.path,
        "StandardErrorPath": logURL.path,
    ]
    let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try! data.write(to: agentURL)
    let st = OptionsPlus.launchctl(["bootstrap", "gui/\(getuid())", agentURL.path])
    print(st == 0 ? "installed to \(home.path) and started (log: \(logURL.path))" : "launchctl bootstrap failed with status \(st)")
    exit(st)

case "uninstall":
    OptionsPlus.launchctl(["bootout", "gui/\(getuid())/\(appLabel)"])
    try? FileManager.default.removeItem(at: agentURL)
    print("uninstalled")

default:
    print("""
    usage: spot [command]
      (no command)                 run the menu-bar app
      present start|stop           rehearse start|stop
      cursor hide|show|toggle      settings [tab]      demo
      feedback                     end the talk and take feedback (again: back to the talk)
      jump <n>                     go to slide n in Figma       timecheck: buzz the minutes left
      record on|off|always         record sessions (on: for today only)
      runs                         list recorded practice runs
      transcribe [folder] [--whisper|--cohere]
                                   transcribe a run (the latest by default)
      voices [folder]              tell the voices apart in a transcribed run
      capture [folder] [steps]     record traces of the remote, with prompts (default: ./traces);
                                   with step numbers, do only those steps again
      buzz [length 0-10] [intensity 0-255]
      battery | status | listen
      sim <event> [dx dy]          feed a fake button event to the running app
      install | uninstall          start at login
    """)
}
