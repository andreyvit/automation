#!/bin/bash
# Pass server/testdata/pager from the server checkout.
set -euo pipefail
fixtures=$(cd "${1:?Expected server/testdata/pager}" && pwd)
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swift build --target AutomationMobileCore
bin=$(swift build --show-bin-path)
swiftc -swift-version 6 -I "$bin/Modules" -I "$bin/CFvad.build" \
    "$bin"/{AutomationMobileCore,AutomationShared}.build/*.swift.o \
    "$bin"/CFvad.build/src/{,*/}*.o \
    iOS/PagerShared/*.swift iOS/NotificationService/PagerNotification.swift \
    iOS/PagerSharedTests/main.swift -o "$tmp/test"
mkdir "$tmp/store"
"$tmp/test" "$fixtures" "$tmp/store" cancel
"$tmp/test" "$fixtures" "$tmp/store" 0 &
first=$!
"$tmp/test" "$fixtures" "$tmp/store" 16
wait "$first"
"$tmp/test" "$fixtures" "$tmp/store" restart
