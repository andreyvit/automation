#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/App" "$tmp/Tests"
cp Fixture.swift "$tmp/App/"
sed -n "/^private enum Keys {/,/^}/p; /^private struct ReplayKey:/,/^}/p" ../App/VoiceScreenView.swift >>"$tmp/App/Fixture.swift"
cp ReplayKeyTests.swift "$tmp/Tests/"
cd "$tmp"
cat >project.yml <<'YAML'
name: ReplayKeyFixture
options:
  bundleIdPrefix: com.andreyvit.test
  deploymentTarget:
    iOS: "26.0"
settings:
  base:
    GENERATE_INFOPLIST_FILE: YES
    SWIFT_VERSION: "6.0"
targets:
  ReplayKeyFixture:
    type: application
    platform: iOS
    sources: App
    settings:
      base:
        INFOPLIST_KEY_UILaunchScreen_Generation: YES
        INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES
    scheme:
      testTargets: [ReplayKeyTests]
  ReplayKeyTests:
    type: bundle.ui-testing
    platform: iOS
    sources: Tests
    dependencies:
      - target: ReplayKeyFixture
YAML
xcodegen generate
udid=${SIMULATOR_UDID:-$(xcrun simctl list devices booted | awk -F '[()]' '/iPhone/ {print $2; exit}')}
trap 'xcrun simctl uninstall "$udid" com.andreyvit.test.ReplayKeyFixture || true; rm -rf "$tmp"' EXIT
status=0
xcodebuild -scheme ReplayKeyFixture -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO -derivedDataPath "$tmp/build" -resultBundlePath "$tmp/result.xcresult" test || status=$?
if [[ -n "${RENDER_DIR:-}" ]]; then
    xcrun xcresulttool export attachments --path "$tmp/result.xcresult" --output-path "$RENDER_DIR"
fi
exit "$status"
