// Taking the long silences out of a recording before Whisper hears it, and putting every
// word back at its true time afterwards.
//
// Whisper invents words in a long silence ("Thank you.") and smears real words across it.
// whisper.cpp can skip silence itself (--vad), but the word times it then reports count
// only the audio it kept: over a 70-minute practice run with its pauses, words came out
// seven minutes early by the end of the talk, and landed on the wrong slides. So Spot
// cuts the silences itself and keeps the bookkeeping.
//
// Foundation only, so the tests can build it.

import Foundation

/// Where each kept stretch of the original audio sits in the squeezed audio. Seconds.
struct TimeMap: Equatable {
    struct Piece: Equatable {
        var squeezed: Double
        var original: Double
        var length: Double
    }
    var pieces: [Piece]

    /// The time in the original recording of a time in the squeezed one.
    func original(_ t: Double) -> Double {
        guard let first = pieces.first, let last = pieces.last else { return t }
        if t <= first.squeezed { return first.original }
        // The last piece that starts at or before t.
        var lo = 0, hi = pieces.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if pieces[mid].squeezed <= t { lo = mid } else { hi = mid - 1 }
        }
        let p = pieces[lo]
        if lo == pieces.count - 1 { return min(p.original + (t - p.squeezed), last.original + last.length) }
        return p.original + min(t - p.squeezed, p.length)
    }
}

enum Squeeze {
    /// Loudness of each frame in decibels (0 is full scale), from 16-bit samples.
    static func levels(_ samples: UnsafeBufferPointer<Int16>, frame: Int) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(samples.count / frame + 1)
        var i = 0
        while i + frame <= samples.count {
            var sum = 0.0
            for k in i..<(i + frame) {
                let v = Double(samples[k])
                sum += v * v
            }
            let rms = (sum / Double(frame)).squareRoot() / 32768
            out.append(Float(20 * log10(max(rms, 1e-6))))
            i += frame
        }
        return out
    }

    /// Which frames to keep: everything except the middle of any quiet stretch of at least
    /// `longest` frames, of which `pad` frames are kept at each end. "Quiet" is judged
    /// against the recording's own floor, so it works in a silent room and a humming one.
    /// It errs towards keeping: only a real pause is long enough to be cut.
    static func keep(levels: [Float], longest: Int, pad: Int) -> [Range<Int>] {
        guard !levels.isEmpty else { return [] }
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 10]
        let loud = sorted[sorted.count * 9 / 10]
        // With no real difference between the quiet and the loud parts there is no pause to find.
        guard loud - floor >= 12 else { return [0..<levels.count] }
        // A third of the way from the floor to the loud end, and never less than 6 dB up.
        let quiet = max(floor + 6, floor + (loud - floor) / 3)
        var out: [Range<Int>] = []
        var start = 0, i = 0
        while i < levels.count {
            guard levels[i] < quiet else { i += 1; continue }
            var j = i
            while j < levels.count, levels[j] < quiet { j += 1 }
            if j - i >= longest {
                let cutFrom = i == 0 ? 0 : i + pad, cutTo = j == levels.count ? j : j - pad
                if cutTo > cutFrom {
                    if cutFrom > start { out.append(start..<cutFrom) }
                    start = cutTo
                }
            }
            i = j
        }
        if start < levels.count { out.append(start..<levels.count) }
        return out
    }

    static func map(_ kept: [Range<Int>], frameSeconds: Double) -> TimeMap {
        var at = 0.0
        return TimeMap(pieces: kept.map { r in
            defer { at += Double(r.count) * frameSeconds }
            return TimeMap.Piece(squeezed: at, original: Double(r.lowerBound) * frameSeconds, length: Double(r.count) * frameSeconds)
        })
    }

    /// Read a 16 kHz mono 16-bit WAV, write a copy with the long silences cut down, and
    /// return the map from the copy's times to the original's. Nil if the file is not that.
    static func wav(from source: URL, to target: URL) -> TimeMap? {
        guard let data = try? Data(contentsOf: source), data.count > 44 else { return nil }
        // Find the "data" chunk; afconvert puts other chunks before it.
        var at = 12, body = 0..<0
        while at + 8 <= data.count {
            let id = String(decoding: data[at..<at + 4], as: UTF8.self)
            let size = Int(data.subdata(in: at + 4..<at + 8).withUnsafeBytes { $0.load(as: UInt32.self) })
            if id == "data" {
                body = (at + 8)..<min(at + 8 + size, data.count)
                break
            }
            at += 8 + size + (size & 1)
        }
        guard body.count > 2 else { return nil }
        let rate = 16_000, frame = 320                         // 20 ms
        let samples = [Int16](unsafeUninitializedCapacity: body.count / 2) { buffer, count in
            data.copyBytes(to: UnsafeMutableRawBufferPointer(buffer), from: body.lowerBound..<(body.lowerBound + body.count / 2 * 2))
            count = body.count / 2
        }
        let levels = samples.withUnsafeBufferPointer { Squeeze.levels($0, frame: frame) }
        // Cut pauses of two seconds or more, leaving 0.4 s of each end.
        let kept = keep(levels: levels, longest: 100, pad: 20)
        var out = Data(capacity: body.count)
        for r in kept {
            samples[(r.lowerBound * frame)..<min(r.upperBound * frame, samples.count)].withUnsafeBytes { out.append(contentsOf: $0) }
        }
        var header = Data()
        func put(_ s: String) { header.append(contentsOf: Array(s.utf8)) }
        func put32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        func put16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        put("RIFF"); put32(36 + out.count); put("WAVE"); put("fmt "); put32(16); put16(1); put16(1)
        put32(rate); put32(rate * 2); put16(2); put16(16); put("data"); put32(out.count)
        guard (try? (header + out).write(to: target)) != nil else { return nil }
        return map(kept, frameSeconds: Double(frame) / Double(rate))
    }
}
