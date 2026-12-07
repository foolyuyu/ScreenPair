#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/ScreenPairFixture.app/Contents"
mkdir -p "$bundle/MacOS"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.foolyuyu.ScreenPair.fixture</string>
<key>CFBundleName</key><string>ScreenPairFixture</string>
<key>CFBundleExecutable</key><string>windows</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
swiftc Tests/Fixtures/windows.swift -o "$bundle/MacOS/windows"
if [[ $# -eq 0 ]]; then set -- --filter DualDisplayTests; fi
SCREENPAIR_FIXTURE="$bundle/MacOS/windows" swift test "$@"
