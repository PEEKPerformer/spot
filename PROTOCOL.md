# How Spot talks to the Logitech Spotlight

This is what was learned about the remote while building Spot, written for someone who wants
to make their own tool for it. All of it was measured on one unit: a Spotlight with product
id `046D:B503` and firmware `MPO 01.01`, paired to a Mac over Bluetooth LE. The USB receiver
was not tried. Feature and function names follow Logitech's HID++ 2.0 documents, which the
[Solaar](https://github.com/pwr-Solaar/Solaar) project also uses.

`Sources/Remote.swift` is the working implementation. `hidpp.py`, `probe.py` and `rawlog.py`
are the small Python tools the first experiments were done with.

## What the remote is to the computer

Over Bluetooth the Spotlight is three things at once: a keyboard, a mouse, and a vendor
channel. With no software running it already works. Next types Right Arrow, Back types Left
Arrow, and the top button is a left mouse click.

The vendor channel is a HID collection on usage page `0xFF43`. It carries HID++ 2.0, and
everything Spot does beyond the arrows goes through it: finding out which button is held,
reading the motion sensor, and making the remote vibrate.

The remote's HID report descriptor is in `traces/report-descriptor.hex`. It declares four
reports: the keyboard (id `0x01`: a byte of modifiers and six keys), the mouse (id `0x02`:
sixteen buttons, x and y as 12-bit numbers, a wheel and a sideways wheel), consumer controls
(id `0x03`) and the vendor channel (id `0x11`: 19 bytes each way).

On macOS, open the device shared, not exclusive, or the system loses its keyboard and mouse.
With IOKit that is the default. With hidapi, call `hid_darwin_set_open_exclusive(0)` before
opening. The program needs the Input Monitoring permission.

## Messages

Every HID++ message here is a 20-byte report with id `0x11`.

| Byte | Meaning |
|------|---------|
| 0 | `0x11`, the report id |
| 1 | Device index. `0xFF` over Bluetooth |
| 2 | Feature index (see below) |
| 3 | Function number in the high four bits, software id in the low four |
| 4 to 19 | Up to 16 bytes of parameters, zero-filled |

A reply repeats bytes 2 and 3 of the request and puts its answer from byte 4 on. An error
has `0xFF` in byte 2, then the feature index and the function byte of the request, then an
error code. Asked how a control it does not have is routed, the remote answers with error 2.

The remote also sends messages nobody asked for, when a button changes or the battery level
does. Those have software id 0.

Choose a software id from 1 to 15 and keep it. Every program with the channel open sees
every reply, so the id is how you tell your own replies from someone else's. Spot's app uses
`0x0B`, its command line `0x0C` and the Python tools `0x0D`, because they can run at once.

## Features

A feature has a fixed 16-bit id and an index that is only good for one device and firmware.
Ask for the index first: call function 0 of feature index 0 (the Root feature) with the id
as two bytes, high byte first. Byte 4 of the reply is the index, or 0 if the remote does not
have the feature.

Spot uses four features.

| Id | Name | Used for |
|----|------|----------|
| `0x0003` | DeviceFwVersion | The firmware name and version |
| `0x1000` | BatteryStatus | The charge level |
| `0x1A00` | PresenterControl | Vibration |
| `0x1B04` | ReprogControlsV4 | Sending buttons and motion to software |

The remote has more features than these: 26 after Root on this unit. `probe.py` lists them,
and `traces/01-connect.txt` has the list as the remote gave it.

## Buttons

ReprogControlsV4 calls each thing a button can do a control, and gives it an id. The
Spotlight has three buttons and seven controls, because a hold and a click of the same
button are different controls.

| Control | What it is | With no software running |
|---------|------------|--------------------------|
| `0x50` | Top button, click | Left mouse click |
| `0xD8` | Top button, held | Moves the mouse pointer as the remote moves |
| `0xDF` | Top button, double-click | Nothing that was seen |
| `0xD9` | Next, click | Types Right Arrow |
| `0xDA` | Next, held | Nothing that was seen |
| `0xDB` | Back, click | Types Left Arrow |
| `0xDC` | Back, held | Nothing that was seen |

Function 3 sets where a control goes. Its parameters are the control id as two bytes, then a
byte of flags.

| Flags | Meaning |
|-------|---------|
| `0x33` | Send this control to software, with raw motion while it is down |
| `0x03` | Send this control to software |
| `0x22` | Give it back to the remote, and stop the raw motion |
| `0x02` | Give it back to the remote |

The flags come in pairs. Bit 0 is "send to software" and bit 1 says that bit 0 is to be
changed; bit 4 is "send raw motion" and bit 5 says that bit 4 is to be changed. So `0x33`
sets both and `0x22` clears both. The remote answers function 3 with an empty message.
Function 2, with a control id, reads the flags back, without the two "to be changed" bits:
`0x11` for a control taken with `0x33`.

Spot takes `0xD8`, `0xDA` and `0xDC` with `0x33`, and `0xDF` with `0x03`. It leaves `0xD9`,
`0xDB` and `0x50` with the remote, so that slides still advance if Spot stops. The routing
is lost when the link drops, so it has to be written again on every connect.

Once a control is sent to software, the remote reports it in two unasked messages from the
ReprogControlsV4 feature.

Function 0 lists the controls that are down: up to four ids, two bytes each, zero-filled.
It arrives when anything changes, so a release is a message with no ids in it.

```
11 ff 07 00 00 d8 00 00 00 00 ...     the top button is held
11 ff 07 00 00 00 00 00 00 00 ...     nothing is held
```

Function 1 is motion: two signed 16-bit numbers, x then y, high byte first. It comes about
100 times a second while a control taken with `0x33` is down and the remote is moving. Held
still, the remote sends none. Each axis stops at plus or minus 127 a report. Positive x is
the remote turning right, and positive y is its tip going down.

```
11 ff 07 10 00 0c ff fd 00 00 ...     12 to the right, 3 up
```

(The feature indexes in these examples, `07` here and `09` below, are this unit's. Ask the
Root feature for yours.)

A click is a press and a release 45 to 60 ms apart, whichever button it is and whichever way
it is reported: as a key, a mouse button or a control. The remote tells a click from a hold
itself. A held Next or Back never types its arrow first, and with no software running it
sends nothing at all (`04-hold-next-back-builtin`). A double-click of the top button,
once `0xDF` is sent to software, arrives as `0xDF` alone, with no mouse clicks, while a
single click is still a mouse click.

When a hold ends while the remote is moving, the last movement can come as an ordinary mouse
report just before the release, and the system's pointer moves by it. It did in two of the
five holds in `traces/` (`12-hold-back-sweep` and `14-next-back-taken`).

Next and Back, left with the remote, arrive as ordinary keyboard reports with id `0x01`: a
byte of modifiers, then the keys that are down. Right Arrow is `0x4F` and Left Arrow is
`0x50`.

## Vibration

Function 1 of PresenterControl makes the remote vibrate once. It takes three bytes: the
length of the pulse in milliseconds as a 16-bit number, high byte first, then a strength
from 0 to 255.

```
11 ff 09 1b 00 e8 80 ...     232 ms at strength 128
11 ff 09 1b 00 3c 3c ...     60 ms at strength 60, a tap that is felt but hardly heard
11 ff 09 1b 03 e8 80 ...     one second
```

It is easy to read the first byte as a length code from 0 to 10 and the second as a constant
`0xE8`, as Spot did at first. That reading works, because each step of the first byte adds
256 ms, but it hides that any length can be asked for. A pulse of 60 ms at low strength is a
signal only the person holding the remote notices. Spot leaves 190 ms between the pulses of
a pattern.

## Battery and firmware

Function 0 of BatteryStatus answers with the charge as a percentage in its first byte and a
status in its third. Spot reads statuses 1 to 4 as charging. The remote can send the same
message unasked.

Function 0 of DeviceFwVersion gives the number of firmware parts in its first byte. The rest
of that reply identifies the individual unit, so do not publish it. Function 1, with a part
number, gives a type in the low four bits of the first byte, a three-letter name, and the
version and build as binary-coded decimal: `MPO 01.01` for the main firmware here.

## Things that cost time

Logi Options+ gets in the way. While it runs, button messages do not reach a second program
reliably, and it has no setting to leave one device alone. It also rewrites the routing as
it exits. Spot stops the Options+ background agent, waits until the process is gone, and
only then writes its own routing. On macOS the agent is the launchd job
`com.logi.cp-dev-mgr`, and `/Library/LaunchAgents/com.logi.optionsplus.plist` starts it
again.

The remote sleeps. After about five minutes without use it drops the Bluetooth link. macOS
then shows the device again while it is still asleep, and requests get no answer until a
button is pressed. Spot sends a ping every 45 seconds while it holds the remote (function 1
of the Root feature), which keeps the link up, and treats any report from the remote as a
sign that it is awake and needs its routing written again.

Just after it wakes, the remote does not answer every request. Twice, one of the three
feature indexes Spot asks for on connecting got no answer. Ask again before deciding that a
feature is missing.

Every listener sees every message. A second program that asks for the battery level makes a
reply appear in the first program's input. Check the software id before taking a reply as
yours.

## Traces

`./spot capture` records the remote into a folder of short text files, one for each thing
it can do. It asks you to press each button in turn, counts down the seconds you have, and
takes about two minutes. While it runs, Logi Options+ is stopped and Spot does not act on
the buttons. At the end it lists what each file holds and which steps did not come out, and
`./spot capture 9 11` does just those steps again.

| Files | The buttons are | What is recorded |
|-------|-----------------|------------------|
| `01-connect` | With the remote | Everything Spot asks on connecting, the whole feature list, the name, the seven controls, and its answers about a feature and a control it does not have |
| `02` to `04` | With the remote | Next, Back and the top button, clicked and held, as the remote comes |
| `05-take-over` | | Spot routing the held buttons and the double-click to itself |
| `06` to `12` | Spot's usual routing | Clicks, holds with and without movement, the double-click |
| `13-take-next-back` | | Spot routing the Next and Back clicks to itself as well |
| `14-next-back-taken` | All with Spot but the top click | Next and Back clicked, and Next held |
| `15-vibrate` | | A 60 ms tap, the usual 232 ms, and one second |
| `16-give-back` | | Spot giving everything back |

`report-descriptor.hex` is written beside them.

A trace begins with a header of `#` lines. `features` gives the index of each feature id on
the unit that was recorded, which a reader needs to make sense of byte 2. `owned` and `next
and back` say how the buttons were routed when the file began. After the header, each line
is a time in seconds, a direction, and a payload. The time is when the report reached the
Mac. Reports arrive in batches about 15 ms apart, so two often share a time.

| Direction | Payload |
|-----------|---------|
| `<` | A report from the remote, as hex bytes |
| `>` | A report sent to the remote |
| `*` | A note: what the person was asked to do, or `owned: yes` when Spot took the buttons |
| `=` | What Spot made of the reports just before it: `click next`, `hold pointer down`, `motion pointer 12 -3`, `double` |

After the bytes of a report comes `#` and a reading of them in words. The reading is for the
eye. A program should parse the bytes.

```
# Spot trace 1
# what: Holding the top button with the remote still
# owned: yes
# next and back: typed by the remote
# features: 0001=01 0003=02 0005=03 1000=06 1a00=09 1b04=07

    0.154  *  Hold the top button for two seconds, keeping the remote still, then let go.
    3.835  <  11 ff 07 00 00 d8 00 00 00 00 00 00 00 00 00 00 00 00 00 00  # controls down: d8 (pointer hold)
    3.837  =  hold pointer down
    3.851  <  11 ff 07 10 00 01 ff ff 00 00 00 00 00 00 00 00 00 00 00 00  # motion dx 1 dy -1
    3.851  =  motion pointer 1 -1
```

That is the start of `traces/08-hold-top.txt`, less some of its header. The files in
`traces/` were recorded from the unit described at the top.

Three things are kept out of a trace. The reply that identifies the individual unit is
blanked before it is written. A reply to a request from any program but Spot is left out,
with a note in its place, because that program may have asked for something private, such
as the names of the computers the remote is paired with. And nothing but the remote's own
reports is recorded: no other keyboard, and nothing from the screen.

`./test.sh` plays every file in `traces/` back through Spot's decoder and checks that the
`=` lines come out the same. A capture is therefore a test as well, and a port of the
decoder to another language can be checked against the same files.

## The twin

`Sources/Twin.swift` is a stand-in for the remote, made from the traces. It answers a
request with what the remote was recorded answering, keeps the routing it is given, and
plays a recorded press back as the reports the remote sent. Spot's own code talks to it in
place of the device (`Remote(twin:)`), so the tests run the connecting, the routing and the
check for lost routing with no remote in the room.

The twin knows only what was recorded. A request with no recorded answer gets none, and a
press is refused when the buttons are not routed as they were when it was recorded, because
what the remote sends for a press depends on the routing. Routing and vibration are worked
out instead of looked up, and the tests compare the twin's answer with the remote's for
every request in every trace.

## What is not known

- Whether any of this holds for other firmware, or over the USB receiver.
- What a double-click of the top button sends with no software running. It was not recorded.
- What the remote's other features do. Spot has not needed them.
- What Logitech's software does with the held top button to draw its own pointer. Spot
  reads the raw motion and draws the pointer itself.
