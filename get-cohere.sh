#!/bin/zsh
# Set up Cohere Transcribe 2 Nano, the speech-to-text model Spot prefers when it is there.
#
# It builds transcribe.cpp's command-line program (the project ships no ready-made one for
# macOS) and downloads the model, about 940 MB. Both go under
# ~/Library/Application Support/Spot, where Spot looks for them. Building needs the Xcode
# Command Line Tools and CMake (brew install cmake).
#
# Without this, Spot goes on using Whisper.
set -euo pipefail

version=v0.6.0
model=cohere-transcribe-2.0-nano-BF16.gguf
support="$HOME/Library/Application Support/Spot"
tools="$support/Tools"
models="$support/Models"
mkdir -p "$tools" "$models"

if [[ ! -x "$tools/transcribe-cli" ]]; then
  command -v cmake >/dev/null || { echo "CMake is needed to build transcribe.cpp. Run: brew install cmake"; exit 1; }
  src="$tools/transcribe.cpp"
  rm -rf "$src"
  git clone --depth 1 --branch "$version" --recurse-submodules --shallow-submodules \
    https://github.com/handy-computer/transcribe.cpp.git "$src"
  # One self-contained program: no shared libraries to keep beside it.
  cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DTRANSCRIBE_BUILD_TESTS=OFF
  cmake --build "$src/build" --config Release --target transcribe-cli -j
  cp "$src/build/bin/transcribe-cli" "$tools/transcribe-cli"
  # The source and build trees are most of a gigabyte, and only the program is needed.
  rm -rf "$src"
  echo "built $tools/transcribe-cli"
else
  echo "transcribe-cli is already built"
fi

if [[ ! -f "$models/$model" ]]; then
  curl -L --fail --progress-bar -o "$models/$model.part" \
    "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/main/$model"
  mv "$models/$model.part" "$models/$model"
  echo "saved $models/$model"
else
  echo "the model is already downloaded"
fi
