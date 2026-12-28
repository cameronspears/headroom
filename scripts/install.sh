#!/bin/sh
# Builds Headroom, installs it to /Applications, and (re)registers it to run at login.
set -e
cd "$(dirname "$0")/.."
./scripts/bundle.sh
# Copy first: if this fails (say /Applications isn't writable), the old Headroom is still running.
NEW=/Applications/.Headroom-new.app
rm -rf "$NEW" && ditto dist/Headroom.app "$NEW"
OLD=/Applications/Headroom.app/Contents/MacOS/Headroom
[ -x "$OLD" ] && "$OLD" --uninstall || true   # stops launchd's copy; waiting jobs are released
# A copy opened by hand isn't launchd's, so --uninstall doesn't stop it, and the new copy would see it and step aside.
# SIGTERM lets its waiting jobs go before it exits.
pkill -TERM -f "^$OLD" 2>/dev/null && sleep 1 || true
rm -rf /Applications/Headroom.app && mv "$NEW" /Applications/Headroom.app
/Applications/Headroom.app/Contents/MacOS/Headroom --install
if [ -f "$HOME/Library/LaunchAgents/dev.headroom.disk.plist" ]; then
  /Applications/Headroom.app/Contents/Resources/bin/headroom disk install
fi
echo
echo "Headroom is installed and running. It holds back crowds of agent jobs; turn that off in Settings to only watch. To connect it to Codex, Claude Code, or Antigravity, run"
echo "  /Applications/Headroom.app/Contents/Resources/bin/headroom hook install"
