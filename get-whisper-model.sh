#!/bin/zsh
# Download the models for transcribing practice runs.
#
# Spot uses the largest ggml Whisper model it finds in ~/Library/Application Support/Spot/Models,
# ~/.whisper-models or ~/.cache/whispercpp, so the big download is skipped when one is there.
# large-v3-turbo is about 1.6 GB and runs many times faster than real time on Apple silicon.
#
# The second, tiny model detects speech. With it Whisper skips silence, which stops it
# inventing words in a pause and keeps word times right after a long quiet stretch.
set -euo pipefail
dir="$HOME/Library/Application Support/Spot/Models"
mkdir -p "$dir"

fetch() {
  [[ -f "$dir/$2" ]] && { echo "$2 is already there"; return; }
  curl -L --fail --progress-bar -o "$dir/$2.part" "$1/$2"
  mv "$dir/$2.part" "$dir/$2"
  echo "saved $dir/$2"
}

fetch https://huggingface.co/ggml-org/whisper-vad/resolve/main ggml-silero-v5.1.2.bin
if ls "$dir"/ggml-*.bin ~/.whisper-models/ggml-*.bin ~/.cache/whispercpp/ggml-*.bin 2>/dev/null | grep -v silero | grep -q .; then
  echo "a Whisper model is already installed"
else
  fetch https://huggingface.co/ggerganov/whisper.cpp/resolve/main ${1:-ggml-large-v3-turbo.bin}
fi
