#!/bin/sh
# Renders assets/icon.svg into assets/Observer.icns (the app icon that
# scripts/build-app.sh puts in the bundle). Run it after changing the SVG and
# commit the result; building the app does not need it.
#
# Needs rsvg-convert (brew install librsvg) and iconutil (part of macOS).
set -eu

repo="$(cd "$(dirname "$0")/.." && pwd)"
svg="$repo/assets/icon.svg"
command -v rsvg-convert >/dev/null || { echo "error: rsvg-convert not found (brew install librsvg)" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
set_dir="$work/Observer.iconset"
mkdir "$set_dir"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    rsvg-convert -w "$size" -h "$size" "$svg" -o "$set_dir/icon_${size}x${size}.png"
    rsvg-convert -w "$double" -h "$double" "$svg" -o "$set_dir/icon_${size}x${size}@2x.png"
done
iconutil --convert icns --output "$repo/assets/Observer.icns" "$set_dir"
echo "wrote $repo/assets/Observer.icns"
