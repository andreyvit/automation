#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
scratch="${SWIFT_SCRATCH_PATH:-.build}"
swift build --scratch-path "$scratch" --target AutomationMobileCore
bin=$(swift build --scratch-path "$scratch" --show-bin-path)
swiftc -swift-version 6 -I "$bin/Modules" -I "$bin/CFvad.build" \
    "$bin"/{AutomationMobileCore,AutomationShared}.build/*.swift.o \
    "$bin"/CFvad.build/src/{,*/}*.o \
    iOS/App/HealthSyncManager.swift iOS/HealthSyncTests/main.swift -o "$tmp/test"
"$tmp/test"
