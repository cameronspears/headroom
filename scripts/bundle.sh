#!/bin/sh
# Builds Headroom.app (menu bar app) and the `headroom` command into ./dist
set -e
cd "$(dirname "$0")/.."
swift build -c release
APP=dist/Headroom.app
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin" "$APP/Contents/Library/LaunchAgents"
cp .build/release/HeadroomBar "$APP/Contents/MacOS/Headroom"
cp .build/release/headroom dist/headroom
cp .build/release/headroom "$APP/Contents/Resources/bin/headroom"   # stable path for the Claude Code hook
# Login agent: start at login, restart after a crash (but not after a normal quit).
cat > "$APP/Contents/Library/LaunchAgents/dev.headroom.agent.plist" <<AGENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>dev.headroom.agent</string>
  <key>BundleProgram</key><string>Contents/MacOS/Headroom</string>
  <key>AssociatedBundleIdentifiers</key><array><string>dev.headroom.app</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
AGENT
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
