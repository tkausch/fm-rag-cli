#!/bin/sh
# Rebuilds Support/AppIcon.icns from img/app-icon.svg. Run it after changing the SVG and
# commit the result; the release build uses the committed .icns, so CI needs no SVG renderer.
#
# Quick Look renders the SVG (gradients included) on white; ImageMagick then cuts it to the
# rounded tile with a transparent edge, and iconutil builds the .icns from the sizes macOS uses.
#
# Usage: scripts/make-icon.sh        Needs: qlmanage (macOS), magick (ImageMagick), iconutil.
set -eu
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

qlmanage -t -s 1024 -o "$work" img/app-icon.svg >/dev/null
# Keep only the 824 pt rounded square from the SVG (x 100–924, corner radius 185).
magick "$work/app-icon.svg.png" \
    \( -size 1024x1024 xc:none -fill white -draw "roundrectangle 100,100 923,923 185,185" \) \
    -compose CopyOpacity -composite "$work/icon-1024.png"

set_dir="$work/AppIcon.iconset"
mkdir "$set_dir"
for size in 16 32 128 256 512; do
    magick "$work/icon-1024.png" -resize "${size}x${size}" "$set_dir/icon_${size}x${size}.png"
    double=$((size * 2))
    magick "$work/icon-1024.png" -resize "${double}x${double}" "$set_dir/icon_${size}x${size}@2x.png"
done
iconutil -c icns -o Support/AppIcon.icns "$set_dir"
echo "Wrote Support/AppIcon.icns"
