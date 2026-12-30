#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/App" "$tmp/Tests"
cp ../App/AssistantReplyText.swift Fixture.swift "$tmp/App/"
sed -n '/^private struct DictationRow:/,/^}/p' ../App/VoiceScreenView.swift >> "$tmp/App/Fixture.swift"
sed -n '/^private struct RecoveryDrafts:/,/^}/p' ../App/VoiceScreenView.swift >> "$tmp/App/Fixture.swift"
sed -n '/^private struct HistoryNotice:/,/^}/p' ../App/VoiceScreenView.swift >> "$tmp/App/Fixture.swift"
sed -n '/^public enum VoiceHistoryState:/,/^}/p' ../../Sources/AutomationMobileCore/VoiceSessionEngine.swift >> "$tmp/App/Fixture.swift"
cp ReplyControlTests.swift "$tmp/Tests/"
cd "$tmp"
cat >project.yml <<'YAML'
name: ReplyControlFixture
options:
  bundleIdPrefix: com.andreyvit.test
  deploymentTarget:
    iOS: "26.0"
settings:
  base:
    GENERATE_INFOPLIST_FILE: YES
    SWIFT_VERSION: "6.0"
targets:
  ReplyControlFixture:
    type: application
    platform: iOS
    sources: App
    info:
      path: App/Info.plist
      properties:
        CFBundleURLTypes:
          - CFBundleURLSchemes: [replyfixture]
    settings:
      base:
        INFOPLIST_KEY_UILaunchScreen_Generation: YES
        INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES
    scheme:
      testTargets: [ReplyControlTests]
  ReplyControlTests:
    type: bundle.ui-testing
    platform: iOS
    sources: Tests
    dependencies:
      - target: ReplyControlFixture
YAML
xcodegen generate
udid=${SIMULATOR_UDID:-$(xcrun simctl list devices booted | awk -F '[()]' '/iPhone/ {print $2; exit}')}
trap 'xcrun simctl uninstall "$udid" com.andreyvit.test.ReplyControlFixture || true; rm -rf "$tmp"' EXIT
status=0
xcodebuild -scheme ReplyControlFixture -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO -derivedDataPath "$tmp/build" -resultBundlePath "$tmp/result.xcresult" test || status=$?
if [[ -n "${RENDER_DIR:-}" ]]; then
    xcrun xcresulttool export attachments --path "$tmp/result.xcresult" --output-path "$RENDER_DIR"
fi
exit "$status"
