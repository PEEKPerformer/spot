// Do Not Disturb for the length of a session, so no message banner lands on a slide.
//
// macOS gives apps no direct way to switch a Focus. The supported route is the Shortcuts
// app's "Set Focus" action, so Spot keeps two one-step Shortcuts, "Spot Focus On" and
// "Spot Focus Off", and runs them with /usr/bin/shortcuts. It can build and sign the pair
// itself; adding them to the Shortcuts app takes one click each from the user.

import AppKit
import Combine

final class FocusControl: ObservableObject {
    static let onName = "Spot Focus On", offName = "Spot Focus Off"

    /// Both Shortcuts are in the Shortcuts app.
    @Published private(set) var installed = false
    @Published private(set) var installing = false
    @Published private(set) var problem = ""

    private let queue = DispatchQueue(label: "land.bfer.spot.focus")
    private let marker = cacheDir.appendingPathComponent("\(appLabel).focus-on")
    private var last: Process?

    /// Spot switched Do Not Disturb on and still owes switching it off.
    var owed: Bool { FileManager.default.fileExists(atPath: marker.path) }

    /// Whether any Focus is on right now. Nil when the system's record cannot be read,
    /// which is the usual case: macOS keeps that folder from apps without Full Disk Access.
    static var active: Bool? {
        let url = homeDir.appendingPathComponent("Library/DoNotDisturb/DB/Assertions.json")
        guard let raw = try? Data(contentsOf: url),
              let top = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let data = top["data"] as? [[String: Any]] else { return nil }
        return data.contains { !(($0["storeAssertionRecords"] as? [Any]) ?? []).isEmpty }
    }

    // MARK: switching

    /// Turn Do Not Disturb on. When Spot can see that a Focus is already on, it leaves it
    /// alone and does not end it afterwards. When it cannot see, it switches Do Not Disturb
    /// on and off regardless.
    func begin() {
        guard installed else { return }
        if FocusControl.active == true {
            log("a Focus is already on, leaving it as it is")
            return
        }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
        launch(Self.onName)
        log("Do Not Disturb on")
    }

    func end() {
        guard owed else { return }
        try? FileManager.default.removeItem(at: marker)
        launch(Self.offName)
        log("Do Not Disturb off")
    }

    /// Give the last switch a moment to finish. Used on the way out, because quitting
    /// takes child processes down with it.
    func settle(_ seconds: TimeInterval = 3) {
        let end = Date().addingTimeInterval(seconds)
        while let p = last, p.isRunning, Date() < end { usleep(50_000) }
    }

    /// Start a Shortcut without waiting for it, so nothing on the main thread stalls.
    private func launch(_ name: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        p.arguments = ["run", name]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        // `shortcuts` reads its standard input to the end before doing anything, so an
        // inherited input that never closes would hang it.
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { done in
            if done.terminationStatus != 0 { log("Shortcut \"\(name)\" failed with status \(done.terminationStatus)") }
        }
        do { try p.run() } catch { log("could not run Shortcut \"\(name)\": \(error.localizedDescription)") }
        last = p
    }

    // MARK: the Shortcuts themselves

    /// Run `shortcuts` and wait, with a time limit. Only ever called off the main thread.
    private func tool(_ args: [String], limit: TimeInterval = 40) -> (status: Int32, output: String) {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        p.arguments = args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let end = Date().addingTimeInterval(limit)
        while p.isRunning && Date() < end { usleep(100_000) }
        if p.isRunning {
            p.terminate()
            return (-2, "")
        }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, out)
    }

    /// Look in the Shortcuts app for the pair.
    func refresh() {
        queue.async {
            let names = Set(self.tool(["list"]).output.split(separator: "\n").map(String.init))
            let have = names.contains(Self.onName) && names.contains(Self.offName)
            DispatchQueue.main.async {
                if self.installed != have { self.installed = have }
                if have { self.installing = false; self.problem = "" }
            }
        }
    }

    private func workflow(on: Bool) -> [String: Any] {
        var params: [String: Any] = [
            "Enabled": on ? 1 : 0,
            "FocusModes": ["DisplayString": "Do Not Disturb", "Identifier": "com.apple.donotdisturb.mode.default"],
        ]
        if on { params["AssertionType"] = "Turned Off" }       // stay on until switched off
        return [
            "WFWorkflowClientVersion": "2607.0.3",
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowIcon": ["WFWorkflowIconStartColor": 4274264319, "WFWorkflowIconGlyphNumber": 59511],
            "WFWorkflowImportQuestions": [Any](),
            "WFWorkflowTypes": [Any](),
            "WFWorkflowInputContentItemClasses": [Any](),
            "WFWorkflowOutputContentItemClasses": [Any](),
            "WFWorkflowHasOutputFallback": false,
            "WFWorkflowHasShortcutInputVariables": false,
            "WFWorkflowActions": [[
                "WFWorkflowActionIdentifier": "is.workflow.actions.dnd.set",
                "WFWorkflowActionParameters": params,
            ]],
        ]
    }

    /// Build and sign the two Shortcuts, then hand them to the Shortcuts app, which asks
    /// the user to add each one.
    func install() {
        guard !installing else { return }
        installing = true
        problem = ""
        queue.async {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spot-shortcuts-\(getpid())")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var signed: [URL] = []
            for (name, on) in [(Self.onName, true), (Self.offName, false)] {
                let raw = dir.appendingPathComponent("\(name) unsigned.shortcut")
                let out = dir.appendingPathComponent("\(name).shortcut")
                guard let data = try? PropertyListSerialization.data(fromPropertyList: self.workflow(on: on), format: .binary, options: 0),
                      (try? data.write(to: raw)) != nil,
                      self.tool(["sign", "--mode", "anyone", "--input", raw.path, "--output", out.path], limit: 60).status == 0,
                      FileManager.default.fileExists(atPath: out.path) else { continue }
                signed.append(out)
            }
            DispatchQueue.main.async {
                guard signed.count == 2 else {
                    self.installing = false
                    self.problem = "Could not sign the Shortcuts. Signing needs a network connection and an iCloud account."
                    log("signing the Focus Shortcuts failed")
                    return
                }
                NSWorkspace.shared.open(signed[0])
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSWorkspace.shared.open(signed[1]) }
                // Watch for the user adding them.
                for i in 1...30 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 3) {
                        if self.installing { self.refresh() }
                        if i == 30 { self.installing = false }
                    }
                }
            }
        }
    }
}
