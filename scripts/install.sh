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
echo
echo "Headroom is installed and running in watch mode. To connect it to Claude Code:"
echo "  /Applications/Headroom.app/Contents/Resources/bin/headroom hook install"
