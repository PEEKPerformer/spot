# Spot

A menu-bar app for macOS that replaces Logi Options+ for the Logitech Spotlight presentation
remote. It paces a talk against the slide you are on, taps the remote when you fall behind,
and draws its own pointer, zoom and ink over the slides.

![Spot on a slide: laser, spotlight, full zoom, then a jump from slide 14 back to slide 6, with the remote drawn doing what the hand did](docs/demo.gif)

The recording is Spot itself, on an example deck. The remote underneath is drawn from the
same list of button presses and movements that made the recording
([docs/index.html](docs/index.html), three.js).

## What it does

- **Pacing.** Spot reads the current slide number from the Figma desktop app. Give a talk a
  length and a last slide, or sections with their own minutes, and the clock panel shows how
  far ahead or behind you are and how long the current slide has left. If you reach a
  slide late, the remote gives two soft taps as you press Next, never in the middle of a
  slide. At the minutes-left marks you choose it taps out the minutes left.
- **Slide jump.** "Can you go back to slide 6?" Hold Back and sweep the remote left or right:
  a dial counts through the slide numbers, with the name of the section each is in. Let go
  and the deck goes straight there, with no clicking through. Works in Figma's present mode.
- **Automatic sessions.** Presenting a deck in Figma starts a session. Leaving present mode
  ends it. A talk linked to a deck is picked when you present that deck.
- **Feedback.** When the talk ends, its clock stops and the session carries on through the
  discussion. The notes then give the feedback slide by slide.
- **Review.** After a run, the Review tab shows the time spent on each slide against its
  budget. Across runs of the same talk it shows which slides are long every time and which
  vary most.
- **Recording.** Records what is said during a session. A speech-to-text model running on
  the Mac (Cohere Transcribe, or Whisper) turns the recording into a file that gives what
  was said on each slide, fillers included. With a second model it also says who said it,
  so the questions after a talk are not mixed up with the answers.
- **Pointer.** Hold the top button for a laser dot, spotlight, ring, zoom lens or full-screen
  zoom. The pointer is drawn in an overlay, so the system cursor never moves. Three more
  styles are experimental: a frame that opens a box on part of the slide and covers the rest,
  a line that leaves one band clear, and a crosshair. The frame fits itself to the figure
  or block of text under the pointer.
- **Time check.** Hold Next for a moment with the remote still, and it taps out the minutes
  left: a long tap for each ten, a medium one for five, a short one for each minute.
- **Zoom.** A zoom lens or a full-screen zoom, shown while the top button is held, as live
  video of the screen. A double-click swaps the pointer for the lens, or steps through the
  styles you tick. Hold Next and tilt to change the zoom strength.
- **Ink and blackout.** Hold Next and move to draw. Hold Back to black out the screen.
- **Cursor.** The cursor is hidden while you present. It comes back while you use the mouse
  or trackpad.
- **Do Not Disturb.** A session switches Do Not Disturb on and switches it off at the end, so
  no notification lands on a slide.
- **Clock panel.** Elapsed time, time left, slide and pace, on the screen the audience does
  not see. It is excluded from screen sharing.

Next and Back stay in the remote's built-in arrow-key mode, so slides advance even if Spot is
not running.

<p>
  <img src="docs/clock.png" width="330" alt="The clock panel: 11:42 elapsed, 8:18 left, 0:32 behind on slide 10 of 18">
</p>
<p>
  <img src="docs/review.png" width="400" alt="Review of one run: time on each slide against its budget">
  <img src="docs/trends.png" width="400" alt="Across four runs: which slides run long every time">
</p>

The pictures are of made-up talks and runs. `./shots.sh` makes them again.

## Status

Spot is one person's tool, used for real talks, and shared as it is.

- It has run on one Logitech Spotlight, over Bluetooth, on one Apple silicon Mac with
  macOS 27. Nothing else has been tried.
- Slide numbers come from the Figma desktop app, read through accessibility. With Keynote,
  PowerPoint or a browser it falls back to counting presses of Next.
- The cursor is hidden with a private macOS call (`CGSSetConnectionProperty`). A macOS
  update can break it.
- While you present, Spot stops the Logi Options+ background agent and starts it again
  afterwards. Options+ features for your other Logitech devices pause meanwhile.
- There is no download. You build it, and the build signs it with an identity made on your
  Mac so that macOS keeps its permissions from one build to the next.
- It is not affiliated with Logitech or Figma.

## Requirements

- macOS with the Xcode command-line tools. It is built and used on macOS 27; the zoom
  needs at least macOS 13
- A Logitech Spotlight paired over Bluetooth (USB receiver mode is not supported)
- The Figma desktop app, for slide-based pacing. Other apps fall back to counting presses of
  Next, paced against a rehearsal.

## Install

```sh
./build.sh
./spot install
```

`build.sh` compiles `Spot.app` and signs it with a local self-signed identity. It creates that
identity on the first run (see `make-identity.sh`). `spot install` copies the app to
`/Applications` and adds a LaunchAgent so it starts at login. It has to be `/Applications`:
while a menu-bar manager such as Thaw has anything hidden, macOS 27 does not draw the icon of
an app that runs from anywhere else. Do not start the menu-bar app from a terminal either:
macOS then files its icon under the terminal, for good.

Spot asks for three permissions as it needs them:

| Permission | Needed for |
|------------|------------|
| Input Monitoring | Talking to the remote |
| Accessibility | Reading the slide number from Figma |
| Screen Recording | The two zoom styles |
| Microphone | Recording sessions |

Recent macOS versions list Accessibility under a pane titled "Device Control and Data Access".

macOS lets an app switch a Focus only through the Shortcuts app. The Setup tab builds two
one-step Shortcuts, "Spot Focus On" and "Spot Focus Off", and asks you to add them. Spot
cannot see whether a Focus is already on, so a session that starts with one on ends with it
off.

## Usage

Present a deck in the Figma desktop app and a session starts. To start or stop one by hand,
press Ctrl+Option+P. Press Ctrl+Option+C to show or hide the cursor. Everything else is in the
menu-bar icon and its Settings window. Ctrl+Option+M opens the same menu under the mouse and
Ctrl+Option+S opens Settings, for when a menu-bar manager or the notch hides the icon. The Setup tab shows the state of the three permissions.

On the remote, during a session:

| Action | Result |
|--------|--------|
| Hold Next for 2 seconds | Start the clock |
| Tap Next or Back | Change slide |
| Hold the top button | Pointer |
| Double-click the top button | Swap the pointer for the zoom lens, and back |
| Hold Next and tilt, with the zoom selected | Zoom in or out |
| Hold Next and move, with the pointer selected | Draw |
| Hold Next, keeping still | Tap out the minutes left |
| Hold Back and sweep right or left | Dial a slide and jump to it |
| Hold Back, keeping still | Blackout on or off |
| Leave the last slide of the talk, or Ctrl+Option+E | End the talk and start feedback |

The same binary is a command line for the running app:

```sh
./spot status                 # app, Options+ and remote state
./spot present start          # or: stop
./spot rehearse start         # record a rehearsal; stop saves it
./spot record always          # record every session (on: today only, off)
./spot runs                   # list recorded runs
./spot transcribe             # transcribe the latest one (--whisper or --cohere to pick the model)
./spot voices                 # tell the voices apart in a run that is already transcribed
./spot settings               # open the Settings window
./spot buzz 3                 # vibrate the remote
./spot sim pointer.down       # feed a fake button event, for testing
./spot uninstall
```

The log is `~/Library/Logs/spot.log`. Settings and talks are in
`~/Library/Application Support/Spot/`.

## How the frame finds a panel

A slide is content on a plain background, with gutters of background between its parts. The
frame takes a shrunken copy of the screen, calls the most common colour the background, and
grows a box from the pointer until every side meets a gutter. Sideways the gutter has to be
a set width (the "Fit detail" setting). Up and down it depends on what is either side of the
gap, so that the lines of a list join into one block while a heading stays apart from what
is under it. Holding Next and moving the remote resizes the frame by hand from wherever it
fitted.

## Recorded runs

Switch recording on in Settings, Presenting, in the menu, or with `spot record on`. While it
is on, every session is recorded from the default microphone. It switches itself off the next
day, unless you keep it on (`spot record always`). The microphone hears everyone in the room
and anyone on a call's speakers; whether to record them is yours to decide.

Each run gets a folder in `~/Library/Application Support/Spot/Runs`:

| File | Content |
|------|---------|
| `audio.m4a` | The recording, from the start of the session |
| `run.json` | Time per slide, the plan, and when each slide came up |
| `rehearsal.md` | A table of time, budget, words and pace per slide, then what was said on each slide in order |
| `transcript.json` | Every word with its time, its slide and, when the voices are told apart, its speaker |

The last two need a transcript. Transcription is a separate step: press Transcribe in the
Review tab, run `spot transcribe`, or tick the option to do it after every practice run.
Everything runs on the Mac. There are two models to do it with.

**Cohere Transcribe 2 Nano** is the one Spot uses when it is set up:

```sh
brew install cmake
./get-cohere.sh
```

The script builds [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp)'s
command-line program and downloads the model (940 MB), both into
`~/Library/Application Support/Spot`. An hour of audio takes a little over a minute.

**Whisper** is the fallback, and what Spot used before:

```sh
brew install whisper-cpp
./get-whisper-model.sh
```

Settings > Presenting has the choice; "Automatic" means Cohere when it is there. On an
hour-long recording of a talk and the discussion after it, the differences were:

| | Cohere Transcribe 2 Nano | Whisper large-v3-turbo |
|---|---|---|
| Time | 76 s | about 4 min |
| "um" and "uh" written down, in a 37-minute talk | 256 | 9 |
| Words timed where nobody was speaking | none | 6 in 100 |
| People far from the microphone | punctuated sentences | long runs without punctuation, some words dropped |
| Rare technical words | sometimes split ("Hexa cosine") | a little better ("hexacosane") |
| A hint about the subject | not possible | a prompt |

So a filler count from Whisper is far too low, and one from Cohere is close to real. The
large Cohere model (2B) wrote nearly the same words as the Nano, took four times as long on
a 16 GB Mac, and once repeated one syllable for 21 seconds, so the script does not fetch it.

Spot knows the second each slide changed, so a word's time says which slide it was spoken on.

### Feedback after the talk

The talk ends when you leave its last slide, in either direction, or when you press
Ctrl+Option+E (press it again if that was too early). From then on nothing buzzes, the talk's
clock is frozen, and slide changes are still noted. The session also survives leaving Figma's
present mode, and ends by itself after 15 minutes without a slide change.

`rehearsal.md` then has a section "Feedback after the talk, by slide": every remark filed
under the slide that was up, with its time in the recording. Words said while paging to a
slide go with the slide the paging stops on.
Whisper's word times are good to a few tenths of a second; Cohere's are tighter.

### Who said what

Neither speech-to-text model tells voices apart. A second model does: NVIDIA's Nemotron 3 Diarization,
run on the Mac by the `nemo-speech` program. It is optional. Install it once:

```sh
curl -fsSL https://github.com/NVIDIA/NeMo-Speech.cpp/raw/main/scripts/install.sh | sh
```

From then on every transcription also tells the voices apart (the Setup tab shows whether
the program was found, and Settings > Presenting has the switch). It adds about 15 seconds
for an hour of audio; the first use fetches a 100 MB model. For a run transcribed earlier,
press Label Voices in the Review tab or run `spot voices`.

The presenter is the voice that talks most while the talk's clock is running. The others are
"Voice 2", "Voice 3" and so on, in order of how much they say; Spot does not put names to
them. In `rehearsal.md`:

- words, pace and fillers count the presenter's own words;
- a slide where someone else spoke is set out as turns, each with its voice;
- the feedback after the talk has one line per voice in turn, each with its time.

The labels are a model's guess. Long turns are reliable. A reply of a word or two, and the
point where one person stops and another starts, are often wrong. Spot keeps a stray word in
the middle of a sentence with the rest of the sentence, where the transcript's punctuation
shows where sentences end.

`diarize.py` is a second opinion with a different model (pyannote Community-1). It is much
slower and needs a Hugging Face account:

```sh
uv run --python 3.12 --with 'pyannote.audio>=4.0.4' --with soundfile diarize.py "<run folder>"
```

It writes `speakers.md` and `speakers.json` next to Spot's own files and changes neither.
On two recordings the two models agreed on 97% and 91% of the words.

## How it shares the remote with Logi Options+

Options+ cannot ignore a single device, and button events do not reach a second program
reliably while it runs. So Spot stops the Options+ agent when a session starts and starts it
again when the session ends. Options+ features for other Logitech devices pause during a
session. Taking over takes about 5 seconds.

The remote drops its Bluetooth link after about five idle minutes. Spot pings it every 45
seconds during a session to keep the link up.

## Tests

```sh
./test.sh
```

The tests cover the pacing logic (plans, ahead and behind, buzz rules, run records), the
practice reports (words to slides, the notes, trends) and the panel finder. They run on a fake clock and need no
remote.

## Source layout

| File | Content |
|------|---------|
| `Sources/Remote.swift` | HID++ 2.0 transport, button and motion events, vibration, cursor hiding, Options+ start and stop |
| `Sources/Figma.swift` | Reads the slide number, deck and sections from Figma through the accessibility tree |
| `Sources/Session.swift` | The clock, the pacing plan, buzz cues |
| `Sources/Focus.swift` | Do Not Disturb through the Shortcuts app |
| `Sources/Recorder.swift` | Microphone recording, and running the speech-to-text and voice models |
| `Sources/Report.swift` | Words to slides, the readable notes, trends across runs |
| `Sources/Speakers.swift` | Words to voices |
| `Tests/main.swift` | Tests for the pacing logic |
| `Sources/Showcase.swift` | Draws the pictures in `docs/` on made-up data (`./shots.sh`) |
| `docs/index.html`, `tools/render.cjs` | The demo page with the remote in three.js, and the script that turns it into `docs/demo.gif` |
| `diarize.py` | A second opinion on who is speaking (Python, pyannote) |
| `Sources/Overlay.swift` | Pointer styles, zoom, ink, blackout, screen capture |
| `Sources/Panels.swift` | Finds the figure or text block under the pointer |
| `Sources/Views.swift` | Clock panel, Settings window and run review (SwiftUI) |
| `Sources/App.swift` | Menu bar, hot keys, wiring |
| `Sources/Core.swift` | Settings, talks, persistence |
| `Sources/main.swift` | Command line |
| `hidpp.py`, `probe.py`, `rawlog.py` | Python tools for exploring the remote's protocol |

The protocol notes measured on the remote (control ids, report formats, vibration command) are
in the header comment of `Sources/Remote.swift`.

## License

MIT. See [LICENSE](LICENSE). The demo page carries a copy of three.js in `docs/vendor`,
under its own MIT license.
