#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun --sdk iphonesimulator swiftc -swift-version 6 \
    -target "$(uname -m)-apple-ios26.0-simulator" -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    iOS/App/AssistantReplyText.swift iOS/AssistantReplyTests/main.swift -o "$tmp/test"
xcrun simctl spawn "${SIMULATOR_UDID:-booted}" "$tmp/test"
