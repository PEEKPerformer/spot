// Traces: what the remote and Spot said to each other, written down as text.
//
// A trace is for people who want to work on the protocol without the remote in their hand,
// and for the tests, which play traces back through Spot's decoder. PROTOCOL.md describes
// the format. In short, after a header of "# " lines, every line is
//
//     seconds  direction  payload
//
// where the direction is "<" for a report from the remote, ">" for one sent to it, "*" for a
// note (what the person was asked to do, or a change of state), and "=" for what Spot made
// of the reports just before it. Reports are hex bytes, followed by "#" and a reading of
// them that is there for the eye only.
//
// Foundation only, so the tests can build it.

import Foundation

struct TraceLine: Equatable {
    enum Kind: String { case fromRemote = "<", toRemote = ">", note = "*", decoded = "=" }
    var t: Double
    var kind: Kind
    var bytes: [UInt8] = []
    var text = ""
}

enum Trace {
    /// Names for the feature ids Spot uses, as Logitech's HID++ 2.0 documents call them.
    static let featureNames: [UInt16: String] = [0x0000: "Root", 0x0003: "DeviceFwVersion", 0x1000: "BatteryStatus",
                                                 0x1A00: "PresenterControl", 0x1B04: "ReprogControlsV4"]
    static let controlNames: [UInt16: String] = [0x50: "pointer click", 0xD8: "pointer hold", 0xD9: "next click", 0xDA: "next hold",
                                                 0xDB: "back click", 0xDC: "back hold", 0xDF: "pointer double-click"]

    // MARK: reading

    /// The header's "features" line (feature id to its index on this device), the other
    /// header fields, and the lines.
    static func parse(_ text: String) -> (features: [UInt16: UInt8], header: [String: String], lines: [TraceLine]) {
        var features: [UInt16: UInt8] = [:], header: [String: String] = [:], lines: [TraceLine] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
                guard let colon = body.firstIndex(of: ":") else { continue }
                let key = String(body[..<colon]), value = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                header[key] = value
                if key == "features" {
                    for pair in value.split(separator: " ") {
                        let p = pair.split(separator: "=")
                        if p.count == 2, let id = UInt16(p[0], radix: 16), let idx = UInt8(p[1], radix: 16) { features[id] = idx }
                    }
                }
                continue
            }
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2, let t = Double(parts[0]), let kind = TraceLine.Kind(rawValue: String(parts[1])) else { continue }
            let rest = parts.count > 2 ? String(parts[2]) : ""
            switch kind {
            case .note, .decoded:
                lines.append(TraceLine(t: t, kind: kind, text: rest.trimmingCharacters(in: .whitespaces)))
            case .fromRemote, .toRemote:
                let hex = rest.components(separatedBy: "#")[0]
                lines.append(TraceLine(t: t, kind: kind, bytes: hex.split(separator: " ").compactMap { UInt8($0, radix: 16) }))
            }
        }
        return (features, header, lines)
    }

    // MARK: writing

    static func format(_ l: TraceLine, features: [UInt16: UInt8]) -> String {
        let head = String(format: "%9.3f  %@  ", l.t, l.kind.rawValue)
        switch l.kind {
        case .note, .decoded: return head + l.text
        case .fromRemote, .toRemote:
            let hex = l.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            return head + hex.padding(toLength: 60, withPad: " ", startingAt: 0) + " # " + describe(l.bytes, outgoing: l.kind == .toRemote, features: features)
        }
    }

    /// The reply to DeviceFwVersion's first function carries the unit's own id, which is as
    /// good as a serial number. A trace is for publishing, so that part is blanked.
    static func masked(_ b: [UInt8], outgoing: Bool, features: [UInt16: UInt8]) -> [UInt8] {
        guard !outgoing, b.count > 5, b[0] == 0x11, let fw = features[0x0003], b[2] == fw, b[3] >> 4 == 0, b[3] & 0x0F != 0 else { return b }
        return Array(b[..<5]) + [UInt8](repeating: 0, count: b.count - 5)
    }

    /// What a report says, in words. Good enough to read a trace by; the bytes are the record.
    static func describe(_ b: [UInt8], outgoing: Bool, features: [UInt16: UInt8]) -> String {
        guard let id = b.first else { return "empty" }
        if id == 0x01, b.count >= 3 {
            let keys = b[2...].filter { $0 != 0 }.map { $0 == 0x4F ? "Right Arrow" : $0 == 0x50 ? "Left Arrow" : String(format: "key %02x", $0) }
            return keys.isEmpty ? "keyboard: all keys up" : "keyboard: " + keys.joined(separator: ", ")
        }
        guard id == 0x11, b.count >= 7 else { return String(format: "report %02x, not HID++", id) }
        if b[2] == 0xFF { return String(format: "error %d for feature index %02x, function %d", b.count > 5 ? b[5] : 0, b[3], b[4] >> 4) }
        let fn = b[3] >> 4, sw = b[3] & 0x0F, p = Array(b[4...])
        let feature = b[2] == 0 ? UInt16(0) : features.first { $0.value == b[2] }?.key
        func cid(_ at: Int) -> UInt16 { UInt16(p[at]) << 8 | UInt16(p[at + 1]) }
        func control(_ c: UInt16) -> String { String(format: "%02x", c) + (controlNames[c].map { " (\($0))" } ?? "") }
        func routing(_ flags: UInt8) -> String {
            var words: [String] = []
            if flags & 0x01 != 0 { words.append("sent to software") }
            if flags & 0x10 != 0 { words.append("with raw motion") }
            return words.isEmpty ? "left to the remote" : words.joined(separator: ", ")
        }
        switch (feature, fn) {
        case (0x0000?, 0):
            return outgoing ? String(format: "which index has feature %04x?", cid(0)) : String(format: "index %02x", p[0])
        case (0x0000?, 1):
            return outgoing ? "ping" : "ping answered"
        case (0x1B04?, 0) where sw == 0 && !outgoing:
            let down = stride(from: 0, to: 8, by: 2).map { cid($0) }.filter { $0 != 0 }
            return down.isEmpty ? "controls: all up" : "controls down: " + down.map(control).joined(separator: ", ")
        case (0x1B04?, 1) where sw == 0 && !outgoing:
            return "motion dx \(Int16(bitPattern: cid(0))) dy \(Int16(bitPattern: cid(2)))"
        case (0x1B04?, 0):
            return outgoing ? "how many controls?" : "\(p[0]) controls"
        case (0x1B04?, 1):
            return outgoing ? "describe control number \(p[0])" : "control \(control(cid(0))), task \(String(format: "%02x", cid(2))), abilities \(String(format: "%02x", p[4]))"
        case (0x1B04?, 2):
            return outgoing ? "how is control \(control(cid(0))) routed?" : "control \(control(cid(0))): \(routing(p[2]))"
        case (0x1B04?, 3):
            return (outgoing ? "route control " : "routed control ") + control(cid(0)) + String(format: ", flags %02x: ", p[2]) + routing(p[2])
        case (0x1A00?, 1):
            return outgoing ? "vibrate \(Int(cid(0))) ms at strength \(p[2]) of 255" : "vibration accepted"
        case (0x1000?, 0):
            return outgoing ? "battery?" : "battery \(p[0])%, status \(p[2])"
        case (0x0003?, 0):
            return outgoing ? "how many firmware parts?" : "\(p[0]) firmware parts (the unit's id is blanked)"
        case (0x0003?, 1):
            guard !outgoing else { return "firmware part \(p[0])?" }
            let name = String(bytes: p[1...3], encoding: .ascii) ?? "?"
            return String(format: "firmware %@ %02x.%02x build %02x%02x", name, p[4], p[5], p[6], p[7])
        default:
            let name = feature.map { String(format: "feature %04x", $0) + (featureNames[$0].map { " (\($0))" } ?? "") } ?? String(format: "feature index %02x", b[2])
            return "\(name), function \(fn)" + (sw == 0 && !outgoing ? ", unasked" : "")
        }
    }
}

/// Writes a trace file as things happen.
final class TraceRecorder {
    private var handle: FileHandle?
    private var began = Date()
    private var features: [UInt16: UInt8] = [:]
    private(set) var path = ""
    var recording: Bool { handle != nil }

    func start(_ url: URL, title: String, header: [(String, String)], features: [UInt16: UInt8]) {
        stop()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        path = url.path
        began = Date()
        self.features = features
        let table = features.sorted { $0.key < $1.key }.map { String(format: "%04x=%02x", $0.key, $0.value) }.joined(separator: " ")
        var lines = ["# Spot trace 1", "# what: \(title)"]
        lines += header.map { "# \($0.0): \($0.1)" }
        lines += ["# features: \(table)",
                  "# lines: seconds, then < from the remote, > to the remote, * a note, = what Spot made of it",
                  ""]
        write(lines.joined(separator: "\n"))
    }

    private func write(_ s: String) { handle?.write((s + "\n").data(using: .utf8)!) }
    private var now: Double { Date().timeIntervalSince(began) }

    func report(_ bytes: [UInt8], outgoing: Bool) {
        guard recording else { return }
        let safe = Trace.masked(bytes, outgoing: outgoing, features: features)
        write(Trace.format(TraceLine(t: now, kind: outgoing ? .toRemote : .fromRemote, bytes: safe), features: features))
    }

    func note(_ text: String) { if recording { write(Trace.format(TraceLine(t: now, kind: .note, text: text), features: features)) } }
    func decoded(_ text: String) { if recording { write(Trace.format(TraceLine(t: now, kind: .decoded, text: text), features: features)) } }

    func stop() {
        try? handle?.close()
        handle = nil
    }
}
