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
# Build only the pinned source tree, including when cross-building on Intel.
m1ddc_tag=v1.3.4
m1ddc_commit=13d3c78010cf0d6e04cbfd5875cf55c2eaa2d5c7
git clone --quiet --depth 1 --branch "$m1ddc_tag" https://github.com/waydabber/m1ddc.git "$stage/upstream"
test "$(git -C "$stage/upstream" rev-parse HEAD)" = "$m1ddc_commit"
mkdir "$stage/m1ddc" "$app/Contents/Helpers"
git -C "$stage/upstream" archive "$m1ddc_commit" | tar -xf - -C "$stage/m1ddc"
make -s -C "$stage/m1ddc" binary CC="xcrun clang -arch arm64 -mmacosx-version-min=14.0"
cp "$stage/m1ddc/m1ddc" "$app/Contents/Helpers/"
cp "$stage/m1ddc/LICENSE" "$app/Contents/Resources/m1ddc-LICENSE.txt"
codesign --force --sign "${identity:--}" --options runtime "$app/Contents/Helpers/m1ddc"
codesign --force --sign "${identity:--}" --options runtime "$app"
codesign --verify --strict --deep "$app"
archive="ScreenPair-$version-$variant.zip"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$stage/$archive"
if [[ -n "$identity" && "$identity" != "-" ]]; then
    bundle_id="$(plutil -extract CFBundleIdentifier raw Bundle/Info.plist)"
    codesign --sign "$identity" --identifier "$bundle_id" --detached "$stage/$archive.sig" "$stage/$archive"
    requirement="$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')"
    test -n "$requirement"
    codesign --verify --strict --detached "$stage/$archive.sig" -R="$requirement" "$stage/$archive"
fi
if [[ -e dist/ScreenPair.app ]]; then
    test "$(plutil -extract CFBundleIdentifier raw dist/ScreenPair.app/Contents/Info.plist)" = io.github.foolyuyu.ScreenPair
    mv dist/ScreenPair.app "$stage/previous.app"
fi
mv "$app" dist/ScreenPair.app
mv "$stage/$archive" "dist/$archive"
if [[ -f "$stage/$archive.sig" ]]; then
    mv "$stage/$archive.sig" "dist/$archive.sig"
else
    rm -f "dist/$archive.sig"
fi
(cd dist && shasum -a 256 "$archive" > "$archive.sha256")
echo "dist/$archive"
