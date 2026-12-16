#!/bin/bash
# 由 make_icon.swift 生成 Resources/AppIcon.icns（改了图标设计后运行一次即可）
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
swift Icon/make_icon.swift "$TMP/icon_1024.png" >/dev/null
SET="$TMP/AppIcon.iconset"; mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
  d=$((s*2)); sips -z $d $d "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
mkdir -p Resources
iconutil -c icns "$SET" -o Resources/AppIcon.icns
cp "$TMP/icon_1024.png" Icon/icon_1024.png
rm -rf "$TMP"
echo "✅ 已生成 Resources/AppIcon.icns"
