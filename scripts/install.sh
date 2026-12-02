#!/bin/sh
# Builds Headroom, installs it to /Applications, and (re)registers it to run at login.
set -e
cd "$(dirname "$0")/.."
./scripts/bundle.sh
OLD=/Applications/Headroom.app/Contents/MacOS/Headroom
[ -x "$OLD" ] && "$OLD" --uninstall || true   # stops the running copy; waiting jobs are released
rm -rf /Applications/Headroom.app && ditto dist/Headroom.app /Applications/Headroom.app
/Applications/Headroom.app/Contents/MacOS/Headroom --install
echo
echo "Headroom is installed and running. It holds back crowds of agent jobs; turn that off in Settings to only watch. To connect it to Claude Code:"
echo "  /Applications/Headroom.app/Contents/Resources/bin/headroom hook install"
