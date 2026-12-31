#!/bin/bash
# My desk — build & install from source (macOS 14+)
# Usage: ./build.sh
# Optional env:
#   BUNDLE_ID=com.yourname.mydesk   bundle identifier (default: com.example.mydesk)
#   SIGN_IDENTITY="Developer ID Application: ..."  signing identity (default: ad-hoc)
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/My desk.app"
BUNDLE_ID="${BUNDLE_ID:-com.example.mydesk}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Optional assets (not included in this repo; see assets/README.md)
for f in assets/menubar.png assets/menubar@2x.png; do
  [ -f "$f" ] && cp "$f" "$APP/Contents/Resources/"
done
ICON_KEY=""
if [ -f assets/AppIcon.png ]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s assets/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) assets/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  ICON_KEY="  <key>CFBundleIconFile</key><string>AppIcon</string>"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>My desk</string>
  <key>CFBundleDisplayName</key><string>My desk</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleExecutable</key><string>My desk</string>
$ICON_KEY
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSCalendarsFullAccessUsageDescription</key>
  <string>在桌面卡片上显示您未来7天的日历事件。</string>
  <key>NSRemindersFullAccessUsageDescription</key>
  <string>在桌面卡片上显示、新增和完成您的提醒事项。</string>
  <key>NSLocationWhenInUseUsageDescription</key>
  <string>在中间大时钟下显示您所在地的天气。</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>把外接硬盘图标排到屏幕左边；读取 Apple Music 正在播放的歌曲并控制播放。</string>
</dict>
</plist>
PLIST

swiftc -O -framework AppKit -framework SwiftUI -framework EventKit -framework CoreLocation \
  main.swift -o "$APP/Contents/MacOS/My desk"

# Signing: ad-hoc by default. For distribution, sign with your own Developer ID
# and notarize; ad-hoc builds may be blocked by Gatekeeper on other Macs
# (right-click the app and choose Open the first time).
if [ -n "$SIGN_IDENTITY" ]; then
  codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP"
else
  codesign --force --deep --sign - "$APP"
fi

pkill -x "My desk" 2>/dev/null || true
sleep 1
open "$APP"
echo "Installed and launched: $APP"
echo "Config: ~/Library/Application Support/MyDesk/config.json"
