#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swift build --target AutomationMobileCore
bin=$(swift build --show-bin-path)
swiftc -swift-version 6 -I "$bin/Modules" -I "$bin/CFvad.build" \
    "$bin"/{AutomationMobileCore,AutomationShared}.build/*.swift.o \
    "$bin"/CFvad.build/src/{,*/}*.o \
    iOS/App/AudioCuePlayer.swift iOS/App/SoundPreviewRoute.swift iOS/SoundPreviewTests/main.swift -o "$tmp/test"
"$tmp/test"
