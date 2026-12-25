#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/App" "$tmp/Tests"
cp Fixture.swift "$tmp/App/"
sed "/^import AutomationMobileCore/d" ../App/PhotoQueueView.swift >"$tmp/App/PhotoQueueView.swift"
sed -n "/^private enum Keys {/,/^}/p; /^private struct SlideMenu:/,/^}/p" ../App/VoiceScreenView.swift >>"$tmp/App/Fixture.swift"
cp PhotoQueueTests.swift "$tmp/Tests/"
cd "$tmp"
cat >project.yml <<'YAML'
name: PhotoQueueFixture
options:
  bundleIdPrefix: com.andreyvit.test
  deploymentTarget:
    iOS: "26.0"
settings:
  base:
    GENERATE_INFOPLIST_FILE: YES
    SWIFT_VERSION: "6.0"
targets:
  PhotoQueueFixture:
    type: application
    platform: iOS
    sources: App
    settings:
      base:
        INFOPLIST_KEY_UILaunchScreen_Generation: YES
        INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES
    scheme:
      testTargets: [PhotoQueueTests]
  PhotoQueueTests:
    type: bundle.ui-testing
    platform: iOS
    sources: Tests
    dependencies:
      - target: PhotoQueueFixture
YAML
xcodegen generate
udid=${SIMULATOR_UDID:-$(xcrun simctl list devices booted | awk -F '[()]' '/iPhone/ {print $2; exit}')}
trap 'xcrun simctl uninstall "$udid" com.andreyvit.test.PhotoQueueFixture || true; rm -rf "$tmp"' EXIT
xcodebuild -scheme PhotoQueueFixture -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO -derivedDataPath "$tmp/build" -resultBundlePath "$tmp/result.xcresult" test
if [[ -n "${RENDER_DIR:-}" ]]; then
    xcrun xcresulttool export attachments --path "$tmp/result.xcresult" --output-path "$RENDER_DIR"
fi
