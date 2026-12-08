// Who is speaking.
//
// Whisper gives the words and their times but does not tell voices apart. A second model
// (NVIDIA's Nemotron 3 Diarization, run by the `nemo-speech` program) listens to the same
// recording and says when each voice is talking. Putting the two together gives every word
// a speaker.
//
// The model only numbers the voices. The one that talks most while the talk's clock is
// running is taken to be the presenter; the rest are "Voice 2", "Voice 3" and so on, in
// order of how much they say. Putting names to them is left to the reader.
//
// Foundation only, so the tests can build it.

import Foundation

/// A stretch of the recording in which one voice is talking. Stretches of different voices
/// can overlap: people talk over each other.
struct VoiceTurn: Equatable {
    var start: Double
    var end: Double
    var voice: Int
}

enum Speakers {
    static let presenter = "Presenter"
    static let model = "Nemotron 3 Diarization"

    /// Turns from `nemo-speech diarize --format json`.
    static func turns(from data: Data) -> [VoiceTurn] {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segments = top["segments"] as? [[String: Any]] else { return [] }
        return segments.compactMap { s in
            guard let a = (s["start"] as? NSNumber)?.doubleValue, let b = (s["end"] as? NSNumber)?.doubleValue,
                  let v = (s["speaker"] as? NSNumber)?.intValue, b > a else { return nil }
            return VoiceTurn(start: a, end: b, voice: v)
        }.sorted { $0.start < $1.start }
    }

    /// Give each word a voice. `talk` is the stretch of the recording in which the talk's
    /// clock was running.
    ///
    /// Mostly a word goes to the voice that is talking while it is said. But the model
    /// hears a listener's "mm-hm" as a turn of its own, and Whisper does not write the
    /// "mm-hm" down, so one word out of the middle of the speaker's sentence would go to
    /// the listener. To stop that, changing voice in the middle of a sentence has a cost,
    /// and changing at the end of one is free: a stray word or two inside a sentence stays
    /// with the sentence, while "Okay." after a full stop is still the other person. Where
    /// Whisper wrote a passage with no punctuation at all, there are no sentence ends to go
    /// by, and the cost is dropped.
    static func label(_ words: [SpokenWord], turns: [VoiceTurn], talk: ClosedRange<Double>?) -> [SpokenWord] {
        guard !turns.isEmpty, !words.isEmpty else { return words }
        let turns = turns.sorted { $0.start < $1.start }
        let ids = Array(Set(turns.map { $0.voice })).sorted()
        let index = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })

        // How much of each word each voice covers, 0 to 1.
        var cover = [[Double]](repeating: [Double](repeating: 0, count: ids.count), count: words.count)
        for (i, w) in words.enumerated() {
            let t0 = w.t, t1 = max(w.end, w.t + 0.05)
            for turn in turns {
                if turn.start >= t1 { break }
                let over = min(turn.end, t1) - max(turn.start, t0)
                if over > 0 { cover[i][index[turn.voice]!] = min(1, cover[i][index[turn.voice]!] + over / (t1 - t0)) }
            }
            if cover[i].allSatisfy({ $0 == 0 }) {
                // Nobody is marked as talking: lean towards whoever is nearest in time.
                let mid = (t0 + t1) / 2
                let near = turns.min { min(abs($0.start - mid), abs($0.end - mid)) < min(abs($1.start - mid), abs($1.end - mid)) }!
                cover[i][index[near.voice]!] = 0.3
            }
        }

        func ends(_ i: Int) -> Bool { words[i].text.last.map { ".?!".contains($0) } ?? false }
        // Is there any punctuation around word i to go by?
        var stops = [Int](repeating: 0, count: words.count + 1)
        for i in words.indices { stops[i + 1] = stops[i] + (ends(i) ? 1 : 0) }
        func punctuated(_ i: Int) -> Bool { stops[min(words.count, i + 12)] - stops[max(0, i - 12)] > 0 }

        // The best run of voices: cover gained, less the cost of each change of voice.
        let n = ids.count
        var score = cover[0]
        var back = [[Int]](repeating: [Int](repeating: 0, count: n), count: words.count)
        for i in 1..<words.count {
            let cost = !ends(i - 1) && punctuated(i) ? 1.1 : 0.01
            let lead = score.indices.max { score[$0] < score[$1] }!
            var next = [Double](repeating: 0, count: n)
            for v in 0..<n {
                let from = score[v] >= score[lead] - cost ? v : lead
                back[i][v] = from
                next[v] = (from == v ? score[v] : score[lead] - cost) + cover[i][v]
            }
            score = next
        }
        var voices = [Int](repeating: 0, count: words.count)
        var v = score.indices.max { score[$0] < score[$1] }!
        for i in stride(from: words.count - 1, through: 0, by: -1) {
            voices[i] = ids[v]
            v = back[i][v]
        }
        var all: [Int: Int] = [:], during: [Int: Int] = [:]
        for (w, v) in zip(words, voices) {
            all[v, default: 0] += 1
            if let talk = talk, talk.contains(w.t) { during[v, default: 0] += 1 }
        }
        // Ties go to the lower voice number, so the result does not depend on dictionary order.
        func most(_ counts: [Int: Int]) -> Int? { counts.max { ($0.value, -$0.key) < ($1.value, -$1.key) }?.key }
        guard let lead = most(during) ?? most(all) else { return words }
        var names = [lead: presenter]
        for (i, v) in all.keys.filter({ $0 != lead }).sorted(by: { (all[$0]!, -$0) > (all[$1]!, -$1) }).enumerated() {
            names[v] = "Voice \(i + 2)"
        }
        return zip(words, voices).map { w, v in
            var w = w
            w.speaker = names[v]
            return w
        }
    }

    static func labelled(_ words: [SpokenWord]) -> Bool { words.contains { $0.speaker != nil } }

    /// The words that are the presenter's own. Without labels, that is all of them.
    static func own(_ words: [SpokenWord]) -> [SpokenWord] {
        labelled(words) ? words.filter { $0.speaker == presenter } : words
    }

    /// How many words each voice says: the presenter first, then the others in order.
    static func counts(_ words: [SpokenWord]) -> [(name: String, words: Int)] {
        var n: [String: Int] = [:]
        for w in words { if let s = w.speaker { n[s, default: 0] += 1 } }
        func rank(_ name: String) -> Int { name == presenter ? 1 : Int(name.dropFirst(6)) ?? Int.max }
        return n.keys.sorted { rank($0) < rank($1) }.map { ($0, n[$0]!) }
    }

    /// One voice talking without a break.
    struct Line: Equatable {
        var speaker: String?
        var at: Double
        var text: String
    }

    static func lines(_ words: [SpokenWord]) -> [Line] {
        var out: [Line] = []
        for w in words {
            if let last = out.last, last.speaker == w.speaker {
                out[out.count - 1].text += " " + w.text
            } else {
                out.append(Line(speaker: w.speaker, at: w.t, text: w.text))
            }
        }
        return out
    }

    /// A passage as text: plain when it is all the presenter (or no voices are known), and
    /// a line for each voice in turn when someone else speaks in it.
    static func script(_ words: [SpokenWord]) -> String {
        let all = lines(words)
        if all.allSatisfy({ $0.speaker == nil || $0.speaker == presenter }) {
            return words.map { $0.text }.joined(separator: " ")
        }
        return all.map { "**\($0.speaker ?? "Unknown"):** \($0.text)" }.joined(separator: "\n\n")
    }
}
