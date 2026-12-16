#!/bin/bash
# 构建「磁盘监控」菜单栏 App（通用二进制：Apple 芯片 + Intel）
# 用法：./build.sh            构建到 build/DiskMonitor.app
#       ./build.sh install    构建并安装到 /Applications
#       ./build.sh dist       构建并打包成 build/DiskMonitor-<版本>.zip（发布用）
# 版本号：APP_VERSION / BUILD_NUMBER 环境变量，未设置时取 VERSION 文件 + ".0"
set -euo pipefail
cd "$(dirname "$0")"

APP_VERSION="${APP_VERSION:-$(tr -d ' \n' < VERSION).0}"
BUILD_NUMBER="${BUILD_NUMBER:-0}"

APP=build/DiskMonitor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library \
    -target "$arch-apple-macos14.0" \
    Sources/*.swift -o "build/obj/DiskMonitor-$arch"
done
lipo -create build/obj/DiskMonitor-arm64 build/obj/DiskMonitor-x86_64 \
  -output "$APP/Contents/MacOS/DiskMonitor"
cp Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleShortVersionString $APP_VERSION" \
  -c "Set :CFBundleVersion $BUILD_NUMBER" \
  "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "✅ 已构建：${APP}（版本 ${APP_VERSION}）"

case "${1:-}" in
  install)
    pkill -x DiskMonitor 2>/dev/null || true
    rm -rf /Applications/DiskMonitor.app
    cp -R "$APP" /Applications/
    echo "✅ 已安装到 /Applications/DiskMonitor.app"
    open /Applications/DiskMonitor.app
    ;;
  dist)
    ZIP="build/DiskMonitor-$APP_VERSION.zip"
    rm -f "$ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
    echo "✅ 已打包：${ZIP}"
    ;;
esac
