# Spot

A menu-bar app for macOS that takes over the Logitech Spotlight presentation remote from Logi
Options+ while you give a talk. During the talk it reads the slide number from Figma to keep
you on time, and draws the pointer and zoom itself. Afterwards it can tell you how long each
slide took and what you said on it.

![Spot on a slide: laser, spotlight, full zoom, then a jump from slide 14 back to slide 6, with the remote drawn doing what the hand did](docs/demo.gif)

The slides in the recording are an example deck; the pointer, zoom and slide dial are Spot.
[docs/index.html](docs/index.html) is the same demo as a page.

## What it does

### During a talk

- Spot reads the current slide number from the Figma desktop app. Give a talk a length and a
  last slide, or sections with their own minutes, and the clock panel shows how far ahead or
  behind you are and how long the current slide has left.
- If you reach a slide late, the remote gives two soft taps as you press Next. It does not
  tap while you are in the middle of a slide. At the minutes-left marks you choose, it taps
  out the minutes left.
- To go back to a slide someone asks about, hold Back and sweep the remote left or right. A
  dial counts through the slide numbers and names the section each is in. Let go and the
  deck goes to that slide directly; you do not click through the ones in between. This
  needs Figma's present mode.
- Hold Next for a moment with the remote still and it taps out the minutes left: a long tap
  for each ten, a medium one for five, a short one for each minute.
- Presenting a deck in Figma starts a session and leaving present mode ends it. A talk
  linked to a deck is picked when you present that deck.
- A session hides the cursor, which comes back while you use the mouse or trackpad, and
  switches Do Not Disturb on until the session ends.
- The clock panel shows elapsed time, time left, slide and pace on the screen the audience
  does not see. Screen sharing leaves it out.

Next and Back stay in the remote's built-in arrow-key mode, so slides advance even if Spot is
not running.

<p>
  <img src="docs/clock.png" width="330" alt="The clock panel: 11:42 elapsed, 8:18 left, 0:32 behind on slide 10 of 18">
</p>

### The pointer

- Hold the top button for a laser dot, spotlight, ring, zoom lens or full-screen zoom. Spot
  draws the pointer in an overlay and leaves the system cursor where it was.
- The two zooms show live video of the screen while the button is held. Hold Next and tilt
  to change the strength.
- A double-click swaps the pointer for the zoom lens, or steps through the styles you tick.
- Hold Next and move to draw on the slide. Hold Back, keeping still, to black out the screen.
- Three more styles are experimental: a frame that opens a box on part of the slide and
  covers the rest, a line that leaves one band clear, and a crosshair. The frame fits itself
  to the figure or block of text under the pointer.

### After a talk

- When the talk ends, its clock stops and the session carries on through the discussion.
- The Review tab shows the time spent on each slide against its budget. Across runs of the
  same talk it shows which slides are long every time and which vary most.
- Spot can record the session. A speech-to-text model on the Mac (Cohere Transcribe or
  Whisper) turns the recording into notes of what was said on each slide, with the "um"s
  left in. A second model labels who is speaking, which keeps the questions after a talk
  apart from the answers.

<p>
  <img src="docs/review.png" width="400" alt="Review of one run: time on each slide against its budget">
  <img src="docs/trends.png" width="400" alt="Across four runs: which slides run long every time">
</p>

The pictures show made-up talks and runs.

## Status

Spot was written for one person's talks, and that is all the testing it has had.

- It has only been run on one Logitech Spotlight, over Bluetooth, on one Apple silicon Mac
  with macOS 27.
- Slide numbers come from the Figma desktop app, read through accessibility. With Keynote,
  PowerPoint or a browser, Spot falls back to counting presses of Next.
- Spot hides the cursor with a private macOS call (`CGSSetConnectionProperty`), which a
  macOS update can break.
- While you present, Spot stops the Logi Options+ background agent and starts it again
  afterwards. Options+ features for your other Logitech devices pause in between.
- The download is signed with the author's own certificate. It has no Apple Developer ID
  and is not notarized, so macOS will not open it until you allow it.
- Spot is not affiliated with Logitech or Figma.

## Requirements

- An Apple silicon Mac. Spot is built and used on macOS 27; the zoom needs at least macOS 13
- A Logitech Spotlight paired over Bluetooth (USB receiver mode is not supported)
- The Figma desktop app, for slide-based pacing. Other apps fall back to counting presses of
  Next, paced against a rehearsal.

## Install

### Download

Get `Spot-<version>.zip` from the [releases](https://github.com/PEEKPerformer/spot/releases),
unzip it and move `Spot.app` to `/Applications`. Then, in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/Spot.app   # allow an app macOS could not check
/Applications/Spot.app/Contents/MacOS/spot install     # start it now and at every login
```

### Build it yourself

This needs the Xcode command-line tools.

```sh
./build.sh
./spot install
```

`build.sh` compiles `Spot.app` and signs it with a local self-signed identity. It creates that
identity on the first run (see `make-identity.sh`), and macOS then keeps the app's
permissions from one build to the next.

### Either way

`spot install` copies the app to `/Applications` if it is not there and adds a LaunchAgent
that starts it at login. It has to be `/Applications`: while a menu-bar manager such as Thaw
has anything hidden, macOS 27 does not draw the icon of an app that runs from anywhere else.
Do not start the menu-bar app from a terminal either. macOS then files its icon under the
terminal and keeps it there.

Spot asks for four permissions, each when it first needs it:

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
Ctrl+Option+S opens Settings, for when a menu-bar manager or the notch hides the icon. The
Setup tab shows the state of each permission.

On the remote, during a session:

| Action | Result |
|--------|--------|
| Hold Next for 2 seconds | Start the clock |
| Tap Next or Back | Change slide |
| Hold the top button | Pointer |
| Double-click the top button | Swap the pointer for the zoom lens and back, or step through the styles you ticked |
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
./spot capture                # record traces of the remote into ./traces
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
and anyone on a call's speakers. Ask them first.

Each run gets a folder in `~/Library/Application Support/Spot/Runs`:

| File | Content |
|------|---------|
| `audio.m4a` | The recording, from the start of the session |
| `run.json` | Time per slide, the plan, and when each slide came up |
| `rehearsal.md` | A table of time, budget, words and pace per slide, then what was said on each slide in order |
| `transcript.json` | Every word with its time, its slide and, when the voices are told apart, its speaker |

The last two need a transcript. Transcription is a separate step: press Transcribe in the
Review tab, run `spot transcribe`, or tick the option to do it after every practice run.
Both models that can do it run on the Mac.

Cohere Transcribe 2 Nano is the one Spot uses when it is set up:

```sh
brew install cmake
./get-cohere.sh
```

The script builds [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp)'s
command-line program and downloads the model (940 MB), both into
`~/Library/Application Support/Spot`. An hour of audio takes a little over a minute.

Whisper is the fallback:

```sh
brew install whisper-cpp
./get-whisper-model.sh
```

Choose between them in Settings > Presenting. "Automatic" uses Cohere when it is installed.
The two were compared on an hour-long recording of a talk and the discussion after it:

| | Cohere Transcribe 2 Nano | Whisper large-v3-turbo |
|---|---|---|
| Time | 76 s | about 4 min |
| "um" and "uh" written down, in a 37-minute talk | 256 | 9 |
| Words timed where nobody was speaking | none | 6 in 100 |
| People far from the microphone | punctuated sentences | long runs without punctuation, some words dropped |
| Rare technical words | sometimes split ("Hexa cosine") | a little better ("hexacosane") |
| A hint about the subject | not possible | a prompt |

Whisper's filler count is far too low, and Cohere's is close to the real number. Whisper's
word times are good to a few tenths of a second, and Cohere's are tighter.

`get-cohere.sh` fetches the Nano model only. The large one (2B) wrote nearly the same words,
took four times as long on a 16 GB Mac, and once repeated one syllable for 21 seconds.

Spot knows the second each slide changed, so a word's time says which slide it was spoken on.

### Feedback after the talk

The talk ends when you leave its last slide, in either direction, or when you press
Ctrl+Option+E (press it again if that was too early). From then on nothing buzzes, the talk's
clock is frozen, and slide changes are still noted. The session also survives leaving Figma's
present mode, and ends by itself after 15 minutes without a slide change.

`rehearsal.md` then has a section "Feedback after the talk, by slide": every remark filed
under the slide that was up, with its time in the recording. Words said while paging to a
slide go with the slide the paging stops on.

### Who said what

Neither speech-to-text model tells voices apart. A second model does: NVIDIA's Nemotron 3 Diarization,
run on the Mac by the `nemo-speech` program. It is optional. Install it once:

```sh
curl -fsSL https://github.com/NVIDIA/NeMo-Speech.cpp/raw/main/scripts/install.sh | sh
```

From then on every transcription also tells the voices apart. The Setup tab shows whether
the program was found, and Settings > Presenting has the switch. It adds about 15 seconds
for an hour of audio, and the first use fetches a 100 MB model. For a run transcribed
earlier, press Label Voices in the Review tab or run `spot voices`.

The presenter is the voice that talks most while the talk's clock is running. The others are
"Voice 2", "Voice 3" and so on, in order of how much they say. Spot does not put names to
them. With voices, `rehearsal.md` changes in three ways:

- Words, pace and fillers count the presenter's own words.
- A slide where someone else spoke is set out as turns, each with its voice.
- The feedback after the talk has one line per voice in turn, each with its time.

The labels are a model's guess. They are reliable on long turns and often wrong on a reply
of a word or two, or at the point where one person stops and another starts. Where the
transcript's punctuation shows the ends of sentences, Spot keeps a stray word in the middle
of a sentence with the rest of it.

`diarize.py` is a second opinion with a different model (pyannote Community-1). It is much
slower and needs a Hugging Face account:

```sh
uv run --python 3.12 --with 'pyannote.audio>=4.0.4' --with soundfile diarize.py "<run folder>"
```

It writes `speakers.md` and `speakers.json` next to Spot's own files and leaves those alone.
On two recordings the two models agreed on 97% and 91% of the words.

## How it shares the remote with Logi Options+

Options+ cannot ignore a single device, and button events do not reach a second program
reliably while it runs. So Spot stops the Options+ agent when a session starts and starts it
again when the session ends. Options+ features for other Logitech devices pause during a
session. Taking over takes about 5 seconds.

The remote drops its Bluetooth link after about five idle minutes. Spot pings it every 45
seconds during a session to keep the link up.

## For developers

[PROTOCOL.md](PROTOCOL.md) describes how Spot talks to the remote: the message layout, the
controls and how to route them to software, the motion reports, the vibration command, and
what goes wrong with Logi Options+ and with sleep.

`./spot capture` records the remote into a folder of short, readable trace files, one for
each thing it can do, prompting you to press each button. `traces/` holds a recording of
one remote, with its HID report descriptor. The tests play every trace there back through
the decoder, and run Spot's setup of the remote against a stand-in made from them
(`Sources/Twin.swift`).

## Tests

```sh
./test.sh
```

The tests cover the pacing logic (plans, ahead and behind, buzz rules, run records), the
practice reports (words to slides, voices, the notes, trends), the panel finder, the traces
and the remote's setup. They run on a fake clock and need no remote.

`./shots.sh` makes the pictures in `docs/` again, and `./release.sh` packs the zip for a
release.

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
| `Sources/Trace.swift` | Reading and writing traces of the remote's reports |
| `Sources/Twin.swift` | A stand-in for the remote, made from the traces, for the tests |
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

MIT. See [LICENSE](LICENSE). The demo page includes a copy of three.js in `docs/vendor`,
which has its own MIT license.
