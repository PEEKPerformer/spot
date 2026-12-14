// Tests for the pacing logic: plans, ahead/behind, buzz rules, run records.
// Run with ./test.sh. No test framework: each check prints a line, and the process exits
// non-zero if any failed.

import Foundation

var failures = 0

func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if ok() {
        print("ok    \(what)")
    } else {
        failures += 1
        print("FAIL  \(what)  (line \(line))")
    }
}

func near(_ a: Double?, _ b: Double, _ tolerance: Double = 0.01) -> Bool {
    a.map { abs($0 - b) <= tolerance } ?? false
}

final class FakeClock {
    var t = Date(timeIntervalSince1970: 1_000_000)
}

/// A running session on a fake clock, with every buzz it sends recorded.
final class Rig {
    let clock = FakeClock()
    let session: Session
    /// Soft taps are recorded as their lengths in milliseconds, ordinary buzzes as -1 for
    /// each short pulse and -4 for each long one.
    var buzzes: [[Int]] = []

    init(_ talk: Talk?, mode: Session.Mode = .presenting, armed: Bool = false) {
        let c = clock
        session = Session(now: { c.t })
        session.onBuzz = { [unowned self] in self.buzzes.append($0.millis ?? $0.pulses.map { -Int($0) - 1 }) }
        session.start(mode, talk: talk, armed: armed)
        buzzes = []                    // drop the "clock started" tick
    }

    /// Move the clock to `seconds` after the start and let the session notice.
    func at(_ seconds: Double) {
        clock.t = Date(timeIntervalSince1970: 1_000_000 + seconds)
        session.tick()
    }

    func take() -> [[Int]] {
        defer { buzzes = [] }
        return buzzes
    }
}

func evenTalk(slides: Int, minutes: Double, nudge: Double = 15, cues: [Double] = []) -> Talk {
    var t = Talk()
    t.mainSlides = slides
    t.targetMinutes = minutes
    t.nudgeSeconds = nudge
    t.cueMinutes = cues
    return t
}

let short = [-1, -1], behind = [60, 60], timeUp = [900]

// MARK: even pace from the slide number

do {
    let r = Rig(evenTalk(slides: 40, minutes: 40, nudge: 0))
    r.session.setSlide(1, total: 110)
    r.at(30)
    check(near(r.session.pace, 0), "inside the slide's minute is on pace")
    check(near(r.session.slack, 30), "30 s of slack left on slide 1")
    r.at(90)
    check(near(r.session.pace, 30), "30 s past the end of slide 1 is 30 s behind")
    check(r.session.expected == 2, "the plan expects slide 2 by 1:30")
    r.session.setSlide(5, total: 110)
    check(near(r.session.pace, -150), "reaching slide 5 at 1:30 is 2:30 ahead")
    check(r.session.positionText == "Slide 5 of 40", "position counts main slides, not the deck")
    r.session.setSlide(41, total: 110)
    check(r.session.pace == nil && r.session.pastEnd, "backup slides are not paced")
}

do {
    let r = Rig(evenTalk(slides: 0, minutes: 10, nudge: 0))
    r.session.setSlide(1, total: nil)
    check(r.session.plan == nil, "no end slide and no deck size means no plan")
    r.session.setSlide(1, total: 20)
    check(r.session.plan?.count == 20, "the deck size stands in for a missing end slide")
}

// MARK: sections

do {
    var t = Talk()
    t.sections = [TalkSection(name: "Body", lastSlide: 6, minutes: 4), TalkSection(name: "Intro", lastSlide: 2, minutes: 1)]
    t.nudgeSeconds = 0
    check(t.allotments(total: nil) ?? [] == [30, 30, 60, 60, 60, 60], "sections split their minutes across their slides")
    check(near(t.target, 300), "the talk is as long as its sections")
    check(t.lastSlide == 6, "the last section sets the last slide")
    check(t.section(forSlide: 2)?.name == "Intro" && t.section(forSlide: 3)?.name == "Body", "slides map to sections")
    let r = Rig(t)
    r.session.setSlide(3, total: 50)
    r.at(60)
    check(near(r.session.pace, 0), "slide 3 starts at 1:00, when the intro's minute is spent")
    r.at(125)
    check(near(r.session.pace, 5), "slide 3 ends at 2:00")
}

// MARK: nudges

do {
    // Ten slides, a minute each. A nudge is two soft taps, given only on arriving at a slide.
    let r = Rig(evenTalk(slides: 10, minutes: 10, nudge: 15))
    r.session.setSlide(1, total: 10)
    r.at(200)
    check(r.take().isEmpty && near(r.session.pace, 140), "nothing buzzes in the middle of a slide, however late it is running")
    let q = Rig(evenTalk(slides: 10, minutes: 10, nudge: 15))
    q.session.setSlide(1, total: 10)
    q.at(74)
    q.session.setSlide(2, total: 10)
    check(q.take().isEmpty, "arriving 14 s late is quiet")
    q.at(140)
    check(q.take().isEmpty, "and so is the time on the slide")
    q.session.setSlide(3, total: 10)          // 20 s late
    check(q.take() == [behind], "arriving past the threshold gives two soft taps, at the press of Next")
    q.at(205)
    q.session.setSlide(4, total: 10)          // 25 s late
    check(q.take().isEmpty, "no repeat while the lag has not doubled")
    q.at(275)
    q.session.setSlide(5, total: 10)          // 35 s late, more than double the threshold
    check(q.take() == [behind], "falling twice as far behind is said again")
    q.at(360)
    q.session.setSlide(6, total: 10)          // 60 s late, but only 85 s after the last nudge
    check(q.take().isEmpty, "never twice within two minutes")
    q.at(362)
    q.session.setSlide(5, total: 10)
    q.at(364)
    q.session.setSlide(6, total: 10)
    check(q.take().isEmpty, "going back and forth over slides already seen says nothing")
    q.at(425)
    q.session.setSlide(7, total: 10)          // 65 s late
    check(q.take() == [behind], "still further behind, and two minutes on, it is said once more")
    q.at(426)
    q.session.setSlide(8, total: 10)          // skipped through a slide: now only 6 s late
    check(q.take().isEmpty, "catching up is quiet")
    q.at(560)
    q.session.setSlide(9, total: 10)          // 80 s late
    check(q.take() == [behind], "after catching up, the threshold applies afresh")
}

do {
    let r = Rig(evenTalk(slides: 10, minutes: 10, nudge: 0))
    r.session.setSlide(1, total: 10)
    r.at(200)
    r.session.setSlide(2, total: 10)
    check(r.take().isEmpty, "with the nudge set to 0 there are none")
}

do {
    let r = Rig(evenTalk(slides: 10, minutes: 10, nudge: 15), mode: .rehearsing)
    r.session.setSlide(1, total: 10)
    r.at(200)
    check(r.take().isEmpty && r.session.pace == nil, "a rehearsal is never nudged")
}

// MARK: time cues

do {
    let r = Rig(evenTalk(slides: 0, minutes: 5, nudge: 0, cues: [2, 1, 10]))
    r.at(1)
    check(r.take().isEmpty, "a cue longer than the talk is ignored")
    r.at(179)
    check(r.take().isEmpty, "no cue before two minutes left")
    r.at(180)
    check(r.take() == [[60, 60]], "soft taps at two minutes left: one short tap a minute")
    r.at(200)
    check(r.take().isEmpty, "a cue fires once")
    r.at(240)
    check(r.take() == [[60]], "one short tap at one minute left")
    r.at(300)
    check(r.take() == [timeUp], "one drawn-out soft tap when time is up")
    r.at(400)
    check(r.take().isEmpty, "time up fires once")
}

// MARK: rehearsal by presses of Next

do {
    var t = Talk()
    t.targetMinutes = 40.0 / 60
    t.steps = [10, 20, 30]
    t.rehearsedDuration = 40
    t.nudgeSeconds = 0
    let r = Rig(t)
    check(r.session.plan?.count == 4 && r.session.plan?.bySlide == false, "a press rehearsal has one position per press, plus the first")
    r.at(5)
    r.session.advance()
    check(near(r.session.pace, -5), "pressing Next at 0:05 when rehearsed at 0:10 is 5 s ahead")
    r.at(25)
    check(near(r.session.pace, 5), "still on step 2 at 0:25 when rehearsed until 0:20 is 5 s behind")
    t.targetMinutes = 80.0 / 60
    check(near(t.leave(0), 20), "scaling to the target stretches the rehearsal")
}

// MARK: the clock

do {
    let r = Rig(nil, armed: true)
    check(r.session.armed && !r.session.running, "an armed session waits")
    r.at(30)
    check(near(r.session.elapsed, 0), "no time passes while armed")
    r.session.advance()
    check(r.session.running && r.session.step == 1, "the first press starts the clock and counts")
    r.at(40)
    check(near(r.session.elapsed, 10), "the clock runs from the first press")
    r.session.toggleClock()
    r.at(100)
    check(near(r.session.elapsed, 10), "a paused clock holds")
    r.session.toggleClock()
    r.at(105)
    check(near(r.session.elapsed, 15), "and resumes from where it stopped")
}

do {
    let r = Rig(nil, armed: true)
    r.session.setSlide(7, total: nil)             // the editor's selection, before presenting
    r.session.setSlide(1, total: 30, presenting: true)     // present mode opens on slide 1
    r.at(20)
    check(r.session.armed, "opening present mode does not start the clock")
    r.session.setSlide(2, total: 30, presenting: true)     // moved on with the keyboard, not the remote
    check(r.session.running, "the first change of slide while presenting starts the clock")
    r.at(50)
    check(near(r.session.elapsed, 30), "and the clock counts from that change")
}

// MARK: run records

do {
    let r = Rig(nil, mode: .rehearsing)
    r.session.setSlide(1, total: 9)
    r.at(10); r.session.setSlide(2, total: 9)
    r.at(25); r.session.setSlide(4, total: 9)
    r.at(30)
    let run = r.session.stop()
    check(run.bySlide && run.steps.count == 3, "a rehearsal with slide numbers is stored per slide")
    check(near(run.steps[0], 10) && near(run.steps[1], 25) && near(run.steps[2], 25), "a skipped slide takes no time")
    check(run.slideSeconds.count == 4 && near(run.slideSeconds[0], 10) && near(run.slideSeconds[1], 15)
          && near(run.slideSeconds[2], 0) && near(run.slideSeconds[3], 5), "time on each slide is recorded")
    check(near(run.duration, 30), "the run knows how long it was")
}

do {
    let r = Rig(nil, mode: .rehearsing)
    r.at(4); r.session.advance()
    r.at(9); r.session.advance()
    r.at(12)
    let run = r.session.stop()
    check(!run.bySlide && run.steps.count == 2, "without slide numbers the rehearsal is stored per press")
    check(run.slideSeconds.count == 3 && near(run.slideSeconds[0], 4) && near(run.slideSeconds[1], 5) && near(run.slideSeconds[2], 3),
          "time between presses is recorded")
}

do {
    let r = Rig(evenTalk(slides: 3, minutes: 3))
    r.session.setSlide(1, total: 3)
    r.at(100); r.session.setSlide(2, total: 3)
    r.at(110); r.session.setSlide(1, total: 3)
    r.at(120)
    let run = r.session.stop()
    check(near(run.slideSeconds[0], 110) && near(run.slideSeconds[1], 10), "going back adds to the time on that slide")
    check(run.planSeconds == [60, 60, 60], "the plan is saved with the run")
}

// MARK: the timeline of a run

do {
    let r = Rig(nil, mode: .rehearsing, armed: true)
    r.session.setSlide(3, total: 20)
    r.at(8)
    r.session.startClock()
    r.at(20); r.session.setSlide(4, total: 20)
    r.at(26); r.session.toggleClock()             // pause: the wall clock keeps going
    r.at(40); r.session.toggleClock()
    r.at(45); r.session.setSlide(3, total: 20)
    r.at(50)
    let run = r.session.stop()
    check(run.events.map { $0.position } == [0, 2, 3, 2], "every change of slide is on the timeline, with the return")
    check(near(run.events[2].t, 20) && near(run.events[3].t, 45), "timeline times are wall-clock, not talk-clock")
    check(near(run.clockStart, 8) && near(run.wallDuration, 50), "the run knows when the clock started and how long the session was")
    check(near(run.duration, 28), "the paused time is not on the talk clock")
}

// MARK: words to slides

func word(_ t: Double, _ text: String) -> SpokenWord { SpokenWord(t: t, end: t + 0.3, text: text) }

do {
    var run = RunRecord()
    run.positionsAreSlides = true
    run.events = [RunEvent(t: 0, position: 0), RunEvent(t: 30, position: 1), RunEvent(t: 50, position: 0)]
    run.clockStart = 10
    run.wallDuration = 70
    run.audioOffset = 2                           // the recording began 2 s into the session
    run.slideSeconds = [40, 20]
    run.planSeconds = [30, 30]
    run.duration = 60
    run.talkName = "Test"
    let words = [word(1, "Testing."), word(9, "Hello"), word(20, "um,"), word(27.9, "one."), word(28.1, "Two"), word(40, "you"), word(40.4, "know"), word(49, "back"), word(66, "end.")]
    let stays = Report.slices(run: run, words: words)
    check(stays.map { $0.position } == [0, 0, 1, 0], "the first slide is split where the clock started")
    check(stays[0].beforeClock && !stays[1].beforeClock, "words before the clock are kept apart")
    check(stays.map { $0.text } == ["Testing.", "Hello um, one.", "Two you know", "back end."], "each word lands on the slide that was up when it was said")
    check(near(stays[2].from, 28) && near(stays[2].to, 48), "slide times are shifted by the recording's late start")
    check(Report.fillers(in: words) == 2, "um and \"you know\" count as fillers")
    let md = Report.markdown(run: run, words: words, model: "test")
    check(md.contains("### Slide 1 (0:08 to 0:28, budget 0:30)") && md.contains("### Slide 1, again (0:48 to 1:08, budget 0:30)"), "the notes head each stay with its times")
    check(md.contains("### Before the clock started (slide 1)"), "the notes keep the warm-up separate")
    check(md.contains("| 1 | 0:40 | 0:30 | +0:10 | 5 | 8 | 1 |"), "the table gives time, budget, words, pace and fillers per slide")
    check(!md.contains("\u{2014}"), "the notes use no em dashes")
    let plain = Report.markdown(run: run, words: nil)
    check(plain.contains("| 1 | 0:40 | 0:30 | +0:10 |") && !plain.contains("What was said"), "without a transcript the notes still give the timings")
}

do {
    var run = RunRecord()
    run.events = [RunEvent(t: 0, position: 0), RunEvent(t: 10, position: 1)]
    run.clockStart = 0
    run.wallDuration = 20
    let stays = Report.slices(run: run, words: [word(8, "the"), word(9, "end."), word(9.7, "Going"), word(10.2, "back"), word(11, "now.")])
    check(stays.map { $0.text } == ["the end.", "Going back now."], "a sentence that starts just before a slide change goes with the new slide")
    let kept = Report.slices(run: run, words: [word(8, "almost"), word(9.7, "done"), word(10.2, "here.")])
    check(kept.map { $0.text } == ["almost done", "here."], "a word in the middle of a sentence stays where it was heard")
}

do {
    let json = #"{"transcription":[{"text":" Hi there, milliliters","tokens":[{"text":"[_BEG_]","offsets":{"from":0,"to":0}},{"text":" Hi","offsets":{"from":20,"to":130}},{"text":" there","offsets":{"from":260,"to":540}},{"text":",","offsets":{"from":540,"to":560}},{"text":" mill","offsets":{"from":5890,"to":6150}},{"text":"ilit","offsets":{"from":6150,"to":6350}},{"text":"ers","offsets":{"from":6440,"to":6630}},{"text":" [BLANK_AUDIO]","offsets":{"from":7000,"to":7100}}]}]}"#
    let words = Whisper.words(from: json.data(using: .utf8)!)
    check(words.map { $0.text } == ["Hi", "there,", "milliliters"], "Whisper's tokens are joined into words, and its noise labels dropped")
    check(near(words[2].t, 5.89) && near(words[2].end, 6.63), "a word runs from its first token to its last")
}

do {
    var run = RunRecord()
    run.positionsAreSlides = true
    run.events = [0.0, 10, 11, 12, 13].enumerated().map { RunEvent(t: $1, position: $0) }
    run.clockStart = 0
    run.wallDuration = 30
    run.slideSeconds = [10, 1, 1, 1, 17]
    let md = Report.markdown(run: run, words: [word(2, "Start."), word(10.2, "flipping"), word(11.2, "past"), word(12.2, "these."), word(15, "Here.")])
    check(md.contains("### Moving through slides 2 to 4 (0:10 to 0:13)\n\nflipping past these."), "words said while flipping through slides are kept as one passage")
    check(md.contains("### Slide 1 (0:00 to 0:10)") && md.contains("### Slide 5 (0:13 to 0:30)"), "and the slides either side keep their own headings")
}

// MARK: feedback after the talk

do {
    let r = Rig(evenTalk(slides: 3, minutes: 3, nudge: 15, cues: [1]))
    r.session.setSlide(1, total: 9, presenting: true)
    r.at(60); r.session.setSlide(2, total: 9, presenting: true)
    r.at(120); r.session.setSlide(3, total: 9, presenting: true)
    check(!r.session.feedback, "reaching the last slide of the talk does not end it")
    r.at(170)
    _ = r.take()
    r.session.setSlide(2, total: 9, presenting: true)       // someone asks to go back
    check(r.session.feedback && !r.session.running, "leaving the last slide ends the talk")
    check(r.take() == [short], "with two short buzzes")
    r.at(400); r.session.setSlide(7, total: 9, presenting: true)
    r.at(500)
    check(near(r.session.elapsed, 170) && r.take().isEmpty && r.session.pace == nil, "the talk clock is frozen and nothing buzzes during feedback")
    check(near(r.session.feedbackElapsed, 330), "the feedback has its own clock")
    let run = r.session.stop()
    check(near(run.duration, 170) && near(run.talkEnd, 170) && near(run.wallDuration, 500), "the run keeps the talk length and when the feedback began")
    check(run.slideSeconds.count == 3 && near(run.slideSeconds[2], 50) && near(run.slideSeconds[1], 60), "time per slide counts the talk only")
    check(run.events.map { $0.position } == [0, 1, 2, 1, 6], "slide changes during feedback are still on the timeline")
}

do {
    let r = Rig(evenTalk(slides: 3, minutes: 3))
    r.session.setSlide(1, total: 9, presenting: true)
    r.at(50); r.session.setSlide(5, total: 9, presenting: true)     // straight to a backup slide
    check(r.session.feedback, "going past the last slide of the talk ends it too")
    r.at(80); r.session.resumeTalk()
    r.at(100)
    check(!r.session.feedback && r.session.running && near(r.session.elapsed, 70), "an early end can be undone, and the gap is not counted")
    let none = Rig(nil)
    none.at(30); none.session.endTalk()
    check(none.session.feedback, "the talk can be ended by hand when there is no plan")
}

do {
    var run = RunRecord()
    run.positionsAreSlides = true
    run.events = [RunEvent(t: 0, position: 0), RunEvent(t: 30, position: 1), RunEvent(t: 70, position: 5),
                  RunEvent(t: 71, position: 4), RunEvent(t: 72, position: 0), RunEvent(t: 90, position: 1)]
    run.clockStart = 0
    run.talkEnd = 50
    run.wallDuration = 120
    run.duration = 50
    run.slideSeconds = [30, 20]
    let words = [word(5, "Intro."), word(35, "Method."), word(55, "Any"), word(56, "questions?"), word(70.2, "Go"), word(71.2, "back"),
                 word(73, "to"), word(74, "one."), word(80, "Bigger"), word(81, "font."), word(95, "Cut"), word(96, "this.")]
    let stays = Report.slices(run: run, words: words)
    check(stays.filter { $0.afterTalk }.first?.text == "Any questions?" && stays.filter { !$0.afterTalk }.last?.text == "Method.", "the slide that was up when the talk ended is split there")
    let md = Report.markdown(run: run, words: words)
    check(md.contains("## Feedback after the talk, by slide"), "the notes have a feedback section")
    check(md.contains("### Slide 1 (0:20 of discussion)\n\n- 1:10: Go back to one. Bigger font."), "words said while paging back go with the slide the paging ends on")
    check(md.contains("### Slide 2 (0:50 of discussion)\n\n- 0:50: Any questions?\n- 1:30: Cut this."), "remarks on the same slide are listed together, each with its time")
    check(md.contains("| 2 | 0:20 | 1 |") || md.contains("| 2 | 0:20 |"), "the per-slide table counts the talk only")
    check(!md.components(separatedBy: "## Feedback")[0].contains("Bigger font"), "feedback is kept out of the talk's own transcript")
}

// MARK: Cohere Transcribe's output

do {
    let printed = """
    audio: a.wav
      duration:   60.000 s
    run: ok
    text: together because, uh, they're being measured.
    segments: 1
      [   0.00 ->   34.80] together because, uh, they're being measured.
    words: 6
      [   0.23 ->    0.56] together
      [   0.56 ->    0.96] because,
      [   1.10 ->    1.20] uh,
      [   2.56 ->    2.76] they're
      [   2.76 ->    3.06] being
      [3601.07 -> 3601.48] measured.
    timing: 1.2 s
    """
    let words = Cohere.words(from: printed)
    check(words.map { $0.text } == ["together", "because,", "uh,", "they're", "being", "measured."], "words are read from transcribe-cli's listing, and the segment lines are not")
    check(near(words[0].t, 0.23) && near(words[0].end, 0.56) && near(words[5].t, 3601.07), "each word keeps its times")
    check(Report.fillers(in: words) == 1, "a filler written with a comma still counts")
    check(Cohere.words(from: "run: ok\ntext: \nwords: 0\n").isEmpty, "a silent recording gives no words")

    var run = RunRecord()
    run.positionsAreSlides = true
    run.events = [RunEvent(t: 0, position: 0)]
    run.clockStart = 0
    run.wallDuration = 60
    run.duration = 60
    run.slideSeconds = [60]
    let md = Report.markdown(run: run, words: Array(words.prefix(5)), model: "Cohere Transcribe 2 Nano")
    check(md.contains("- Transcript: Cohere Transcribe 2 Nano, 5 words in all.") && md.contains("verbatim") && !md.contains("Whisper"),
          "the notes name the model that wrote them, and say its filler count is a real one")
}

// MARK: who is speaking

do {
    let json = #"{"file": "a.wav", "segments": [{"start": 60.0, "end": 70.0, "speaker": 0}, {"start": 0.0, "end": 12.0, "speaker": 2}, {"start": 10.0, "end": 50.0, "speaker": 1}, {"start": 50.5, "end": 58.0, "speaker": 0}, {"start": 58.2, "end": 59.0, "speaker": 3}, {"start": 5, "end": 5, "speaker": 9}]}"#
    let turns = Speakers.turns(from: json.data(using: .utf8)!)
    check(turns.count == 5 && turns.map { $0.voice } == [2, 1, 0, 3, 0], "turns are read from nemo-speech's output, in order of time, and empty ones are dropped")

    // Voice 2 chats before the talk, voice 1 gives the talk, voice 0 has most to say afterwards.
    let words = [word(1, "Ready?"), word(11.8, "Welcome."), word(20, "First"), word(30, "point."), word(51, "Why"), word(52, "that"),
                 word(53, "figure"), word(54, "there?"), word(58.4, "Yes."), word(59.1, "Hmm."), word(61, "And"), word(62, "why"), word(63, "blue?")]
    let named = Speakers.label(words, turns: turns, talk: 10...50)
    check(named.map { $0.speaker ?? "" } == ["Voice 4", "Presenter", "Presenter", "Presenter", "Voice 2", "Voice 2", "Voice 2", "Voice 2", "Voice 3",
                                               "Voice 3", "Voice 2", "Voice 2", "Voice 2"],
          "the presenter is the voice of the talk, not the one who says most, and a word between turns goes to the nearest")
    check(Speakers.counts(named).map { $0.name } == ["Presenter", "Voice 2", "Voice 3", "Voice 4"] && Speakers.counts(named)[1].words == 7,
          "voices are listed presenter first, then by how much they say")
    check(Speakers.label(words, turns: turns, talk: nil).first { $0.t == 51 }?.speaker == "Presenter", "with no talk, the voice that says most leads")
    check(Speakers.label(words, turns: [], talk: nil) == words, "no turns, no labels")
    check(Speakers.lines(named).map { $0.text } == ["Ready?", "Welcome. First point.", "Why that figure there?", "Yes. Hmm.", "And why blue?"]
          && near(Speakers.lines(named)[2].at, 51), "words are gathered into one line per voice in turn")
    check(Speakers.script(Array(named[1...3])) == "Welcome. First point.", "a passage that is all the presenter stays plain text")
    check(Speakers.script(Array(named[0...1])) == "**Voice 4:** Ready?\n\n**Presenter:** Welcome.", "a passage with another voice names each one")
}

do {
    // One person talks from 0 to 20 s. The model hears a listener for a moment at 4 s, in
    // the middle of a sentence, and again at 10 s, after a full stop.
    let turns = [VoiceTurn(start: 0, end: 3.9, voice: 0), VoiceTurn(start: 3.9, end: 4.4, voice: 1), VoiceTurn(start: 4.4, end: 9.9, voice: 0),
                 VoiceTurn(start: 9.9, end: 10.4, voice: 1), VoiceTurn(start: 10.4, end: 20, voice: 0)]
    let words = [word(1, "You"), word(2, "need"), word(3, "to"), word(4, "pick"), word(5, "a"), word(6, "storyline."),
                 word(10, "Okay."), word(11, "And"), word(12, "sequence"), word(13, "them.")]
    let named = Speakers.label(words, turns: turns, talk: nil)
    check(named[3].speaker == "Presenter", "a word in the middle of a sentence stays with the sentence")
    check(named[6].speaker == "Voice 2" && named[7].speaker == "Presenter", "a word after a full stop can be someone else's")
    // The same sounds, written by Whisper with no punctuation: nothing says where sentences end.
    let bare = words.map { w -> SpokenWord in var w = w; w.text = w.text.lowercased().trimmingCharacters(in: .punctuationCharacters); return w }
    check(Speakers.label(bare, turns: turns, talk: nil)[3].speaker == "Voice 2", "without punctuation to go by, the model's turns are taken as they are")
}

do {
    var run = RunRecord()
    run.positionsAreSlides = true
    run.events = [RunEvent(t: 0, position: 0), RunEvent(t: 30, position: 1), RunEvent(t: 90, position: 1)]
    run.clockStart = 0
    run.talkEnd = 50
    run.wallDuration = 120
    run.duration = 50
    run.slideSeconds = [30, 20]
    func said(_ t: Double, _ text: String, _ who: String = "Presenter") -> SpokenWord { SpokenWord(t: t, end: t + 0.3, text: text, speaker: who) }
    let words = [said(5, "Intro."), said(12, "Louder!", "Voice 2"), said(13, "Sorry."), said(35, "Method."),
                 said(55, "Any", "Presenter"), said(56, "questions?", "Presenter"), said(60, "Cut", "Voice 2"), said(61, "this.", "Voice 2"), said(62, "Okay.", "Presenter")]
    let md = Report.markdown(run: run, words: words)
    check(md.contains("- Voices: Presenter 6 words, Voice 2 3 words."), "the notes say how much each voice spoke")
    check(md.contains("- Words: 3,") && md.contains("| 1 | 0:30 | 2 |"), "words and pace count the presenter's own words, not the room's")
    check(md.contains("**Presenter:** Intro.\n\n**Voice 2:** Louder!\n\n**Presenter:** Sorry."), "an interruption during the talk is shown as turns")
    check(md.contains("\n\nMethod.\n"), "a slide where only the presenter speaks reads as before")
    check(md.contains("- 0:55 **Presenter:** Any questions?\n- 1:00 **Voice 2:** Cut this.\n- 1:02 **Presenter:** Okay."), "the feedback is set out one voice at a time, each with its time")
    check(!md.contains("does not tell voices apart"), "the warning about voices goes when they are told apart")

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spot-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    run.folder = folder.path
    RunFolder.save(run, words: words.map { SpokenWord(t: $0.t, end: $0.end, text: $0.text) }, model: "test")
    check(!RunFolder.voiced(folder) && RunFolder.words(folder)?.words.first?.speaker == nil, "a plain transcript is not marked as having voices")
    RunFolder.save(run, words: words, model: "test")
    check(RunFolder.voiced(folder) && RunFolder.words(folder)?.words.map { $0.speaker ?? "" }.prefix(3) == ["Presenter", "Voice 2", "Presenter"],
          "voices are kept in the transcript file and read back")
    var voices = words
    voices[0].text = "\"voices\""
    RunFolder.save(run, words: voices.map { SpokenWord(t: $0.t, end: $0.end, text: $0.text) }, model: "test")
    check(!RunFolder.voiced(folder), "a word that happens to be \"voices\" does not mark the transcript")
}

// MARK: panels on a slide

/// A mask drawn from rows of text: "#" is content, anything else background.
func mask(_ rows: [String]) -> ContentMask {
    ContentMask(width: rows[0].count, height: rows.count, content: rows.flatMap { $0.map { $0 == "#" } })
}

do {
    // Two figures side by side, and a caption a little way under the left one.
    let m = mask([
        "..............................",
        "..####......#######...........",
        "..####......#######...........",
        "..####......#.....#...........",
        "..####......#######...........",
        "..............................",
        "..............................",
        "..............................",
        "..##.##.###...................",
        "..............................",
    ])
    check(m.count(0, 0, 30, 10) == 16 + 7 * 3 + 2 + 7, "the mask counts content in a box")
    check(Panels.block(in: m, x: 3, y: 2, gap: 2) == PixelBox(x0: 2, y0: 1, x1: 6, y1: 5), "a panel is the block of content around the pointer")
    check(Panels.block(in: m, x: 14, y: 3, gap: 2) == PixelBox(x0: 12, y0: 1, x1: 19, y1: 5), "pointing at the hollow of a figure still finds the figure")
    check(Panels.block(in: m, x: 8, y: 2, gap: 2) == PixelBox(x0: 2, y0: 1, x1: 6, y1: 5), "pointing at the white beside a panel finds the nearest one")
    check(Panels.block(in: m, x: 3, y: 8, gap: 2) == PixelBox(x0: 2, y0: 8, x1: 11, y1: 9), "a line of text is one block, spaces between words and all")
    check(Panels.block(in: m, x: 3, y: 8, gap: 1) == PixelBox(x0: 2, y0: 8, x1: 4, y1: 9), "a finer setting picks out a single word")
    check(Panels.block(in: m, x: 3, y: 2, gap: 7) == PixelBox(x0: 2, y0: 1, x1: 19, y1: 9), "a coarse setting takes the two figures together, and the caption")
    check(Panels.block(in: mask(["....", "....", "...."]), x: 1, y: 1, gap: 1) == nil, "an empty screen has no panel")
}

do {
    // A heading, a rule under it, then a list whose lines are as far apart as the rule is from the list.
    let m = mask([
        "....................",
        ".##########.........",
        ".##########.........",
        ".##########.........",
        "....................",
        ".##################.",
        "....................",
        "....................",
        "....................",
        "....................",
        ".####.###...........",
        ".####.###...........",
        "....................",
        "....................",
        "....................",
        "....................",
        ".##.#####...........",
        ".##.#####...........",
        "....................",
        "....................",
        "....................",
        "....................",
        ".###.##.............",
        ".###.##.............",
        "....................",
    ])
    check(Panels.block(in: m, x: 3, y: 16, gap: 2) == PixelBox(x0: 1, y0: 10, x1: 9, y1: 24), "the lines of a list join into one block")
    check(Panels.block(in: m, x: 3, y: 2, gap: 2) == PixelBox(x0: 1, y0: 1, x1: 19, y1: 6), "a heading keeps its rule and stops there, though the list is no further off than its own lines are")
    check(Panels.block(in: m, x: 1, y: 16, gap: 1) == PixelBox(x0: 1, y0: 16, x1: 3, y1: 18), "a fine setting picks one word of one line")
}

// MARK: the time check

do {
    let x = Buzz.ten, v = Buzz.five, i = Buzz.one
    check(Buzz.minutes(40 * 60).millis ?? [] == [x, x, x, x], "forty minutes is four long taps")
    check(Buzz.minutes(37 * 60).millis ?? [] == [x, x, x, v], "above ten minutes it rounds to the nearest five")
    check(Buzz.minutes(12 * 60).millis ?? [] == [x], "twelve minutes rounds to ten")
    check(Buzz.minutes(8 * 60 + 10).millis ?? [] == [v, i, i, i], "eight minutes is a medium tap and three short")
    check(Buzz.minutes(5 * 60 + 20).millis ?? [] == [v], "five minutes is one medium tap")
    check(Buzz.minutes(3 * 60 + 40).millis ?? [] == [i, i, i, i], "under ten, minutes are exact, rounded to the nearest")
    check(Buzz.minutes(20).millis ?? [] == [i], "under a minute is one short tap")
    check((0...90).allSatisfy { (Buzz.minutes(Double($0) * 60).millis ?? []).count <= 10 }, "there are never many taps")
}

// MARK: a transcript stuck in a loop

do {
    func say(_ text: String) -> [SpokenWord] { text.split(separator: " ").enumerated().map { word(Double($0.offset), String($0.element)) } }
    let stuck = say("so the film heats up. And you are saying it is reliable. And you are saying it is reliable. And you are saying it is reliable. And you are saying it is reliable. And you are saying it is reliable. Anyway, next slide.")
    check(Whisper.withoutLoops(stuck).map { $0.text }.joined(separator: " ") == "so the film heats up. And you are saying it is reliable. Anyway, next slide.", "a phrase repeated over and over is kept once")
    let real = say("return and leave, return and leave. Yeah. Yeah. Yeah. it goes up, it goes up by six")
    check(Whisper.withoutLoops(real) == real, "ordinary repetition in speech is left alone")
    check(Whisper.withoutLoops(say("no no no no no stop")).map { $0.text } == ["no", "stop"], "a single word said many times over is kept once too")
}

// MARK: cutting silence, keeping time

do {
    // 20 ms frames: 2 s of speech, 5 s of quiet, 1 s of speech, 1 s of quiet (too short to cut), 1 s of speech.
    let loud: Float = -25, hush: Float = -62
    let levels = [Float](repeating: loud, count: 100) + [Float](repeating: hush, count: 250) + [Float](repeating: loud, count: 50)
        + [Float](repeating: hush, count: 50) + [Float](repeating: loud, count: 50)
    let kept = Squeeze.keep(levels: levels, longest: 100, pad: 20)
    check(kept == [0..<120, 330..<500], "a long pause is cut down to a short one, and a short pause is left alone")
    let map = Squeeze.map(kept, frameSeconds: 0.02)
    check(near(map.original(1.0), 1.0) && near(map.original(2.3), 2.3), "times before the cut are unchanged")
    check(near(map.original(2.5), 6.7) && near(map.original(3.0), 7.2), "times after the cut are moved back to where they were")
    check(near(map.original(99), 10.0), "a time past the end stops at the end")
    let quiet = Squeeze.keep(levels: [Float](repeating: hush, count: 200) + [Float](repeating: loud, count: 100), longest: 100, pad: 20)
    check(quiet == [180..<300], "silence at the start is cut too")
    let steady = Squeeze.keep(levels: [Float](repeating: loud, count: 300), longest: 100, pad: 20)
    check(steady == [0..<300], "a recording with no pause is kept whole")
}

// MARK: across runs

do {
    func run(_ secs: [Double]) -> RunRecord {
        var r = RunRecord()
        r.slideSeconds = secs
        r.planSeconds = [60, 60, 60]
        return r
    }
    let rows = Trends.rows([run([50, 90, 0]), run([70, 100, 30]), run([60, 80, 0])])
    check(rows.count == 3 && near(rows[0].median, 60) && near(rows[1].median, 90), "the median time per slide across runs")
    check(near(rows[1].low, 80) && near(rows[1].high, 100) && near(rows[1].over, 30), "with its range, and how far over budget it sits")
    check(rows[2].runs == 1 && rows[2].latest == nil, "a slide only counts for the runs that stayed on it")
    check(near(Trends.median([4, 1, 3, 2]), 2.5), "an even count takes the middle pair")
}

// MARK: traces of the remote

do {
    // Written by hand from the formats in PROTOCOL.md, not captured from a remote: it tests
    // the reading and the replay. Real captures in traces/ are played back below.
    let text = """
    # Spot trace 1
    # what: a hand-written example
    # owned: no
    # next and back: typed by the remote
    # features: 0003=03 1000=05 1a00=09 1b04=08

        0.000  *  Press Next once.
        0.500  <  01 00 4f 00 00 00 00 00
        0.580  <  01 00 00 00 00 00 00 00
        1.000  >  11 ff 08 3b 00 d8 33 00 00 00 00 00 00 00 00 00 00 00 00 00      # route control d8
        1.010  *  owned: yes
        1.500  <  01 00 4f 00 00 00 00 00
        1.500  =  click next
        1.580  <  01 00 00 00 00 00 00 00
        2.000  <  11 ff 08 00 00 d8 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        2.000  =  hold pointer down
        2.010  <  11 ff 08 10 00 0c ff fd 00 00 00 00 00 00 00 00 00 00 00 00
        2.010  =  motion pointer 12 -3
        2.500  <  11 ff 08 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        2.500  =  hold pointer up
        3.000  <  11 ff 08 00 00 df 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        3.000  =  double
        3.100  <  11 ff 08 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
        3.500  <  11 ff 08 3c 00 d8 00 00 00 00 00 00 00 00 00 00 00 00 00 00
    """
    let trace = Trace.parse(text)
    check(trace.features[0x1B04] == 8 && trace.header["owned"] == "no" && trace.lines.count == 18, "a trace's header and lines are read")
    check(trace.lines[1].bytes == [1, 0, 0x4F, 0, 0, 0, 0, 0] && trace.lines[3].kind == .toRemote && trace.lines[3].bytes.count == 20,
          "reports are read as bytes, without the reading after the #")
    let played = Remote.replay(text)
    check(played.got == played.expected && played.got == ["click next", "hold pointer down", "motion pointer 12 -3", "hold pointer up", "double"],
          "played back, a trace gives the same events it recorded: nothing before Spot holds the remote, and no answer to another program's request")

    let f = trace.features
    check(Trace.describe([0x11, 0xFF, 8, 0x00, 0, 0xDA, 0, 0xDF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: false, features: f)
          == "controls down: da (next hold), df (pointer double-click)", "a button report is put into words")
    check(Trace.describe([0x11, 0xFF, 9, 0x1B, 0x00, 0x3C, 60, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: true, features: f)
          == "vibrate 60 ms at strength 60 of 255", "a vibration is given in milliseconds")
    check(Trace.describe([0x11, 0xFF, 8, 0x3B, 0, 0xD8, 0x33, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: true, features: f)
          == "route control d8 (pointer hold), flags 33: sent to software, with raw motion", "a routing request says where the control goes")
    let secret: [UInt8] = [0x11, 0xFF, 3, 0x0B, 3, 0xDE, 0xAD, 0xBE, 0xEF, 0, 2, 1, 2, 3, 4, 5, 6, 0, 0, 0]
    check(Trace.masked(secret, outgoing: false, features: f) == [0x11, 0xFF, 3, 0x0B, 3] + [UInt8](repeating: 0, count: 15),
          "the unit's own id never reaches a trace")
    let line = Trace.format(TraceLine(t: 2.01, kind: .fromRemote, bytes: trace.lines[10].bytes), features: f)
    check(Trace.parse(line).lines.first?.bytes == trace.lines[10].bytes && line.hasSuffix("# motion dx 12 dy -3"), "a line written out reads back the same")

    check(Trace.describe([0x11, 0xFF, 1, 0x1B, 0x1A, 0x00, 0x40, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: false, features: [0x0001: 1])
          == "feature 1a00 (PresenterControl), version 1, hidden", "a line of the feature list is put into words")
    check(Trace.describe([0x02, 0x01, 0x00, 0xFB, 0x3F, 0x00, 0, 0], outgoing: false, features: f) == "mouse: left button down, moved -5 3"
          && Trace.describe([0x02, 0, 0, 0, 0, 0, 0, 0], outgoing: false, features: f) == "mouse: no button down", "a mouse report is put into words")
    check(Trace.describe([0x11, 0xFF, 8, 0x3B] + [UInt8](repeating: 0, count: 16), outgoing: false, features: f) == "routing accepted",
          "the remote's empty answer to a routing request is not read as a control")
    check(!Trace.endsHeld(text) && Trace.endsHeld(text + "\n    4.000  <  11 ff 08 00 00 da 00 00 00 00 00 00 00 00 00 00 00 00 00 00")
          && Trace.endsHeld(text + "\n    4.000  <  01 00 4f 00 00 00 00 00"), "a trace that ends with a button or key down is noticed")

    // The recorder keeps what the remote volunteers and what answers Spot (software id 0x0B
    // here), and leaves out what answers another program.
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("spot-trace-test-\(ProcessInfo.processInfo.processIdentifier).txt")
    let recorder = TraceRecorder()
    recorder.start(file, title: "a test", header: [("owned", "no")], features: f, own: 0x0B)
    recorder.report([0x11, 0xFF, 5, 0x0B, 90, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: false)
    recorder.report([0x11, 0xFF, 7, 0x13, 0x4D, 0x79, 0x4D, 0x61, 0x63, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: false)
    recorder.report([0x11, 0xFF, 0xFF, 7, 0x13, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: false)
    recorder.report([0x11, 0xFF, 8, 0x00, 0, 0xD8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], outgoing: false)
    recorder.report(secret, outgoing: false)
    recorder.stop()
    let written = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    try? FileManager.default.removeItem(at: file)
    let kept = Trace.parse(written).lines
    check(kept.filter { $0.kind == .fromRemote }.map { $0.bytes[2] } == [5, 8, 3] && kept.filter { $0.kind == .note }.count == 2
          && !written.contains("4d 79 4d 61 63") && !written.contains("de ad be ef"),
          "a recording keeps Spot's own replies and the remote's news, and leaves out replies to another program")

    // Every captured trace must still decode to what it decoded to when it was captured.
    let captured = ((try? FileManager.default.contentsOfDirectory(atPath: "traces")) ?? []).filter { $0.hasSuffix(".txt") }.sorted()
    for name in captured {
        guard let body = try? String(contentsOfFile: "traces/" + name, encoding: .utf8) else { continue }
        let r = Remote.replay(body)
        check(r.got == r.expected, "traces/\(name) plays back as captured (\(r.expected.count) events)")
    }
}

// MARK: the twin: Spot against a recorded remote

do {
    let twin = Twin(folder: URL(fileURLWithPath: "traces"))
    if twin.isEmpty {
        print("skip  no traces to make a twin from")
    } else {
        let differ = Twin.disagreements(in: twin.traces)
        check(differ.isEmpty, "the twin answers every recorded request as the remote did" + (differ.first.map { ": " + $0 } ?? ""))

        // Spot's own setup, run against the twin.
        let remote = Remote(twin: twin)
        let header = Trace.parse(twin.traces["01-connect"] ?? "").header
        check(remote.connected && remote.battery != nil && remote.firmware == header["firmware"],
              "Spot connects to the twin and reads its battery and firmware (\(remote.firmware))")
        var got: [String] = []
        remote.onDecoded = { got.append($0) }

        check((try? twin.play("09-hold-top-move")) == nil, "the twin refuses a press recorded under other routing")
        remote.setOwned(true)
        check(twin.routing == [0xD8: 0x11, 0xDA: 0x11, 0xDC: 0x11, 0xDF: 0x01, 0xD9: 0, 0xDB: 0],
              "taking the remote routes the three holds with motion and the double-click, and leaves the clicks")
        for name in ["06-next-back", "08-hold-top", "09-hold-top-move", "10-double-click", "11-hold-next-move", "12-hold-back-sweep"] {
            got = []
            let expected = try? twin.play(name)
            check(expected != nil && got == expected, "\(name), pressed on the twin, gives Spot the \(expected?.count ?? 0) events it gave when recorded")
        }
        check((try? twin.play("14-next-back-taken")) == nil && (try? twin.play("02-next-back-builtin")) == nil,
              "presses recorded with the clicks taken, or with nothing taken, are refused while Spot has its usual routing")

        remote.navDiverted = true
        remote.apply()
        got = []
        let taken = try? twin.play("14-next-back-taken")
        check(twin.routing[0xD9] == 0x01 && taken != nil && got == taken && got.prefix(2) == ["click next", "click back"],
              "with the clicks routed to Spot, Next and Back arrive as controls and are still clicks")

        twin.forgetRouting()
        remote.verify()
        check(twin.routing[0xD8] == 0x11 && twin.routing[0xD9] == 0x01, "routing that was lost underneath Spot is written again when it checks")

        remote.setOwned(false)
        got = []
        let builtin = try? twin.play("03-top-button-builtin")
        check(twin.routing.values.allSatisfy { $0 == 0 } && builtin != nil && got.isEmpty,
              "given back, every control is with the remote, and Spot makes nothing of its mouse reports")

        remote.hid.send(twin.features[0x1A00] ?? 0, 1, [0x00, 0x3C, 60])
        check(twin.vibrations.count == 1 && twin.vibrations[0].ms == 60 && twin.vibrations[0].strength == 60, "a vibration reaches the twin in milliseconds")
        check(twin.unanswered.isEmpty, "Spot asked the twin nothing the remote was not recorded answering")
        _ = try? remote.hid.call(0, 0, [0x18, 0x15])
        check(twin.unanswered.count == 1, "a question the remote was never recorded answering gets no answer from the twin")

        // The remote does not always answer just after it wakes. Here it says nothing the
        // first time it is asked where the vibration feature is.
        let sleepy = Twin(traces: twin.traces)
        var lost = 0
        sleepy.deaf = { q in
            guard lost == 0, q[2] == 0, q[3] >> 4 == 0, q[4] == 0x1A, q[5] == 0x00 else { return false }
            lost += 1
            return true
        }
        let late = Remote(twin: sleepy)
        late.buzz(.tick)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(late.connected && lost == 1 && sleepy.vibrations.count == 1 && sleepy.vibrations[0].ms == 232,
              "a vibration still goes out when the remote gave no answer about that feature on connecting")
    }
}

// MARK: saved files

do {
    let old = #"{"id":"0E4B0D09-1209-4EAB-9A5E-000000000001","name":"Old","targetMinutes":7,"cueMinutes":[2],"nudgeSeconds":15,"steps":[],"rehearsedDuration":0,"scaleToTarget":true}"#
    let t: Talk? = lenient(old.data(using: .utf8)!, fallback: Talk())
    check(t?.name == "Old" && t?.targetMinutes == 7 && t?.sections.isEmpty == true && t?.mainSlides == 0,
          "a talk saved by an older build still loads")
}

print(failures == 0 ? "\nall passed" : "\n\(failures) failed")
exit(failures == 0 ? 0 : 1)
