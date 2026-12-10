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
    let folder = URL(fileURLWithPath: args.count > 1 ? args[1] : "traces").standardizedFileURL
    guard appRunning() else { fail("Spot is not running. Start it with: spot install") }
    do {
        let h = HidPP()
        guard h.waitForDevice(2), (try? h.feature(Feature.battery, 0)) != nil else {
            fail("The remote is asleep or not paired. Press any button on it, then run this again.")
        }
    }
    func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
    /// One file: start it, say what to do, give the time to do it, close it.
    func step(_ name: String, _ title: String, _ ask: String, _ seconds: Int, _ commands: [(String, Double)] = []) {
        let path = folder.appendingPathComponent(name + ".txt").path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        tell("trace.start \(path) \(title)")
        tell("trace.note \(ask)")
        print("\n\(name)\n  \(ask)")
        var used = 0.0
        for (command, wait) in commands { tell(command); pause(wait); used += wait + 0.15 }
        for left in stride(from: seconds - Int(used), to: 0, by: -1) {
            print("  \(left) ", terminator: "\r")
            fflush(stdout)
            pause(1)
        }
        tell("trace.stop")
    }
    print("""
    This records about a minute and a half of the remote, in twelve short files in
    \(folder.path)

    While it runs, Logi Options+ is stopped and Spot does not act on the buttons. Until
    step 4 the top button is still a mouse click and Next and Back still type arrow keys,
    so keep this window in front and the mouse pointer over it.
    """)
    tell("capture.begin")
    print("\nStopping Logi Options+…")
    pause(8)
    step("01-connect", "What Spot asks the remote when it connects, and what the remote says about itself",
         "Nothing to do.", 6, [("capture.describe", 4)])
    step("02-next-back-builtin", "Next and Back before Spot takes them: the remote types arrow keys",
         "Press Next once, then Back once.", 7)
    step("03-top-button-builtin", "The top button before Spot takes it",
         "Click the top button once. Then hold it for two seconds and let go.", 9)
    step("04-take-over", "Spot routes the held buttons and the double-click to itself",
         "Nothing to do.", 5, [("capture.own on", 3)])
    step("05-next-back", "Next and Back while Spot holds the remote",
         "Press Next once, then Back once.", 7)
    step("06-hold-top", "Holding the top button with the remote still",
         "Hold the top button for two seconds, keeping the remote still, then let go.", 7)
    step("07-hold-top-move", "Holding the top button and moving: the pointer",
         "Hold the top button, draw one slow circle in the air, then let go.", 8)
    step("08-double-click", "A double-click of the top button",
         "Double-click the top button.", 5)
    step("09-hold-next-move", "Holding Next and moving: ink, and the zoom strength",
         "Hold Next, move the remote up and then down, then let go.", 8)
    step("10-hold-back-sweep", "Holding Back and sweeping: the slide dial",
         "Hold Back, sweep the remote left and then right, then let go.", 8)
    step("11-vibrate", "Three vibrations: a 60 ms tap, the usual 232 ms, and one second",
         "Nothing to do. The remote buzzes three times.", 7, [("capture.buzz tap", 1.2), ("capture.buzz short", 1.6), ("capture.buzz long", 2.4)])
    step("12-give-back", "Spot gives the buttons back",
         "Nothing to do.", 5, [("capture.own off", 3)])
    tell("capture.end")
    print("\n\nDone. Logi Options+ is starting again.")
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
      capture [folder]             record traces of the remote, with prompts (default: ./traces)
      buzz [length 0-10] [intensity 0-255]
      battery | status | listen
      sim <event> [dx dy]          feed a fake button event to the running app
      install | uninstall          start at login
    """)
}
