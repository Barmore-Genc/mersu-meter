#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Turns Resources/MersuMeter.svg into Resources/AppIcon.icns. Run by hand after
# the artwork changes; build.sh copies the committed icns into the bundle. Needs
# rsvg-convert (librsvg) and ImageMagick, which no build depends on.

SVG=Resources/MersuMeter.svg
ICNS=Resources/AppIcon.icns
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# macOS icons sit in an 824-point shape centered on a 1024-point canvas, with a
# soft shadow, so the artwork lines up with the other icons in the Dock.
rsvg-convert -w 824 -h 824 "$SVG" -o "$WORK/art.png"
magick "$WORK/art.png" \( +clone -background black -shadow 35x12+0+12 \) \
    +swap -background none -layers merge +repage \
    -gravity center -background none -extent 1024x1024 \
    "$WORK/icon_512x512@2x.png"

ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z $size $size "$WORK/icon_512x512@2x.png" \
        --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) "$WORK/icon_512x512@2x.png" \
        --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
mv "$WORK/icon_512x512@2x.png" "$ICONSET/icon_512x512@2x.png"

iconutil -c icns "$ICONSET" -o "$ICNS"
echo "wrote $ICNS"
