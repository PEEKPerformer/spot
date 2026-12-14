// The Spotlight itself: HID++ 2.0 transport over Bluetooth LE, and a semantic layer on top
// that turns packets into clicks, holds and motion.
//
// Facts measured on this unit (046D:B503, firmware MPO 01.01):
//   vendor channel  usage page 0xFF43, 20-byte report 0x11, device index 0xFF
//   controls        0x50 pointer click (native left click)   0xD8 pointer hold (raw XY)
//                   0xD9 next click    0xDA next hold (raw XY)
//                   0xDB back click    0xDC back hold (raw XY)   0xDF pointer double-click
//   native keys     Next types Right Arrow (0x4F), Back types Left Arrow (0x50)
//   raw XY          about 100 reports a second, each axis clamps at +/-127
//   vibration       feature 0x1A00 fn 1 [length high, length low, intensity], length in
//                   milliseconds: 0x00E8 is the usual 232 ms, 60 ms is a tap

import AppKit
import Combine
import IOKit.hid

enum HidError: Error, CustomStringConvertible {
    case notConnected, io, timeout, busy
    case device(UInt8)
    case noFeature(UInt16)

    var description: String {
        switch self {
        case .notConnected: return "Spotlight not connected"
        case .io: return "write failed"
        case .timeout: return "no reply from the Spotlight"
        case .busy: return "a request is already in flight"
        case .device(let c): return "device error \(c)"
        case .noFeature(let f): return String(format: "feature 0x%04x not present", f)
        }
    }
}

final class HidPP {
    static let vendor = 0x046D, product = 0xB503
    /// Tags our requests so replies can be told apart. The command line uses a different
    /// one from the app, because both see every reply on the shared channel.
    static var swId: UInt8 = 0x0B

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var device: IOHIDDevice?
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var features: [UInt16: UInt8] = [:]
    private var waiting: (feat: UInt8, fnSw: UInt8)?
    private var reply: Result<[UInt8], HidError>?

    private(set) var openStatus: IOReturn = kIOReturnSuccess
    /// In place of a device: requests are handed to this, and whatever stands in for the
    /// remote answers through `inject`. See Twin.swift.
    var loop: (([UInt8]) -> Void)?
    var connected: Bool { device != nil || loop != nil }
    var onConnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    /// (feature index, function, payload) for unsolicited HID++ notifications.
    var onEvent: ((UInt8, UInt8, [UInt8]) -> Void)?
    /// Ordinary keyboard / mouse reports from the remote, report id first.
    var onReport: (([UInt8]) -> Void)?
    /// Every report in either direction, as it goes by (true for one sent to the remote).
    /// For writing traces.
    var tap: (([UInt8], Bool) -> Void)?
    /// Feature ids and the index each has on this device, as far as they have been asked for.
    var known: [UInt16: UInt8] { features }

    /// The HID report descriptor, as the system has it. It is the same on every unit.
    var descriptor: [UInt8]? {
        guard let dev = device, let data = IOHIDDeviceGetProperty(dev, kIOHIDReportDescriptorKey as CFString) as? Data else { return nil }
        return [UInt8](data)
    }

    /// Take a report as if the remote had sent it: for playing a trace back.
    func inject(_ report: [UInt8]) { handle(report) }
    /// Set the feature indexes without asking a device: for playing a trace back.
    func learn(_ table: [UInt16: UInt8]) { features = table }

    /// `offline` never looks for the device: for showing the interface without a remote.
    init(offline: Bool = false) {
        guard !offline else { return }
        let match: [String: Any] = [kIOHIDVendorIDKey: Self.vendor, kIOHIDProductIDKey: Self.product]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, dev in
            Unmanaged<HidPP>.fromOpaque(ctx!).takeUnretainedValue().attach(dev)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, dev in
            Unmanaged<HidPP>.fromOpaque(ctx!).takeUnretainedValue().detach(dev)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    private func attach(_ dev: IOHIDDevice) {
        // Shared open: the remote stays a working keyboard and mouse for the system.
        openStatus = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openStatus == kIOReturnSuccess else {
            log(String(format: "cannot open the Spotlight (IOReturn 0x%08x)", UInt32(bitPattern: openStatus)))
            return
        }
        device = dev
        features = [:]
        IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, { ctx, _, _, _, _, report, length in
            let me = Unmanaged<HidPP>.fromOpaque(ctx!).takeUnretainedValue()
            me.handle(Array(UnsafeBufferPointer(start: report, count: length)))
        }, Unmanaged.passUnretained(self).toOpaque())
        DispatchQueue.main.async { self.onConnect?() }
    }

    private func detach(_ dev: IOHIDDevice) {
        guard let d = device, d == dev else { return }
        device = nil
        features = [:]
        DispatchQueue.main.async { self.onDisconnect?() }
    }

    private func handle(_ b: [UInt8]) {
        guard let id = b.first else { return }
        tap?(b, false)
        guard id == 0x11, b.count >= 7 else {
            onReport?(b)
            return
        }
        if let w = waiting {
            if b[2] == w.feat && b[3] == w.fnSw {
                reply = .success(Array(b[4...]))
                return
            }
            if b[2] == 0xFF && b[3] == w.feat && b[4] == w.fnSw {
                reply = .failure(.device(b[5]))
                return
            }
        }
        // Notifications carry software id 0. Anything else answers another program's request.
        if b[2] != 0xFF && b[3] & 0x0F == 0 { onEvent?(b[2], b[3] >> 4, Array(b[4...])) }
    }

    /// Fire a request without waiting for the reply. Safe inside event handlers.
    @discardableResult
    func send(_ feat: UInt8, _ fn: UInt8, _ params: [UInt8] = []) -> Bool {
        guard connected else { return false }
        var msg = [UInt8](repeating: 0, count: 20)
        msg[0] = 0x11
        msg[1] = 0xFF
        msg[2] = feat
        msg[3] = (fn << 4) | Self.swId
        for (i, p) in params.prefix(16).enumerated() { msg[4 + i] = p }
        tap?(msg, true)
        if let loop = loop {
            loop(msg)
            return true
        }
        guard let dev = device else { return false }
        return IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, msg, msg.count) == kIOReturnSuccess
    }

    /// Request and wait for the reply, spinning the run loop meanwhile.
    func call(_ feat: UInt8, _ fn: UInt8, _ params: [UInt8] = [], timeout: TimeInterval = 1.5) throws -> [UInt8] {
        guard connected else { throw HidError.notConnected }
        guard waiting == nil else { throw HidError.busy }
        waiting = (feat, (fn << 4) | Self.swId)
        reply = nil
        defer { waiting = nil }
        guard send(feat, fn, params) else { throw HidError.io }
        let end = Date().addingTimeInterval(timeout)
        while reply == nil && Date() < end { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
        guard let r = reply else { throw HidError.timeout }
        return try r.get()
    }

    func index(of id: UInt16) throws -> UInt8 {
        if let i = features[id] { return i }
        let r = try call(0, 0, [UInt8(id >> 8), UInt8(id & 0xFF)])
        guard r[0] != 0 else { throw HidError.noFeature(id) }
        features[id] = r[0]
        return r[0]
    }

    func feature(_ id: UInt16, _ fn: UInt8, _ params: [UInt8] = []) throws -> [UInt8] {
        try call(try index(of: id), fn, params)
    }

    func waitForDevice(_ timeout: TimeInterval = 3) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while device == nil && Date() < end { CFRunLoopRunInMode(.defaultMode, 0.05, true) }
        return device != nil
    }
}

enum Feature {
    static let featureSet: UInt16 = 0x0001
    static let name: UInt16 = 0x0005
    static let firmware: UInt16 = 0x0003
    static let battery: UInt16 = 0x1000
    static let presenter: UInt16 = 0x1A00
    static let reprog: UInt16 = 0x1B04
}

enum Control {
    static let pointerHold: UInt16 = 0xD8, nextClick: UInt16 = 0xD9, nextHold: UInt16 = 0xDA
    static let backClick: UInt16 = 0xDB, backHold: UInt16 = 0xDC, pointerDouble: UInt16 = 0xDF
}

// MARK: - Semantic layer

enum RemoteButton: String { case next, back, pointer }

/// A vibration pattern: each entry is a pulse length code (0 is about a quarter second,
/// every step adds roughly another quarter).
struct Buzz {
    var pulses: [UInt8]
    /// Pulse lengths in milliseconds, for patterns that need to be gentler or finer than
    /// the length codes allow. When set, these are played softly in place of `pulses`.
    var millis: [Int]?
    static let tick = Buzz(pulses: [0])
    static let double = Buzz(pulses: [0, 0])
    static let triple = Buzz(pulses: [0, 0, 0])
    static let long = Buzz(pulses: [3])
    static let longDouble = Buzz(pulses: [3, 3])
    static let longTriple = Buzz(pulses: [3, 3, 3])

    static let ten = 420, five = 180, one = 60          // milliseconds

    /// A number of minutes, to be read with the hand, as soft taps in the manner of Roman
    /// numerals: a long tap for each ten, a medium one for five, a short one for each minute.
    /// Above ten minutes it is rounded to the nearest five, so there are never many taps:
    /// 40 is four long, 25 is two long and a medium, 8 is a medium and three short.
    static func minutes(_ seconds: Double) -> Buzz {
        var m = max(1, Int((seconds / 60).rounded()))
        if m > 10 { m = Int((Double(m) / 5).rounded()) * 5 }
        let taps = [Int](repeating: ten, count: m / 10) + [Int](repeating: five, count: m % 10 / 5) + [Int](repeating: one, count: m % 5)
        return Buzz(pulses: [], millis: taps)
    }

    /// Time is up, said softly: one drawn-out tap.
    static let over = Buzz(pulses: [], millis: [900])

    /// Behind pace, said softly: two quick taps.
    static let behind = Buzz(pulses: [], millis: [one, one])
}

final class Remote: ObservableObject {
    let hid: HidPP
    @Published var connected = false
    @Published var battery: Int?
    @Published var charging = false
    @Published var firmware = ""
    @Published var needsPermission = false

    /// Each thing the reports were taken to mean, in words: "click next", "hold pointer down",
    /// "motion back -12 3", "double". Traces keep these beside the bytes they came from.
    var onDecoded: ((String) -> Void)?

    /// Whether Spot should be handling the buttons. Applied whenever the remote connects.
    @Published private(set) var owned = false
    /// Next and Back are routed to software (so Spot types the keys) instead of typing arrows themselves.
    var navDiverted = false
    var strength: UInt8 = 128
    /// Strength of the soft taps of a time check.
    var softStrength: UInt8 = 60

    var onClick: ((RemoteButton) -> Void)?
    var onHold: ((RemoteButton, Bool) -> Void)?
    var onDouble: (() -> Void)?
    var onMotion: ((RemoteButton, Int, Int) -> Void)?

    private var reprogIdx: UInt8?, batteryIdx: UInt8?, presenterIdx: UInt8?
    private var pressed = Set<UInt16>()
    private var keys = Set<UInt8>()
    private var held: RemoteButton?
    private var attempts = 0
    private var lastAttempt = Date.distantPast

    init(offline: Bool = false) {
        hid = HidPP(offline: offline)
        hid.onConnect = { [unowned self] in self.connect() }
        hid.onDisconnect = { [unowned self] in
            log("Spotlight disconnected")
            self.connected = false
            self.attempts = 0
            // The feature numbers are fixed by the firmware, so keep them: a button press
            // that wakes the remote can then be understood before setup has run again.
            self.release()
        }
        hid.onEvent = { [unowned self] feat, fn, data in self.event(feat, fn, data) }
        hid.onReport = { [unowned self] bytes in self.report(bytes) }
        // The remote drops its Bluetooth link after about five idle minutes. A ping a
        // minute while Spot is in control keeps the link in use.
        let ping = Timer(timeInterval: 45, repeats: true) { [weak self] _ in
            guard let self = self, self.owned, self.connected else { return }
            self.hid.send(0, 1, [0, 0, 0x5A])
        }
        RunLoop.main.add(ping, forMode: .common)
        if hid.connected { DispatchQueue.main.async { self.connect() } }
    }

    /// A remote that talks to the twin in place of a device, and is set up as on connecting.
    convenience init(twin: Twin) {
        self.init(offline: true)
        hid.loop = { [unowned twin] request in twin.take(request) }
        twin.send = { [unowned self] report in self.hid.inject(report) }
        connect()
    }

    /// The remote drops its link after a few idle minutes. macOS then shows the device again
    /// while it is still asleep, and it answers nothing until a button is pressed. So setup
    /// is retried a few times on a timer, and again the moment any report arrives.
    private func connect() {
        guard !connected, hid.connected, Date().timeIntervalSince(lastAttempt) > 1 else { return }
        lastAttempt = Date()
        do {
            reprogIdx = try hid.index(of: Feature.reprog)
            batteryIdx = try? hid.index(of: Feature.battery)
            presenterIdx = try? hid.index(of: Feature.presenter)
            connected = true
            needsPermission = false
            attempts = 0
            readBattery()
            readFirmware()
            log("Spotlight connected, battery \(battery.map { "\($0)%" } ?? "unknown")")
            if owned { apply() }
        } catch {
            attempts += 1
            if attempts == 1 {
                log(String(format: "Spotlight is asleep or not answering (%@, %.0f ms); waiting for a button press",
                           "\(error)", Date().timeIntervalSince(lastAttempt) * 1000))
            }
            if attempts <= 6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.connect() }
            }
        }
    }

    /// Any traffic from the remote means it is awake: finish setting it up.
    private func wake() {
        guard !connected else { return }
        DispatchQueue.main.async { [weak self] in self?.connect() }
    }

    /// Forget anything that was held when the link dropped, so nothing stays stuck on.
    private func release() {
        if let h = held { onHold?(h, false) }
        held = nil
        pressed = []
        keys = []
    }

    /// The index of a feature, asked for again if the remote gave no answer about it when
    /// it connected. One lost answer then would otherwise cost the vibration, or the battery
    /// level, for as long as the link lasts.
    private func index(_ stored: inout UInt8?, _ id: UInt16) -> UInt8? {
        if stored == nil, connected { stored = try? hid.index(of: id) }
        return stored
    }

    func readBattery() {
        guard let idx = index(&batteryIdx, Feature.battery), let r = try? hid.call(idx, 0) else { return }
        battery = Int(r[0])
        charging = (1...4).contains(r[2])
    }

    private func readFirmware() {
        guard let n = try? hid.feature(Feature.firmware, 0)[0] else { return }
        for e in 0..<n {
            guard let r = try? hid.feature(Feature.firmware, 1, [e]), r[0] & 0x0F == 0 else { continue }
            let name = String(bytes: r[1...3], encoding: .ascii) ?? ""
            firmware = String(format: "%@ %02x.%02x build %02x%02x", name, r[4], r[5], r[6], r[7])
        }
    }

    // MARK: ownership

    /// Take or give back the buttons. Giving back leaves the remote as a plain keyboard and mouse.
    func setOwned(_ own: Bool) {
        guard own != owned else { return }
        owned = own
        if !own { release() }
        apply()
    }

    /// Write the routing for every control. Flag bits: 0x01 divert, 0x10 raw XY, each with a
    /// "valid" partner one bit higher that tells the firmware to accept the change.
    func apply() {
        guard connected, let reprog = reprogIdx else { return }
        let hold: UInt8 = owned ? 0x33 : 0x22
        let nav: UInt8 = owned && navDiverted ? 0x03 : 0x02
        let table: [(UInt16, UInt8)] = [
            (Control.pointerHold, hold), (Control.nextHold, hold), (Control.backHold, hold),
            (Control.pointerDouble, owned ? 0x03 : 0x02), (Control.nextClick, nav), (Control.backClick, nav),
        ]
        var failed = 0
        for (cid, flags) in table where (try? hid.call(reprog, 3, [0, UInt8(cid), flags, 0, 0])) == nil { failed += 1 }
        log("remote \(owned ? "taken over" : "released")\(failed > 0 ? " (\(failed) controls failed)" : "")")
    }

    /// Something else may have rewritten the routing (a reconnect, Options+ coming back).
    func verify() {
        guard owned, connected, let reprog = reprogIdx,
              let r = try? hid.call(reprog, 2, [0, UInt8(Control.pointerHold)]) else { return }
        if r[2] & 0x11 != 0x11 {
            log("remote routing was changed underneath us, reapplying")
            apply()
        }
    }

    // MARK: input

    private func event(_ feat: UInt8, _ fn: UInt8, _ data: [UInt8]) {
        wake()
        if feat == reprogIdx && fn == 0 {
            var now = Set<UInt16>()
            for i in stride(from: 0, to: 8, by: 2) {
                let cid = UInt16(data[i]) << 8 | UInt16(data[i + 1])
                if cid != 0 { now.insert(cid) }
            }
            let down = now.subtracting(pressed), up = pressed.subtracting(now)
            pressed = now
            guard owned else { return }
            for cid in up { change(cid, false) }
            for cid in down { change(cid, true) }
        } else if feat == reprogIdx && fn == 1 {
            guard owned, let h = held else { return }
            let dx = Int(Int16(bitPattern: UInt16(data[0]) << 8 | UInt16(data[1])))
            let dy = Int(Int16(bitPattern: UInt16(data[2]) << 8 | UInt16(data[3])))
            onDecoded?("motion \(h.rawValue) \(dx) \(dy)")
            onMotion?(h, dx, dy)
        } else if feat == batteryIdx && fn == 0 {
            battery = Int(data[0])
            charging = (1...4).contains(data[2])
        }
    }

    private func change(_ cid: UInt16, _ down: Bool) {
        switch cid {
        case Control.pointerHold: hold(.pointer, down)
        case Control.nextHold: hold(.next, down)
        case Control.backHold: hold(.back, down)
        case Control.nextClick: if down { onDecoded?("click next"); onClick?(.next) }
        case Control.backClick: if down { onDecoded?("click back"); onClick?(.back) }
        case Control.pointerDouble: if down { onDecoded?("double"); onDouble?() }
        default: break
        }
    }

    private func hold(_ b: RemoteButton, _ down: Bool) {
        if down { held = b } else if held == b { held = nil }
        onDecoded?("hold \(b.rawValue) \(down ? "down" : "up")")
        onHold?(b, down)
    }

    /// Next and Back in their built-in mode arrive as ordinary key reports: [1, modifiers, keys...].
    private func report(_ b: [UInt8]) {
        wake()
        guard b.count >= 3, b[0] == 0x01 else { return }
        let now = Set(b[2...].filter { $0 != 0 })
        let fresh = now.subtracting(keys)
        keys = now
        guard owned, !navDiverted else { return }
        if fresh.contains(0x4F) { onDecoded?("click next"); onClick?(.next) }
        if fresh.contains(0x50) { onDecoded?("click back"); onClick?(.back) }
    }

    // MARK: traces

    /// Ask the remote the questions Spot asks when it connects, and more that describe it (its
    /// whole list of features, its name, how many controls it has and what each is), so that
    /// the answers land in a trace. Nothing is asked that could name the unit or its owner.
    func describeItself() {
        guard hid.connected else { return }
        for id in [Feature.featureSet, Feature.firmware, Feature.name, Feature.battery, Feature.presenter, Feature.reprog] {
            _ = try? hid.call(0, 0, [UInt8(id >> 8), UInt8(id & 0xFF)])
        }
        // One it does not have, to record how it says so.
        _ = try? hid.call(0, 0, [0x22, 0x01])
        _ = try? hid.call(0, 1, [0, 0, 0x5A])
        readBattery()
        readFirmware()
        if let set = try? hid.index(of: Feature.featureSet), let count = try? hid.call(set, 0)[0] {
            for i in 0...count { _ = try? hid.call(set, 1, [i]) }
        }
        if let name = try? hid.index(of: Feature.name), let length = try? hid.call(name, 0)[0] {
            for at in stride(from: 0, to: Int(length), by: 16) { _ = try? hid.call(name, 1, [UInt8(at)]) }
            _ = try? hid.call(name, 2)
        }
        guard let reprog = reprogIdx, let count = try? hid.call(reprog, 0)[0] else { return }
        for i in 0..<count { _ = try? hid.call(reprog, 1, [i]) }
        for cid in [0x50, Control.pointerHold, Control.pointerDouble, Control.nextClick, Control.nextHold, Control.backClick, Control.backHold] {
            _ = try? hid.call(reprog, 2, [0, UInt8(cid)])
        }
        // A control it does not have, to record what an error looks like.
        _ = try? hid.call(reprog, 2, [0, 0x01])
    }

    /// Play a trace back through the decoder, with no remote. Returns what the trace says
    /// Spot made of the reports when it was captured, and what it makes of them now.
    static func replay(_ text: String) -> (expected: [String], got: [String]) {
        let trace = Trace.parse(text)
        let remote = Remote(offline: true)
        remote.hid.learn(trace.features)
        remote.reprogIdx = trace.features[Feature.reprog]
        remote.batteryIdx = trace.features[Feature.battery]
        remote.owned = trace.header["owned"] == "yes"
        remote.navDiverted = trace.header["next and back"] == "sent to software"
        var got: [String] = []
        remote.onDecoded = { got.append($0) }
        var expected: [String] = []
        for line in trace.lines {
            switch line.kind {
            case .fromRemote: remote.hid.inject(line.bytes)
            case .decoded: expected.append(line.text)
            case .note:
                if line.text == "owned: yes" { remote.owned = true }
                if line.text == "owned: no" { remote.owned = false; remote.release() }
            case .toRemote: break
            }
        }
        return (expected, got)
    }

    /// Feed a button event in from the command line, for testing without the hardware.
    func simulate(_ what: String, _ args: [Int] = []) {
        switch what {
        case "next": onClick?(.next)
        case "back": onClick?(.back)
        case "double": onDouble?()
        case "pointer.down": held = .pointer; onHold?(.pointer, true)
        case "pointer.up": held = nil; onHold?(.pointer, false)
        case "next.down": held = .next; onHold?(.next, true)
        case "next.up": held = nil; onHold?(.next, false)
        case "next.move": if args.count == 2 { onMotion?(.next, args[0], args[1]) }
        case "back.move": if args.count == 2 { onMotion?(.back, args[0], args[1]) }
        case "back.down": held = .back; onHold?(.back, true)
        case "back.up": held = nil; onHold?(.back, false)
        case "move": if let h = held, args.count == 2 { onMotion?(h, args[0], args[1]) }
        default: log("unknown simulated event \(what)")
        }
    }

    // MARK: output

    func buzz(_ pattern: Buzz) {
        guard let idx = index(&presenterIdx, Feature.presenter) else { return }
        var t = 0.0
        if let taps = pattern.millis {
            // The two bytes before the strength are the pulse length in milliseconds (the
            // usual 0x00E8 is 232 ms). Short values give a tap in place of a buzz.
            for ms in taps {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                    guard let self = self else { return }
                    self.hid.send(idx, 1, [UInt8(min(ms, 2800) >> 8), UInt8(min(ms, 2800) & 0xFF), self.softStrength])
                }
                t += Double(ms) / 1000 + 0.19
            }
            return
        }
        for length in pattern.pulses {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                guard let self = self else { return }
                self.hid.send(idx, 1, [min(length, 10), 0xE8, self.strength])
            }
            t += 0.24 + 0.26 * Double(length) + 0.22
        }
    }
}

// MARK: - System cursor

// A background process may only hide the cursor after setting this connection property.
// Without it CGDisplayHideCursor works solely while the caller is the frontmost app.
@_silgen_name("_CGSDefaultConnection") func CGSDefaultConnection() -> Int32
@_silgen_name("CGSSetConnectionProperty") @discardableResult
func CGSSetConnectionProperty(_ cid: Int32, _ target: Int32, _ key: CFString, _ value: CFTypeRef) -> Int32
@_silgen_name("CGCursorIsVisible") func CGCursorIsVisibleRaw() -> Int32

final class CursorHider {
    private(set) var hidden = false
    private var depth = 0

    init() {
        let c = CGSDefaultConnection()
        CGSSetConnectionProperty(c, c, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    func set(_ hide: Bool) {
        hidden = hide
        if hide {
            push()
        } else {
            while depth > 0 {
                CGDisplayShowCursor(CGMainDisplayID())
                depth -= 1
            }
        }
    }

    /// Hide again if something (a display change, another app) brought the cursor back.
    func reassert() {
        if hidden && CGCursorIsVisibleRaw() != 0 { push() }
    }

    private func push() {
        CGDisplayHideCursor(CGMainDisplayID())
        depth += 1
    }
}

// MARK: - Logi Options+

/// Options+ has no way to ignore one device, so taking the remote means stopping its agent.
/// Its mouse and keyboard customisations pause until it is started again.
enum OptionsPlus {
    static let job = "com.logi.cp-dev-mgr"
    static let plist = "/Library/LaunchAgents/com.logi.optionsplus.plist"
    private static let marker = cacheDir.appendingPathComponent("\(appLabel).stopped-options")

    static var installed: Bool { FileManager.default.fileExists(atPath: plist) }
    /// Whether the agent process exists. This looks at the process table instead of asking
    /// launchctl, because waiting on a child process spins the run loop, and this is read
    /// from inside SwiftUI view updates, where that crashes.
    static var running: Bool {
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count))
        guard n > 0 else { return false }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(Int(n)) where pid > 0 {
            if proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).hasSuffix("/logioptionsplus_agent") { return true }
        }
        return false
    }
    /// True when Spot stopped the agent and still owes it a restart.
    static var stoppedByUs: Bool { FileManager.default.fileExists(atPath: marker.path) }

    @discardableResult
    static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Stops the agent and calls back once it has really gone. On its way out Options+
    /// resets the remote's routing, so anything written before then would be undone.
    static func stop(then done: @escaping () -> Void) {
        guard installed, running else { done(); return }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
        stoppedAt = Date()
        launchctl(["bootout", "gui/\(getuid())/\(job)"])
        log("stopping Logi Options+")
        var tries = 0
        func poll() {
            tries += 1
            if !running || tries > 32 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: done)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: poll)
            }
        }
        poll()
    }

    /// Whether launchd has the agent's job. Asks launchctl, so never call it from a view.
    static var loaded: Bool { launchctl(["print", "gui/\(getuid())/\(job)"]) == 0 }
    private static var stoppedAt = Date.distantPast

    static func restore() {
        guard stoppedByUs else { return }
        try? FileManager.default.removeItem(at: marker)
        guard installed else { return }
        // Just after a stop the old agent may still be on its way out, and launchd refuses
        // to load the job again until it has gone. Keep trying for a few seconds.
        let fresh = Date().timeIntervalSince(stoppedAt) < 10
        for _ in 0..<(fresh ? 10 : 1) {
            if launchctl(["bootstrap", "gui/\(getuid())", plist]) == 0 {
                log("restarted Logi Options+")
                return
            }
            if fresh { usleep(400_000) }
        }
        log(loaded ? "Logi Options+ was already running" : "could not restart Logi Options+")
    }
}
