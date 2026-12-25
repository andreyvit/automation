#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/App" "$tmp/Tests"
cp ../App/TranscriptScrollView.swift Fixture.swift "$tmp/App/"
cp ScrollTests.swift "$tmp/Tests/"
cd "$tmp"
cat >project.yml <<'YAML'
name: TranscriptFixture
options:
  bundleIdPrefix: com.andreyvit.test
  deploymentTarget:
    iOS: "26.0"
settings:
  base:
    GENERATE_INFOPLIST_FILE: YES
    SWIFT_VERSION: "6.0"
targets:
  TranscriptFixture:
    type: application
    platform: iOS
    sources: App
    settings:
      base:
        INFOPLIST_KEY_UILaunchScreen_Generation: YES
        INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES
    scheme:
      testTargets: [ScrollTests]
  ScrollTests:
    type: bundle.ui-testing
    platform: iOS
    sources: Tests
    dependencies:
      - target: TranscriptFixture
YAML
xcodegen generate
udid=${SIMULATOR_UDID:-$(xcrun simctl list devices booted | awk -F '[()]' '/iPhone/ {print $2; exit}')}
trap 'xcrun simctl uninstall "$udid" com.andreyvit.test.TranscriptFixture || true; rm -rf "$tmp"' EXIT
xcodebuild -scheme TranscriptFixture -destination "platform=iOS Simulator,id=$udid" -parallel-testing-enabled NO -derivedDataPath "$tmp/build" test
