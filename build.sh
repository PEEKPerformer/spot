#!/bin/zsh
# Build Spot.app (menu-bar agent + command-line tool in one binary) and sign it with a
# stable identity so macOS privacy grants survive rebuilds.
set -euo pipefail
cd "$(dirname "$0")"

app=Spot.app
version=$(<VERSION)
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>land.bfer.spot</string>
  <key>CFBundleName</key><string>Spot</string>
  <key>CFBundleExecutable</key><string>spot</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Spot records what you say during a practice run, so you can review it slide by slide.</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict>
</plist>
EOF

swiftc -O -swift-version 5 Sources/*.swift -o "$app/Contents/MacOS/spot"

# A local self-signed identity in its own keychain. The signature stays the same across
# rebuilds, so Input Monitoring and Accessibility grants survive them.
kc="$PWD/signing/spot-signing.keychain-db"
[[ -f "$kc" ]] || ./make-identity.sh
security unlock-keychain -p spot "$kc"
codesign --force --keychain "$kc" --sign "Spot Local Code Signing" "$app"
signed="Spot Local Code Signing"
ln -sf "$app/Contents/MacOS/spot" spot
echo "built $app $version (signed with $signed)"
