#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
case "${1:---universal}" in
    --native) arches=("$(uname -m)"); variant="${arches[0]}" ;;
    --universal) arches=(arm64 x86_64); variant=universal ;;
    *) echo "Usage: $0 [--native|--universal]" >&2; exit 2 ;;
esac
version="$(plutil -extract CFBundleShortVersionString raw Bundle/Info.plist)"
identity="${SCREENPAIR_SIGN_IDENTITY:-}"
pin="$HOME/Library/Application Support/ScreenPair/signing-identity"
if [[ -z "$identity" && -e "$pin" ]]; then
    identity="$(cat "$pin")"
    if [[ ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "The signing-identity file must contain one certificate SHA-1 fingerprint." >&2
        exit 2
    fi
fi
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/.package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/ScreenPair.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/ScreenPair.iconset"
binaries=()
for arch in "${arches[@]}"; do
    flags=(-c release --arch "$arch" -Xswiftc -gnone)
    swift build "${flags[@]}" --product ScreenPair
    bin="$(swift build "${flags[@]}" --show-bin-path)"
    binaries+=("$bin/ScreenPair")
done
lipo -create "${binaries[@]}" -output "$app/Contents/MacOS/ScreenPair"
strip -S -x "$app/Contents/MacOS/ScreenPair"
cp Bundle/Info.plist "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE"
swift scripts/render-icon.swift "$stage/ScreenPair.iconset"
iconutil -c icns -o "$app/Contents/Resources/ScreenPair.icns" "$stage/ScreenPair.iconset"
codesign --force --sign "${identity:--}" --options runtime "$app"
codesign --verify --strict "$app"
archive="ScreenPair-$version-$variant.zip"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$stage/$archive"
if [[ -e dist/ScreenPair.app ]]; then
    test "$(plutil -extract CFBundleIdentifier raw dist/ScreenPair.app/Contents/Info.plist)" = io.github.foolyuyu.ScreenPair
    mv dist/ScreenPair.app "$stage/previous.app"
fi
mv "$app" dist/ScreenPair.app
mv "$stage/$archive" "dist/$archive"
(cd dist && shasum -a 256 "$archive" > "$archive.sha256")
echo "dist/$archive"
