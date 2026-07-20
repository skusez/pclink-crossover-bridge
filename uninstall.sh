#!/bin/bash
# PCLink CrossOver Bridge — uninstaller: restores the original ftd2xx.dll
# and removes the daemon, venv, and launcher app.
set -euo pipefail

BOTTLES="$HOME/Library/Application Support/CrossOver/Bottles"

ORIG="$(find "$BOTTLES" -maxdepth 5 -name "ftd2xx.dll.orig" 2>/dev/null | head -1)"
if [ -n "$ORIG" ]; then
    cp "$ORIG" "${ORIG%.orig}"
    echo "Restored original ftd2xx.dll in $(dirname "$ORIG")"
fi

pkill -f "pclink-bridge/daemon.py" 2>/dev/null || true
rm -rf "$HOME/.pclink-bridge"
rm -rf "$HOME/Applications/PCLink G5 (ECU).app"
echo "Bridge removed. PCLink is back to its stock (non-working-on-mac) USB stack."
