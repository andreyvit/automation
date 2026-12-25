#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 iOS/App/PhotoAttachment.swift iOS/PhotoComposerTests/main.swift -o "$tmp/test"
"$tmp/test" "$tmp"
