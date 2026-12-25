#!/bin/bash
# Requires a booted iOS simulator. No app installation or location permissions.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
flags=(-swift-version 6 -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target "$(uname -m)-apple-ios26.0-simulator")
xcrun --sdk iphonesimulator swiftc "${flags[@]}" -parse-as-library -emit-object -emit-module -emit-module-path "$tmp/AutomationMobileCore.swiftmodule" \
    -module-name AutomationMobileCore Sources/AutomationMobileCore/LocationHistoryStore.swift -o "$tmp/store.o"
xcrun --sdk iphonesimulator swiftc "${flags[@]}" -parse-as-library -I "$tmp" "$tmp/store.o" \
    iOS/App/VisitMonitor.swift iOS/VisitMonitorTests/MonitorTests.swift -o "$tmp/test"
xcrun simctl spawn booted "$tmp/test" "$tmp"
