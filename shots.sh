#!/bin/zsh
# Make the pictures in docs/ that the README shows, and the demo page's recording.
#
# Spot draws them itself, on made-up data: an invented talk, invented practice runs and an
# example deck. Your own talks, runs and settings are not read, and nothing on your screen
# is recorded: for about 25 seconds the example deck covers it while the pointer styles
# and the slide jump are filmed.
#
# Needs a built Spot.app (./build.sh) with Screen Recording allowed, ffmpeg, and for the
# animated picture Node with Playwright (npm install -g playwright) and Google Chrome.
set -euo pipefail
cd "$(dirname "$0")"
out="$PWD/docs"
raw=$(mktemp -d)
home=$(mktemp -d)
trap 'rm -rf "$raw" "$home"' EXIT
real="$HOME/Library/Application Support/Spot"
# The speech-to-text setup is machinery, not data: let the Setup tab see it.
for d in Models Tools; do
  mkdir -p "$home/$d"
  for f in "$real/$d"/*(N); do ln -s "$f" "$home/$d/"; done
done
spot=Spot.app/Contents/MacOS/spot
mkdir -p "$out"

SPOT_HOME="$home" SPOT_HUD_CAPTURABLE=1 "$spot" showcase stills "$out" </dev/null
SPOT_HOME="$home" "$spot" showcase pointer "$raw" </dev/null

# Line the recording up with the list of what the remote did. The recording has one black
# frame in it, put there at a time the list knows. Cut the recording just after it, and
# count every time in the list from that cut.
black=$(ffmpeg -hide_banner -i "$raw/pointer.mov" -vf "blackdetect=d=0.03:pic_th=0.90" -an -f null - 2>&1 | grep -m1 -o "black_start:[0-9.]*" | cut -d: -f2)
[[ -n "$black" ]] || { echo "the recording has no sync frame"; exit 1; }
read cut length <<<"$(python3 - "$raw/pointer.json" "$out/pointer.json" "$black" <<'PY'
import json, sys
src, dst, black = sys.argv[1], sys.argv[2], float(sys.argv[3])
d = json.load(open(src))
sync = next(e["t"] for e in d["events"] if e["kind"] == "sync")
cut = black + 0.75                      # recording time at which the kept part starts
shift = sync - black                    # list time minus recording time
events = [dict(e, t=round(e["t"] - shift - cut, 3)) for e in d["events"] if e["kind"] != "sync" and e["t"] - shift - cut >= 0]
length = events[-1]["t"] + 1.8
json.dump({"seconds": round(length, 2), "styles": d["styles"], "events": events}, open(dst, "w"), separators=(",", ":"))
print(cut, round(length, 2))
PY
)"
# The recording only has a frame where the screen changed. Give it a frame every thirtieth
# of a second first: cutting the original at a quiet moment would start it at the next
# change, as much as a second late.
ffmpeg -loglevel error -y -i "$raw/pointer.mov" -vf "fps=30" -c:v libx264 -preset fast -crf 12 -pix_fmt yuv420p -an "$raw/even.mp4"
ffmpeg -loglevel error -y -ss "$cut" -t "$length" -i "$raw/even.mp4" -vf "scale=1280:-2:flags=lanczos" \
  -c:v libx264 -pix_fmt yuv420p -crf 24 -movflags +faststart -an "$out/pointer.mp4"

# The animated picture for the README: the demo page, drawn frame by frame, as a GIF
# (which plays in a README without a click). Two passes: choose the colours, then draw.
mkdir -p "$raw/frames"
ffmpeg -loglevel error -y -ss "$cut" -t "$length" -i "$raw/even.mp4" -vf "fps=15,scale=960:-2:flags=lanczos" -q:v 3 "$raw/frames/%05d.jpg"
NODE_PATH="$(npm root -g)" node tools/render.cjs "$raw/frames" "$raw/page" 15 960
ffmpeg -loglevel error -y -framerate 15 -i "$raw/page/%05d.png" -vf "scale=800:-1:flags=lanczos,palettegen=max_colors=160:stats_mode=diff" "$raw/palette.png"
ffmpeg -loglevel error -y -framerate 15 -i "$raw/page/%05d.png" -i "$raw/palette.png" \
  -lavfi "scale=800:-1:flags=lanczos[v];[v][1:v]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" "$out/demo.gif"
ls -la "$out"
