#!/bin/zsh
# Download a Whisper model for transcribing recorded sessions.
#
# Spot uses the largest ggml Whisper model it finds in ~/Library/Application Support/Spot/Models,
# ~/.whisper-models or ~/.cache/whispercpp, so this is only needed if none is there yet.
# large-v3-turbo is about 1.6 GB and runs many times faster than real time on Apple silicon.
set -euo pipefail
dir="$HOME/Library/Application Support/Spot/Models"
name=${1:-ggml-large-v3-turbo.bin}
mkdir -p "$dir"
if ls "$dir"/ggml-*.bin ~/.whisper-models/ggml-*.bin ~/.cache/whispercpp/ggml-*.bin 2>/dev/null | grep -v silero | grep -q .; then
  echo "a Whisper model is already installed"
  exit 0
fi
curl -L --fail --progress-bar -o "$dir/$name.part" "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$name"
mv "$dir/$name.part" "$dir/$name"
echo "saved $dir/$name"
