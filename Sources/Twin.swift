// The twin: a stand-in for the remote, made from the traces of a real one.
//
// It answers a request with what the remote was recorded answering, keeps the routing of the
// buttons it is given, and plays a recorded press back as the reports the remote sent. It
// knows nothing that is not in the traces. A request the remote was never recorded answering
// gets no answer, and a press is refused when the buttons are not routed as they were when
// it was recorded. So code that works against the twin has only been shown what was measured.
//
// Two things are worked out instead of looked up, and the tests hold both against every
// recorded exchange: the routing of a control (function 3 of ReprogControlsV4 writes it,
// function 2 reads it back), and a vibration, which the remote accepts with an empty answer
// at every length that was tried.
//
// Foundation only, so the tests can build it.

import Foundation

final class Twin {
    struct Unrecorded: Error, CustomStringConvertible {
        let description: String
    }

    /// Where the twin sends its reports: the answers to requests, and what a press produces.
    var send: (([UInt8]) -> Void)?

    /// Requests the twin is to let pass unheard, as when the remote's answer is lost.
    var deaf: (([UInt8]) -> Bool)?

    /// Feature id to index, as on the unit that was recorded.
    private(set) var features: [UInt16: UInt8] = [:]
    /// How each control is routed, as function 2 reads it back: 0x01 sent to software, 0x10
    /// with raw motion.
    private(set) var routing: [UInt16: UInt8] = [:]
    /// Every vibration asked for: its length in milliseconds and its strength.
    private(set) var vibrations: [(ms: Int, strength: UInt8)] = []
    /// Requests the remote was never recorded answering. They got no answer here either.
    private(set) var unanswered: [[UInt8]] = []
    /// The traces by file name, without the extension.
    private(set) var traces: [String: String] = [:]

    /// A request without its software id, to the answer recorded for it.
    private var recorded: [[UInt8]: [UInt8]] = [:]
    /// The controls whose routing was recorded being written.
    private var routable = Set<UInt16>()

    convenience init(folder: URL) {
        var texts: [String: String] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".txt") {
            texts[String(name.dropLast(4))] = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
        }
        self.init(traces: texts)
    }

    init(traces: [String: String]) {
        self.traces = traces
        for name in traces.keys.sorted() {
            let trace = Trace.parse(traces[name] ?? "")
            features.merge(trace.features) { old, _ in old }
            var asked: [[UInt8]] = []
            for line in trace.lines where line.bytes.count == 20 && line.bytes[0] == 0x11 {
                let b = line.bytes
                if line.kind == .toRemote {
                    asked.append(b)
                    if b[2] == trace.features[0x1B04], b[3] >> 4 == 3 { routable.insert(UInt16(b[4]) << 8 | UInt16(b[5])) }
                } else if line.kind == .fromRemote, let at = asked.firstIndex(where: { Self.answers($0, b) }) {
                    // The first answer recorded for a request stands.
                    let key = Self.key(asked.remove(at: at))
                    if recorded[key] == nil { recorded[key] = b }
                }
            }
        }
    }

    var isEmpty: Bool { recorded.isEmpty }

    /// Whether `reply` is the remote's answer to `request`: the same feature and function
    /// byte, or an error that names them.
    private static func answers(_ request: [UInt8], _ reply: [UInt8]) -> Bool {
        (reply[2] == request[2] && reply[3] == request[3]) || (reply[2] == 0xFF && reply[3] == request[2] && reply[4] == request[3])
    }

    private static func key(_ request: [UInt8]) -> [UInt8] {
        [request[2], request[3] >> 4] + request[4...]
    }

    // MARK: requests

    /// Take a request as the remote would, and send what the remote would answer.
    func take(_ q: [UInt8]) {
        guard q.count == 20, q[0] == 0x11, deaf?(q) != true else { return }
        let fn = q[3] >> 4, control = UInt16(q[4]) << 8 | UInt16(q[5])
        var answer: [UInt8]?
        if q[2] == features[0x1B04], fn == 3, routable.contains(control) {
            // Bit 1 says that bit 0 is to be changed, and bit 5 that bit 4 is.
            var flags = routing[control] ?? 0
            if q[6] & 0x02 != 0 { flags = flags & ~0x01 | q[6] & 0x01 }
            if q[6] & 0x20 != 0 { flags = flags & ~0x10 | q[6] & 0x10 }
            routing[control] = flags
            answer = Array(q[..<4]) + [UInt8](repeating: 0, count: 16)
        } else if q[2] == features[0x1B04], fn == 2, routable.contains(control) {
            answer = Array(q[..<6]) + [routing[control] ?? 0] + [UInt8](repeating: 0, count: 13)
        } else if q[2] == features[0x1A00], fn == 1 {
            vibrations.append((Int(q[4]) << 8 | Int(q[5]), q[6]))
            answer = Array(q[..<4]) + [UInt8](repeating: 0, count: 16)
        } else if var known = recorded[Self.key(q)] {
            // The answer goes to whoever asked.
            let at = known[2] == 0xFF ? 4 : 3
            known[at] = known[at] & 0xF0 | q[3] & 0x0F
            answer = known
        }
        guard let a = answer else {
            unanswered.append(q)
            return
        }
        send?(a)
    }

    /// The routing is lost when the link drops, and Logi Options+ rewrites it as it exits.
    func forgetRouting() { routing = [:] }

    // MARK: presses

    /// The routing a trace was recorded under, from its header.
    private static func routing(of header: [String: String]) -> [UInt16: UInt8] {
        let owned = header["owned"] == "yes", nav = header["next and back"] == "sent to software"
        return [0xD8: owned ? 0x11 : 0, 0xDA: owned ? 0x11 : 0, 0xDC: owned ? 0x11 : 0, 0xDF: owned ? 0x01 : 0,
                0xD9: nav ? 0x01 : 0, 0xDB: nav ? 0x01 : 0]
    }

    /// Do what the person did in a trace: send every report the remote sent of its own
    /// accord. Returns what Spot made of them when they were recorded. Refused when the
    /// buttons are routed otherwise than they were then, because what the remote sends for a
    /// press depends on the routing, and nothing else was measured.
    @discardableResult
    func play(_ name: String) throws -> [String] {
        guard let text = traces[name] else { throw Unrecorded(description: "there is no trace called \(name)") }
        let trace = Trace.parse(text)
        for (control, flags) in Self.routing(of: trace.header) where (routing[control] ?? 0) != flags {
            throw Unrecorded(description: String(format: "%@ was recorded with control %02x routed otherwise", name, control))
        }
        var events: [String] = []
        for line in trace.lines {
            switch line.kind {
            case .fromRemote:
                let b = line.bytes
                // An answer to a request is not something the remote did of its own accord.
                if b.count >= 5, b[0] == 0x11, (b[2] == 0xFF ? b[4] : b[3]) & 0x0F != 0 { continue }
                send?(b)
            case .decoded: events.append(line.text)
            case .toRemote, .note: break
            }
        }
        return events
    }

    // MARK: the twin against the record

    /// Put every recorded request to a fresh twin, in the order the files were recorded, and
    /// list each answer that differs from the one the remote gave.
    static func disagreements(in traces: [String: String]) -> [String] {
        let twin = Twin(traces: traces)
        var said: [UInt8]?
        twin.send = { said = $0 }
        var found: [String] = []
        for name in traces.keys.sorted() {
            var asked: [(request: [UInt8], answer: [UInt8]?)] = []
            for line in Trace.parse(traces[name] ?? "").lines where line.bytes.count == 20 && line.bytes[0] == 0x11 {
                if line.kind == .toRemote {
                    said = nil
                    twin.take(line.bytes)
                    asked.append((line.bytes, said))
                } else if line.kind == .fromRemote, let at = asked.firstIndex(where: { answers($0.request, line.bytes) }) {
                    let pair = asked.remove(at: at)
                    if pair.answer != line.bytes {
                        let hex = { (b: [UInt8]?) in b.map { $0.map { String(format: "%02x", $0) }.joined(separator: " ") } ?? "nothing" }
                        found.append("\(name) at \(line.t): the remote said \(hex(line.bytes)), the twin \(hex(pair.answer))")
                    }
                }
            }
        }
        return found
    }
}
