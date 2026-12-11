#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:-$PWD/dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd -P)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/hdmi-volume-dmg.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
root="$stage/image"
./build-app.sh "$root"
ln -s /Applications "$root/應用程式"
install -m 755 Packaging/移除.command "$root/移除.command"
cp "$root/HDMI Volume.app/Contents/Resources/AppIcon.icns" "$root/.VolumeIcon.icns"
xcrun SetFile -a C "$root"
hdiutil create -quiet -volname 'HDMI Volume' -srcfolder "$root" -fs HFS+ -format UDZO \
    -imagekey zlib-level=9 "$stage/HDMIVolume.dmg"
hdiutil verify -quiet "$stage/HDMIVolume.dmg"
(cd "$stage" && shasum -a 256 HDMIVolume.dmg > SHA256SUMS.txt)
mv "$stage/HDMIVolume.dmg" "$stage/SHA256SUMS.txt" "$output/"
echo "$output/HDMIVolume.dmg"
