#!/bin/bash
# PCLink CrossOver/Wine Bridge — uninstaller: restores the original
# ftd2xx.dll and removes the daemon, venv, and launcher app.
set -euo pipefail

restore_in() {  # $1 = root, $2 = maxdepth
    [ -d "$1" ] || return 0
    find "$1" -maxdepth "$2" -name "ftd2xx.dll.orig" 2>/dev/null | while read -r ORIG; do
        cp "$ORIG" "${ORIG%.orig}"
        echo "Restored original ftd2xx.dll in $(dirname "$ORIG")"
    done
}

restore_in "$HOME/Library/Application Support/CrossOver/Bottles" 6
restore_in "${WINEPREFIX:-$HOME/.wine}/drive_c" 5

launchctl bootout "gui/$(id -u)/com.pclink.bridge" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.pclink.bridge.plist"
pkill -f "pclink-bridge/daemon.py" 2>/dev/null || true
rm -rf "$HOME/.pclink-bridge"
rm -rf "$HOME/Applications/PCLink G5 (ECU).app"
echo "Bridge removed. PCLink is back to its stock (non-working-on-mac) USB stack."
