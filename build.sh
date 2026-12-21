#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

mode="${1:-build}"
case "$mode" in
    build|install|deploy-flame) ;;
    *)
        echo "Usage: $0 [build|install|deploy-flame]" >&2
        exit 2
        ;;
esac

resolve_identity() {
    if [[ -n "${SIGN_IDENTITY:-}" ]]; then
        printf '%s\n' "$SIGN_IDENTITY"
        return
    fi
    local dev_id
    dev_id="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1 || true)"
    if [[ -n "$dev_id" ]]; then
        printf '%s\n' "$dev_id"
    else
        printf '%s\n' "Automation local signing"
    fi
}

codesign_with_timeout() {
    local target="$1"
    local timeout_sec="${CODESIGN_TIMEOUT:-30}"
    rm -f "$target/Contents/MacOS/Automation.cstemp"
    codesign --force --sign "$identity" "$target" &
    local pid=$!
    local elapsed=0
    while kill -0 "$pid" 2>/dev/null; do
        if (( elapsed >= timeout_sec )); then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            rm -f "$target/Contents/MacOS/Automation.cstemp"
            echo "ERROR: codesign timed out after ${timeout_sec}s (likely blocked by a macOS SecurityAgent Keychain prompt)." >&2
            echo "Dismiss or click Always Allow on the SecurityAgent dialog, then rerun." >&2
            exit 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    wait "$pid"
}

build_arch="${BUILD_ARCH:-}"
if [[ -z "$build_arch" && "$mode" == "deploy-flame" ]]; then
    build_arch="x86_64"
fi

arch_flags=()
case "$build_arch" in
    "")
        ;;
    universal)
        arch_flags=(--arch arm64 --arch x86_64)
        ;;
    arm64|x86_64)
        arch_flags=(--arch "$build_arch")
        ;;
    *)
        echo "Unsupported BUILD_ARCH='$build_arch' (expected '', 'arm64', 'x86_64', or 'universal')." >&2
        exit 2
        ;;
esac

if (( ${#arch_flags[@]} > 0 )); then
    swift build -c release --product Automation "${arch_flags[@]}"
    bin_path="$(swift build -c release --product Automation "${arch_flags[@]}" --show-bin-path)/Automation"
else
    swift build -c release --product Automation
    bin_path="$(swift build -c release --product Automation --show-bin-path)/Automation"
fi

app=.build/Automation.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
cp "$bin_path" "$app/Contents/MacOS/Automation"

identity="$(resolve_identity)"
echo "Signing $app with: $identity"
codesign_with_timeout "$app"
codesign --verify --strict "$app"

if [[ "$mode" == "install" ]]; then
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
    rm -rf "$dest.old"
    if [[ -e "$dest" ]]; then
        mv "$dest" "$dest.old"
    fi
    if ! ditto "$app" "$dest"; then
        if [[ -e "$dest.old" ]]; then mv "$dest.old" "$dest"; fi
        exit 1
    fi
    rm -rf "$dest.old"
    codesign --verify --strict "$dest"
    open "$dest"
elif [[ "$mode" == "deploy-flame" ]]; then
    flame_host="${FLAME_HOST:-flame}"
    if ! lipo -info "$app/Contents/MacOS/Automation" | grep -q "x86_64"; then
        echo "ERROR: $app binary does not contain an x86_64 slice for Flame." >&2
        exit 1
    fi
    echo "Deploying signed $app to $flame_host:/Applications/Automation.app..."
    # Pre-check active live meeting recording on Flame before transferring or stopping.
    ssh -o BatchMode=yes "$flame_host" "FORCE_INSTALL='${FORCE_INSTALL:-0}' bash -s" <<'EOF'
set -euo pipefail
live_dir="$HOME/Library/Application Support/Automation/Live"
if [[ "${FORCE_INSTALL:-0}" != "1" && -d "$live_dir" ]]; then
    if find "$live_dir" -type f -name '*.pcm' -mmin -1 2>/dev/null | grep -q .; then
        echo "Refusing to deploy while a live meeting recording is active on Flame in $live_dir (set FORCE_INSTALL=1 to override)." >&2
        exit 1
    fi
fi
EOF
    remote_script='
set -euo pipefail
stage="$(mktemp -d /tmp/automation-deploy.XXXXXX)"
cleanup() { rm -rf "$stage"; }
trap cleanup EXIT

tar -C "$stage" -xf -
codesign --verify --strict "$stage/Automation.app"

dest=/Applications/Automation.app
if [[ -e "$dest" ]]; then
    [[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$dest/Contents/Info.plist")" == com.andreyvit.Automation ]]
    pkill -x -f "$dest/Contents/MacOS/Automation" || true
    for _ in 1 2 3 4 5; do
        pgrep -x -f "$dest/Contents/MacOS/Automation" >/dev/null 2>&1 || break
        sleep 0.5
    done
fi

rm -rf "$dest.old"
if [[ -e "$dest" ]]; then
    mv "$dest" "$dest.old"
fi
if ! mv "$stage/Automation.app" "$dest"; then
    if [[ -e "$dest.old" ]]; then mv "$dest.old" "$dest"; fi
    exit 1
fi
rm -rf "$dest.old"

codesign --verify --strict "$dest"
codesign -dv "$dest" 2>&1 | grep -E "Authority|Identifier|TeamIdentifier|Format" || true
open "$dest"

for _ in 1 2 3 4 5 6 7 8 9 10; do
    if lsof -nP -iTCP:43127 -sTCP:LISTEN 2>/dev/null | grep -q "127\.0\.0\.1:43127"; then
        break
    fi
    sleep 1
done

echo "=== Flame PID ==="
pgrep -x Automation
echo "=== Flame sockets ==="
sockets="$(lsof -nP -iTCP:43127 -sTCP:LISTEN)"
printf "%s\n" "$sockets"
if printf "%s\n" "$sockets" | grep -qE "(\*|0\.0\.0\.0):43127"; then
    echo "ERROR: Flame MCP server bound to wildcard address!" >&2
    exit 1
fi
if ! printf "%s\n" "$sockets" | grep -q "127\.0\.0\.1:43127" || ! printf "%s\n" "$sockets" | grep -q "100\.107\.51\.26:43127"; then
    echo "ERROR: Expected Flame MCP server on both 127.0.0.1:43127 and 100.107.51.26:43127." >&2
    exit 1
fi

token_file="$HOME/.local/state/automation-mcp/token"
if [[ -f "$token_file" ]]; then
    echo "=== Flame /health ==="
    python3 -c "
import json, urllib.request
tok = open(\"$token_file\").read().strip()
for host in [\"127.0.0.1\", \"100.107.51.26\"]:
    req = urllib.request.Request(f\"http://{host}:43127/health\", headers={\"Authorization\": f\"Bearer {tok}\"})
    with urllib.request.urlopen(req, timeout=5) as r:
        body = json.loads(r.read().decode())
        print(host, r.status, \"ok=\", body.get(\"ok\"), \"machine=\", body.get(\"machine\"), \"tools=\", len(body.get(\"tools\", [])))
"
fi
'
    remote_b64="$(printf '%s' "$remote_script" | base64 | tr -d '\n')"
    tar -C .build -cf - Automation.app | ssh -o BatchMode=yes "$flame_host" "bash -c \"\$(printf '%s' '$remote_b64' | base64 -D)\""
fi
