#!/bin/zsh
# Build and run the pacing tests. They compile the real sources, minus the app's entry
# point and everything that draws.
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)/spot-tests
swiftc -swift-version 5 Sources/Core.swift Sources/Remote.swift Sources/Session.swift Sources/Report.swift Sources/Panels.swift Sources/Squeeze.swift Sources/Speakers.swift Sources/Trace.swift Sources/Twin.swift Tests/main.swift -o "$out"
"$out" | grep -v -E "^[0-9]{4}-[0-9]{2}-[0-9]{2} "
