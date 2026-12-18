#!/bin/bash
# Makes the app icon's sizes from one 1024×1024 PNG: Scripts/make-icon.sh Design/Icon/icon-1024.png
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="${1:-Design/Icon/icon-1024.png}"
SET="Skyfall/Resources/Assets.xcassets/AppIcon.appiconset"
for size in 16 32 128 256 512; do
  sips -z $size $size "$SRC" --out "$SET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$SRC" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
done
echo "Icon sizes written to $SET"
