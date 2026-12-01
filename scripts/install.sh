#!/bin/sh
# Builds Headroom, installs it to /Applications, and (re)registers it to run at login.
# macOS needs a short pause between unregistering the old build and registering the new one.
set -e
cd "$(dirname "$0")/.."
./scripts/bundle.sh
OLD=/Applications/Headroom.app/Contents/MacOS/Headroom
[ -x "$OLD" ] && "$OLD" --uninstall || true   # stops the running copy; waiting jobs are released
sleep 3
rm -rf /Applications/Headroom.app && ditto dist/Headroom.app /Applications/Headroom.app
/Applications/Headroom.app/Contents/MacOS/Headroom --install
# macOS sometimes refuses the first start after an update; one more unregister, pause, register fixes it.
sleep 8
if ! launchctl print "gui/$(id -u)/dev.headroom.agent" 2>/dev/null | grep -q 'state = running'; then
    /Applications/Headroom.app/Contents/MacOS/Headroom --uninstall
    sleep 3
    /Applications/Headroom.app/Contents/MacOS/Headroom --install
fi
echo
echo "Headroom is installed and running in watch mode. To connect it to Claude Code:"
echo "  /Applications/Headroom.app/Contents/Resources/bin/headroom hook install"
