#!/bin/zsh
# Make the zip that goes on a GitHub release: tested, built, signed, and packed so that the
# signature survives the trip.
#
#   ./release.sh            writes dist/Spot-<version>.zip and its SHA-256
#
# The app is signed with the local identity from signing/, not with an Apple Developer ID,
# and it is not notarized. Keep signing/ safe: a release signed with another identity looks
# like a different app to macOS, and everyone who updates must grant its permissions again.
set -euo pipefail
cd "$(dirname "$0")"
version=$(<VERSION)
./test.sh | tail -1
./build.sh
codesign --verify --strict Spot.app
mkdir -p dist
zip="dist/Spot-$version.zip"
rm -f "$zip"
ditto -c -k --keepParent Spot.app "$zip"
# Check the packed copy, not the one it was made from.
check=$(mktemp -d)
ditto -x -k "$zip" "$check"
codesign --verify --strict "$check/Spot.app"
"$check/Spot.app/Contents/MacOS/spot" help >/dev/null 2>&1 || true
rm -rf "$check"
shasum -a 256 "$zip"
