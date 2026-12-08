// What a practice run leaves behind, and what can be learned from several of them.
//
// Each recorded run gets a folder under ~/Library/Application Support/Spot/Runs:
//   audio.m4a        what the microphone heard, from the start of the session
//   run.json         the run record: time per slide, the plan, when each slide came up
//   transcript.json  every word with its time, its slide and, when the voices have been
//                    told apart, who said it (after transcription)
//   rehearsal.md     the same thing laid out to be read: a table of time per slide, then
//                    what was said on each slide in order
// Spot knows the second each slide changed, so a word's time is enough to say which slide
// it was spoken on.
//
// This file is Foundation only, so the tests can build it.

import Foundation

let runsDir = supportDir.appendingPathComponent("Runs")

struct SpokenWord: Codable, Equatable {
    /// Seconds into the audio.
    var t: Double
    var end: Double
    var text: String
    /// "Presenter", "Voice 2" and so on, once the voices have been told apart (Speakers.swift).
    var speaker: String? = nil
}

// MARK: - Whisper output

enum Whisper {
    /// Words with times, from whisper.cpp's full JSON output (`whisper-cli -ojf`). The file
    /// lists tokens; a token that starts with a space starts a new word.
    static func words(from data: Data) -> [SpokenWord] {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segments = top["transcription"] as? [[String: Any]] else { return [] }
        var out: [SpokenWord] = []
        for segment in segments {
            for token in (segment["tokens"] as? [[String: Any]]) ?? [] {
                guard let text = token["text"] as? String, !text.isEmpty, !text.hasPrefix("[_"),
                      let offsets = token["offsets"] as? [String: Any],
                      let from = (offsets["from"] as? NSNumber)?.doubleValue,
                      let to = (offsets["to"] as? NSNumber)?.doubleValue else { continue }
                if text.hasPrefix(" ") || out.isEmpty {
                    let word = text.trimmingCharacters(in: .whitespaces)
                    if !word.isEmpty { out.append(SpokenWord(t: from / 1000, end: to / 1000, text: word)) }
                } else {
                    out[out.count - 1].text += text
                    out[out.count - 1].end = to / 1000
                }
            }
        }
        // Whisper labels silence and noise in brackets: "[BLANK_AUDIO]", "(music)".
        return out.filter { w in
            !(w.text.hasPrefix("[") && w.text.contains("]")) && !(w.text.hasPrefix("(") && w.text.hasSuffix(")"))
        }
    }
}

// MARK: - Cohere Transcribe output

enum Cohere {
    /// Words with times, from what transcribe.cpp's `transcribe-cli --timestamps word`
    /// prints: a line "words: N", then one line per word, "  [   0.23 ->    0.56] together".
    static func words(from text: String) -> [SpokenWord] {
        var out: [SpokenWord] = []
        var listing = false
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("words:") { listing = true; continue }
            guard listing else { continue }
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("["), let close = t.firstIndex(of: "]") else { listing = false; continue }
            let times = t[t.index(after: t.startIndex)..<close].components(separatedBy: "->")
            let word = t[t.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard times.count == 2, let a = Double(times[0].trimmingCharacters(in: .whitespaces)),
                  let b = Double(times[1].trimmingCharacters(in: .whitespaces)), !word.isEmpty else { continue }
            out.append(SpokenWord(t: a, end: max(a, b), text: word))
        }
        return out
    }
}

extension Whisper {
    /// Whisper sometimes gets stuck and writes the same phrase again and again. Where a
    /// phrase of up to 14 words comes four or more times running, keep the first and drop
    /// the rest. Real speech repeats itself, but not like that.
    static func withoutLoops(_ words: [SpokenWord]) -> [SpokenWord] {
        func same(_ a: Int, _ b: Int, _ n: Int) -> Bool {
            for k in 0..<n where words[a + k].text.lowercased() != words[b + k].text.lowercased() { return false }
            return true
        }
        var out: [SpokenWord] = []
        var i = 0
        while i < words.count {
            var skipped = false
            for n in 1...14 where i + n * 4 <= words.count {
                var reps = 1
                while i + (reps + 1) * n <= words.count, same(i, i + reps * n, n) { reps += 1 }
                if reps >= 4 {
                    out.append(contentsOf: words[i..<(i + n)])
                    i += reps * n
                    skipped = true
                    break
                }
            }
            if !skipped {
                out.append(words[i])
                i += 1
            }
        }
        return out
    }
}

// MARK: - Words to slides

/// One stay on a slide: where the audio was, and what was said.
struct Slice: Equatable {
    var position: Int
    var from: Double
    var to: Double
    var words: [SpokenWord]
    /// The clock had not been started yet, so this is talk before the talk.
    var beforeClock = false
    /// The talk was over: this is the discussion afterwards.
    var afterTalk = false

    var text: String { words.map { $0.text }.joined(separator: " ") }
}

enum Report {
    static let fillerWords: Set<String> = ["um", "umm", "uh", "uhm", "er", "erm", "ah", "hmm", "mm", "basically"]
    static let fillerPhrases = ["you know", "sort of", "kind of", "i mean"]

    static func fillers(in words: [SpokenWord]) -> Int {
        let plain = words.map { $0.text.lowercased().trimmingCharacters(in: CharacterSet.letters.inverted) }
        let text = " " + plain.joined(separator: " ") + " "
        return plain.filter { fillerWords.contains($0) }.count
            + fillerPhrases.reduce(0) { $0 + text.components(separatedBy: " \($1) ").count - 1 }
    }

    /// Cut the words into stays on slides, in the order they happened.
    static func slices(run: RunRecord, words: [SpokenWord]) -> [Slice] {
        // Event times count from the start of the session; the audio started a moment later.
        func audio(_ wall: Double) -> Double { max(0, wall - run.audioOffset) }
        var marks = run.events.map { (t: audio($0.t), position: $0.position, clock: run.clockStart >= 0 && $0.t >= run.clockStart) }
        if marks.isEmpty { marks = [(0, 0, run.clockStart >= 0)] }
        // The clock usually starts in the middle of the first slide: split that stay in two.
        if run.clockStart > 0, let i = marks.lastIndex(where: { $0.t < audio(run.clockStart) }), !marks[i].clock {
            marks.insert((audio(run.clockStart), marks[i].position, true), at: i + 1)
        }
        // The same for the moment the talk ended.
        let ended = run.talkEnd > 0 ? audio(run.talkEnd) : Double.infinity
        if ended.isFinite, let i = marks.lastIndex(where: { $0.t < ended - 0.01 }), i + 1 == marks.count || marks[i + 1].t > ended + 0.01 {
            marks.insert((ended, marks[i].position, true), at: i + 1)
        }
        let finish = max(audio(run.wallDuration), words.last?.end ?? 0, marks.last?.t ?? 0)
        var out: [Slice] = []
        var next = 0
        for (i, m) in marks.enumerated() {
            let to = i + 1 < marks.count ? marks[i + 1].t : finish
            var said: [SpokenWord] = []
            while next < words.count, words[next].t < to || i + 1 == marks.count {
                said.append(words[next])
                next += 1
            }
            if to - m.t < 0.05 && said.isEmpty { continue }
            out.append(Slice(position: m.position, from: m.t, to: to, words: said, beforeClock: !m.clock, afterTalk: m.t >= ended - 0.01))
        }
        // Whisper's word times are good to a few tenths of a second, and people change
        // slide between sentences. So a word that opens a sentence just before a change
        // of slide belongs with the slide that follows.
        for i in out.indices.dropLast() {
            let n = out[i].words.count
            guard n >= 2, out[i].afterTalk == out[i + 1].afterTalk, let last = out[i].words.last, out[i].to - last.t < 0.8,
                  let stop = out[i].words[n - 2].text.last, ".?!".contains(stop),
                  !(last.text.last.map { ".?!".contains($0) } ?? false) else { continue }
            out[i + 1].words.insert(out[i].words.removeLast(), at: 0)
        }
        return out
    }

    // MARK: the readable file

    private static func count(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }

    static func markdown(run: RunRecord, words: [SpokenWord]?, model: String = "") -> String {
        let unit = run.positionsAreSlides ? "Slide" : "Step"
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH:mm"
        var md = "# \(run.mode == "rehearsing" ? "Rehearsal" : "Practice run"): \(run.talkName.isEmpty ? "no talk selected" : run.talkName)\n\n"
        md += "- Date: \(stamp.string(from: run.date))\n"
        if run.target > 0 {
            let d = run.duration - run.target
            md += "- Length: \(mmss(run.duration)) of \(mmss(run.target)) planned (\(abs(d) < 5 ? "on time" : d > 0 ? "\(mmss(d)) over" : "\(mmss(d)) to spare"))\n"
        } else {
            md += "- Length: \(mmss(run.duration))\n"
        }
        let visited = run.slideSeconds.indices.filter { run.slideSeconds[$0] >= 0.5 }
        if let a = visited.first, let b = visited.last { md += "- \(unit)s visited: \(a + 1) to \(b + 1)\n" }

        let stays = words.map { slices(run: run, words: $0) } ?? []
        let spoken = stays.filter { !$0.beforeClock && !$0.afterTalk }
        let discussion = stays.filter { $0.afterTalk }
        if let all = words {
            // With the voices told apart, the counts are of the presenter's own words.
            let voiced = Speakers.labelled(all)
            let n = Speakers.own(spoken.flatMap { $0.words }).count
            md += "- Words: \(count(n))" + (run.duration >= 30 ? ", \(Int((Double(n) / run.duration * 60).rounded())) a minute overall" : "") + "\n"
            // Whisper tidies speech up as it writes; Cohere Transcribe writes it as spoken.
            let verbatim = model.hasPrefix("Cohere")
            md += "- Fillers: \(fillers(in: Speakers.own(spoken.flatMap { $0.words }))) (um, uh, er, ah, basically, you know, sort of, kind of, I mean). "
                + (verbatim ? "The transcript is verbatim, so this is close to a real count.\n" : "Whisper leaves out many of these, so read the count as a lower bound.\n")
            md += "- Transcript: \(model.isEmpty ? "Whisper" : verbatim ? model : "Whisper, model \(model)"), \(count(all.count)) words in all. Times below are minutes:seconds into audio.m4a.\n"
            if voiced {
                md += "- Voices: " + Speakers.counts(all).map { "\($0.name) \(count($0.words)) words" }.joined(separator: ", ")
                    + ". The presenter is the voice that talks most during the talk; the others are numbered by how much they say. The word counts above and in the table are the presenter's.\n"
                md += "- The voices are told apart by a model (\(Speakers.model)). It is reliable on long turns. On interjections of a word or two, and where one person stops and another starts, it is often wrong.\n"
            } else {
                md += "- The transcript does not tell voices apart: if someone else spoke, their words are in here too.\n"
            }
            if run.talkEnd > 0 {
                let n = discussion.reduce(0) { $0 + $1.words.count }
                md += "- Feedback: \(mmss(max(0, run.wallDuration - run.talkEnd))) after the talk, \(count(n)) words. It is set out by slide at the end.\n"
            }
        } else if run.folder.isEmpty {
            md += "- Audio: not recorded\n"
        } else {
            md += "- Audio: audio.m4a, not transcribed yet. Use Transcribe in Spot's Review tab, or run `spot transcribe`.\n"
        }

        md += "\n## Time per \(unit.lowercased())\n\n"
        let hasPlan = !run.planSeconds.isEmpty
        md += "| \(unit) | Time |" + (hasPlan ? " Budget | Over |" : "") + (words != nil ? " Words | Words/min | Fillers |" : "") + "\n"
        md += "|---|---|" + (hasPlan ? "---|---|" : "") + (words != nil ? "---|---|---|" : "") + "\n"
        for i in visited {
            let secs = run.slideSeconds[i]
            var row = "| \(i + 1) | \(mmss(secs)) |"
            if hasPlan {
                if i < run.planSeconds.count {
                    let over = secs - run.planSeconds[i]
                    row += " \(mmss(run.planSeconds[i])) | \(abs(over) < 1 ? "" : (over > 0 ? "+" : "-") + mmss(over)) |"
                } else {
                    row += " not paced | |"
                }
            }
            if words != nil {
                let said = Speakers.own(spoken.filter { $0.position == i }.flatMap { $0.words })
                row += " \(said.count) | \(secs >= 10 ? String(Int((Double(said.count) / secs * 60).rounded())) : "") | \(fillers(in: said)) |"
            }
            md += row + "\n"
        }

        guard words != nil else { return md }
        md += "\n## What was said\n"
        // A run of stays of a few seconds each is someone moving through the deck, not
        // talking to a slide. Cut per slide, that reads as one word under each heading,
        // so it is kept together as one passage.
        func brief(_ s: Slice) -> Bool { s.to - s.from < 4 && !s.beforeClock }
        var blocks: [[Slice]] = []
        for s in stays where !s.afterTalk {
            if brief(s), let last = blocks.last, last.allSatisfy(brief) {
                blocks[blocks.count - 1].append(s)
            } else {
                blocks.append([s])
            }
        }
        var seen = Set<Int>()
        for block in blocks {
            guard let first = block.first, let last = block.last else { continue }
            let said = block.flatMap { $0.words }
            guard !said.isEmpty || last.to - first.from >= 3 else { continue }
            var title: String
            var detail = "\(mmss(first.from)) to \(mmss(last.to))"
            if block.count > 1 {
                let low = block.map { $0.position }.min() ?? 0, high = block.map { $0.position }.max() ?? 0
                title = "Moving through \(unit.lowercased())s \(low + 1) to \(high + 1)"
                block.forEach { seen.insert($0.position) }
            } else {
                title = "\(unit) \(first.position + 1)"
                if first.beforeClock {
                    title = "Before the clock started (\(unit.lowercased()) \(first.position + 1))"
                } else if !seen.insert(first.position).inserted {
                    title += ", again"
                }
                if !first.beforeClock, first.position < run.planSeconds.count { detail += ", budget \(mmss(run.planSeconds[first.position]))" }
            }
            md += "\n### \(title) (\(detail))\n\n"
            md += (said.isEmpty ? "*Nothing said.*" : Speakers.script(said)) + "\n"
        }
        md += feedbackSection(discussion, unit: unit)
        return md
    }

    /// One remark in the discussion, filed under the slide it was made on.
    struct Remark: Equatable {
        var position: Int
        var at: Double
        var seconds: Double
        var text: String
        var words: [SpokenWord] = []
    }

    /// The discussion after the talk, as remarks per slide. People page through the deck to
    /// find the slide they mean, talking as they go, so words said during a run of quick
    /// flips are put with the slide the flipping ends on.
    static func remarks(_ discussion: [Slice]) -> [Remark] {
        var out: [Remark] = []
        var carried: [SpokenWord] = []
        var carriedFrom: Double?
        for s in discussion {
            if s.to - s.from < 4 {
                if carriedFrom == nil { carriedFrom = s.from }
                carried += s.words
                continue
            }
            let said = carried + s.words
            if !said.isEmpty {
                out.append(Remark(position: s.position, at: carriedFrom ?? s.from, seconds: s.to - (carriedFrom ?? s.from),
                                  text: said.map { $0.text }.joined(separator: " "), words: said))
            }
            carried = []
            carriedFrom = nil
        }
        if !carried.isEmpty, let last = discussion.last {
            out.append(Remark(position: last.position, at: carriedFrom ?? last.from, seconds: last.to - (carriedFrom ?? last.from),
                              text: carried.map { $0.text }.joined(separator: " "), words: carried))
        }
        return out
    }

    private static func feedbackSection(_ discussion: [Slice], unit: String) -> String {
        let all = remarks(discussion)
        guard !all.isEmpty else { return "" }
        var md = "\n## Feedback after the talk, by \(unit.lowercased())\n\n"
        let slides = Set(all.map { $0.position }).sorted()
        func time(_ p: Int) -> Double { all.filter { $0.position == p }.reduce(0) { $0 + $1.seconds } }
        md += "Most discussed: " + slides.sorted { time($0) > time($1) }.prefix(6)
            .map { "\(unit.lowercased()) \($0 + 1) (\(mmss(time($0))))" }.joined(separator: ", ") + ".\n"
        for p in slides {
            let here = all.filter { $0.position == p }
            md += "\n### \(unit) \(p + 1) (\(mmss(time(p))) of discussion)\n\n"
            for r in here {
                if Speakers.labelled(r.words) {
                    // One line for each voice in turn, with the time it starts.
                    for line in Speakers.lines(r.words) { md += "- \(mmss(line.at)) **\(line.speaker ?? "Unknown"):** \(line.text)\n" }
                } else {
                    md += "- \(mmss(r.at)): \(r.text)\n"
                }
            }
        }
        return md
    }
}

// MARK: - Run folders

enum RunFolder {
    static func url(_ run: RunRecord) -> URL? { run.folder.isEmpty ? nil : URL(fileURLWithPath: run.folder) }
    static func audio(_ folder: URL) -> URL { folder.appendingPathComponent("audio.m4a") }
    static func notes(_ folder: URL) -> URL { folder.appendingPathComponent("rehearsal.md") }
    static func transcript(_ folder: URL) -> URL { folder.appendingPathComponent("transcript.json") }

    static func hasAudio(_ run: RunRecord) -> Bool { url(run).map { FileManager.default.fileExists(atPath: audio($0).path) } ?? false }
    static func transcribed(_ run: RunRecord) -> Bool { url(run).map { FileManager.default.fileExists(atPath: transcript($0).path) } ?? false }

    /// A new folder for a run starting now.
    static func create(talk: String, date: Date = Date()) -> URL? {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmmss"
        let safe = talk.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        let url = runsDir.appendingPathComponent(f.string(from: date) + (safe.isEmpty ? "" : " " + safe))
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch { return nil }
        return url
    }

    static func load(_ folder: URL) -> RunRecord? {
        (try? Data(contentsOf: folder.appendingPathComponent("run.json"))).flatMap { lenient($0, fallback: RunRecord()) }
    }

    private struct Saved: Codable {
        var model: String
        /// The model that told the voices apart, when one did.
        var voices: String?
        var words: [Entry]
        struct Entry: Codable {
            var t: Double, end: Double, text: String, slide: Int
            /// "before" the clock started, during the "talk", or in the "feedback" after it.
            var part: String
            var speaker: String?
        }
    }

    /// Whether the voices in a run's transcript have been told apart. Reads only the start
    /// of the file, so it is cheap enough to call while drawing a window.
    static func voiced(_ folder: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: transcript(folder)) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 400)) ?? Data()
        return String(decoding: head, as: UTF8.self).contains("\"voices\" :")
    }

    static func words(_ folder: URL) -> (words: [SpokenWord], model: String)? {
        guard let data = try? Data(contentsOf: transcript(folder)), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        return (saved.words.map { SpokenWord(t: $0.t, end: $0.end, text: $0.text, speaker: $0.speaker) }, saved.model)
    }

    /// Write run.json and rehearsal.md, and transcript.json when there are words.
    static func save(_ run: RunRecord, words: [SpokenWord]? = nil, model: String = "") {
        guard let folder = url(run) else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(run).write(to: folder.appendingPathComponent("run.json"), options: .atomic)
        var known = words.map { ($0, model) }
        if let w = words {
            let stays = Report.slices(run: run, words: w)
            let entries = stays.flatMap { s in
                s.words.map { Saved.Entry(t: $0.t, end: $0.end, text: $0.text, slide: s.position + 1,
                                          part: s.beforeClock ? "before" : s.afterTalk ? "feedback" : "talk", speaker: $0.speaker) }
            }
            try? enc.encode(Saved(model: model, voices: Speakers.labelled(w) ? Speakers.model : nil, words: entries))
                .write(to: transcript(folder), options: .atomic)
        } else {
            known = self.words(folder)
        }
        try? Report.markdown(run: run, words: known?.0, model: known?.1 ?? "").write(to: notes(folder), atomically: true, encoding: .utf8)
    }
}

// MARK: - Across runs

struct SlideTrend: Equatable, Identifiable {
    var position: Int
    var median: Double
    var low: Double
    var high: Double
    var latest: Double?
    var runs: Int
    var budget: Double?
    var id: Int { position }
    var over: Double { budget.map { median - $0 } ?? 0 }
    var spread: Double { high - low }
}

enum Trends {
    static func median(_ values: [Double]) -> Double {
        let v = values.sorted()
        guard !v.isEmpty else { return 0 }
        return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
    }

    /// Runs worth comparing with `run`: the same talk, counted the same way.
    static func comparable(to run: RunRecord, in all: [RunRecord]) -> [RunRecord] {
        all.filter { $0.talk == run.talk && $0.positionsAreSlides == run.positionsAreSlides && $0.slideSeconds.contains { $0 >= 0.5 } }
    }

    /// Per slide, how long it took across the runs (oldest first). A run only counts for
    /// the slides it actually stayed on.
    static func rows(_ runs: [RunRecord]) -> [SlideTrend] {
        let n = runs.map { $0.slideSeconds.count }.max() ?? 0
        let plan = runs.last?.planSeconds ?? []
        return (0..<n).compactMap { i in
            let times = runs.compactMap { i < $0.slideSeconds.count && $0.slideSeconds[i] >= 0.5 ? $0.slideSeconds[i] : nil }
            guard let low = times.min(), let high = times.max() else { return nil }
            let last = runs.last.flatMap { i < $0.slideSeconds.count && $0.slideSeconds[i] >= 0.5 ? $0.slideSeconds[i] : nil }
            return SlideTrend(position: i, median: median(times), low: low, high: high, latest: last,
                              runs: times.count, budget: i < plan.count ? plan[i] : nil)
        }
    }
}
