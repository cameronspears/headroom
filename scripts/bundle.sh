#!/bin/sh
# Builds Headroom.app (menu bar app) and the `headroom` command into ./dist
set -e
cd "$(dirname "$0")/.."
swift build -c release
APP=dist/Headroom.app
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"
cp .build/release/HeadroomBar "$APP/Contents/MacOS/Headroom"
cp .build/release/headroom dist/headroom
cp .build/release/headroom "$APP/Contents/Resources/bin/headroom"   # stable path for the Claude Code hook
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.headroom.app</string>
  <key>CFBundleName</key><string>Headroom</string>
  <key>CFBundleExecutable</key><string>Headroom</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP/Contents/Resources/bin/headroom"
codesign --force --sign - "$APP"
echo "Built $APP"
