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
    live_dir="$HOME/Library/Application Support/Automation/Live"
    if [[ "${FORCE_INSTALL:-0}" != "1" && -d "$live_dir" ]]; then
        if find "$live_dir" -type f -name '*.pcm' -mmin -1 2>/dev/null | grep -q .; then
            echo "Refusing to install while a live meeting recording is active in $live_dir (set FORCE_INSTALL=1 to override)." >&2
            exit 1
        fi
    fi
    dest=/Applications/Automation.app
    if [[ -e "$dest" ]]; then
        [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dest/Contents/Info.plist")" == com.andreyvit.Automation ]]
        pkill -x -f "$dest/Contents/MacOS/Automation" || true
    fi
    ditto "$app" "$dest"
    codesign --verify --strict "$dest"
    open "$dest"
fi
