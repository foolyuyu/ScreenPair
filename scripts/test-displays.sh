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
helper="$bundle/Helpers/ScreenPairDialogHost.app/Contents"
mkdir -p "$helper/MacOS"
cp "$bundle/MacOS/windows" "$helper/MacOS/windows"
cp "$bundle/Info.plist" "$helper/Info.plist"
plutil -replace CFBundleIdentifier -string io.github.foolyuyu.ScreenPair.fixture.dialoghost "$helper/Info.plist"
if [[ $# -eq 0 ]]; then set -- --filter DualDisplayTests; fi
SCREENPAIR_DIALOG_FIXTURE="$helper/MacOS/windows" SCREENPAIR_FIXTURE="$bundle/MacOS/windows" swift test "$@"
