#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
app=.build/Automation.app
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
cp "$(swift build -c release --show-bin-path)/Automation" "$app/Contents/MacOS/"
identity="${SIGN_IDENTITY:-Automation local signing}"
codesign --force --sign "$identity" "$app"
codesign --verify --strict "$app"
if [[ "${1:-}" == install ]]; then
    dest=/Applications/Automation.app
    if [[ -e "$dest" ]]; then
        [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dest/Contents/Info.plist")" == com.andreyvit.Automation ]]
        pkill -x -f "$dest/Contents/MacOS/Automation" || true
    fi
    ditto "$app" "$dest"
    codesign --verify --strict "$dest"
    open "$dest"
fi
