#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -m)" == arm64 ]] || { echo "The brightness companion requires Apple Silicon." >&2; exit 1; }
version=v1.3.4
commit=13d3c78010cf0d6e04cbfd5875cf55c2eaa2d5c7
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/.brightness.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
if [[ $# -gt 1 ]]; then echo "Usage: $0 [existing-m1ddc-checkout]" >&2; exit 2; fi
if [[ $# -eq 1 ]]; then
    checkout="$1"
else
    checkout="$stage/upstream"
    git clone --quiet --depth 1 --branch "$version" https://github.com/waydabber/m1ddc.git "$checkout"
fi
mkdir "$stage/src"
git -C "$checkout" archive "$commit" | tar -xf - -C "$stage/src"
make -s -C "$stage/src" binary
swift build -c release --product ScreenPairBrightness
bin="$(swift build -c release --show-bin-path)"
app="$stage/ScreenPairBrightness.app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources}
cp Bundle/Brightness-Info.plist "$app/Contents/Info.plist"
cp "$bin/ScreenPairBrightness" "$app/Contents/MacOS/"
cp "$stage/src/m1ddc" "$app/Contents/Helpers/"
cp "$stage/src/LICENSE" "$app/Contents/Resources/m1ddc-LICENSE.txt"
codesign --force --sign - --options runtime "$app/Contents/Helpers/m1ddc"
codesign --force --sign - --options runtime "$app"
codesign --verify --strict --deep "$app"
if [[ -e dist/ScreenPairBrightness.app ]]; then
    test "$(plutil -extract CFBundleIdentifier raw dist/ScreenPairBrightness.app/Contents/Info.plist)" = io.github.foolyuyu.ScreenPairBrightness
    mv dist/ScreenPairBrightness.app "$stage/previous.app"
fi
mv "$app" dist/ScreenPairBrightness.app
echo "dist/ScreenPairBrightness.app"
