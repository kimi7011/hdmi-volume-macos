#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:-$PWD/dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd -P)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/hdmi-volume-build.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
app="$temp/HDMI Volume.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
xcrun clang -arch arm64 -mmacosx-version-min=14.2 -std=c11 -O2 -Wall -Wextra -Werror \
    -c AudioBuffer/HDMIRing.c -o "$temp/HDMIRing.o"
xcrun swiftc -target arm64-apple-macos14.2 -O \
    -import-objc-header AudioBuffer/HDMIRing.h Sources/*.swift "$temp/HDMIRing.o" \
    -framework AppKit -framework AudioToolbox -framework CoreAudio \
    -o "$app/Contents/MacOS/HDMIVolume"
cp Sources/Info.plist "$app/Contents/Info.plist"
xcrun swift Assets/RenderAppIcon.swift "$temp/AppIcon.iconset"
iconutil -c icns "$temp/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
install -m 755 Packaging/activate-at-login.sh "$app/Contents/Resources/activate-at-login.sh"
./Driver/build.sh "$app/Contents/Resources"
driver="$app/Contents/Resources/HDMIVolume.driver"
hash="$(codesign -dvvv "$driver" 2>&1 | sed -n 's/^CDHash=//p')"
[[ "$hash" =~ ^[0-9a-f]{40}$ ]]
plutil -insert HDMIDriverCDHash -string "$hash" "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE"
codesign --force --sign "${HDMI_SIGNING_IDENTITY:--}" "$app"
codesign --verify --deep --strict "$app"
ditto "$app" "$output/HDMI Volume.app"
