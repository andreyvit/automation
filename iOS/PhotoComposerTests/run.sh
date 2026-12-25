#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 iOS/App/PhotoAttachment.swift iOS/PhotoComposerTests/main.swift -o "$tmp/test"
"$tmp/test" "$tmp"
swift build --target AutomationMobileCore
bin=$(swift build --show-bin-path)
swiftc -O -swift-version 6 -I "$bin/Modules" -I "$bin/CFvad.build" \
    "$bin"/{AutomationMobileCore,AutomationShared}.build/*.swift.o \
    "$bin"/CFvad.build/src/{,*/}*.o \
    iOS/App/PhotoAttachment.swift iOS/PhotoComposerTests/Recovery.swift -o "$tmp/recovery"
"$tmp/recovery" "$tmp" failure
python3 - "$tmp" <<'PY'
import signal, subprocess, sys
folder = sys.argv[1]
status = subprocess.run([folder + "/recovery", folder, "save"]).returncode
if status != -signal.SIGKILL:
    raise SystemExit("Expected termination at the dismissal callback")
PY
"$tmp/recovery" "$tmp" recover
