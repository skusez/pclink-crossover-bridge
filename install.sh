#!/bin/bash
# PCLink CrossOver Bridge — installer
#
# Lets PCLink G5 (running in CrossOver on macOS) talk to a Link ECU
# over USB. Run this AFTER installing CrossOver and PCLink G5.
#
# Usage:  ./install.sh
set -euo pipefail

BRIDGE_DIR="$HOME/.pclink-bridge"
BOTTLES="$HOME/Library/Application Support/CrossOver/Bottles"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

step() { printf "\n\033[1;36m==> %s\033[0m\n" "$*"; }
die()  { printf "\n\033[1;31mERROR: %s\033[0m\n" "$*" >&2; exit 1; }

# ---------------------------------------------------------------- checks
step "Checking prerequisites"

[ "$(uname)" = "Darwin" ] || die "This installer is for macOS."

command -v brew >/dev/null 2>&1 || die "Homebrew is required. Install it from https://brew.sh then re-run."

[ -d "$BOTTLES" ] || die "CrossOver bottles folder not found. Install CrossOver and create a bottle with PCLink G5 first."

# find the PCLink G5 install inside any bottle
PCLINK_EXE="$(find "$BOTTLES" -maxdepth 5 -path "*/PCLink G5/PCLink.exe" 2>/dev/null | head -1)"
[ -n "$PCLINK_EXE" ] || die "PCLink G5 not found in any CrossOver bottle. Install PCLink G5 inside a bottle first."
PCLINK_DIR="$(dirname "$PCLINK_EXE")"
echo "Found PCLink: $PCLINK_DIR"

# ---------------------------------------------------------------- deps
step "Installing dependencies (libusb via Homebrew)"
brew list --versions libusb >/dev/null 2>&1 || brew install libusb

step "Setting up Python environment"
mkdir -p "$BRIDGE_DIR"
if [ ! -x "$BRIDGE_DIR/venv/bin/python" ]; then
    python3 -m venv "$BRIDGE_DIR/venv"
fi
"$BRIDGE_DIR/venv/bin/pip" install --quiet --upgrade pyftdi libusb1

# ---------------------------------------------------------------- daemon
step "Installing the bridge daemon"
cp "$REPO_DIR/daemon/daemon.py" "$BRIDGE_DIR/daemon.py"
cat > "$BRIDGE_DIR/start-bridge.sh" <<'EOF'
#!/bin/zsh
# PCLink ECU bridge daemon — run before launching PCLink in CrossOver.
# Logs: ~/.pclink-bridge/daemon.log
exec ~/.pclink-bridge/venv/bin/python -u ~/.pclink-bridge/daemon.py
EOF
chmod +x "$BRIDGE_DIR/start-bridge.sh"

# ---------------------------------------------------------------- shim dll
step "Installing the ftd2xx.dll shim into the bottle"
if [ ! -f "$PCLINK_DIR/ftd2xx.dll.orig" ]; then
    cp "$PCLINK_DIR/ftd2xx.dll" "$PCLINK_DIR/ftd2xx.dll.orig"
    echo "Original ftd2xx.dll backed up as ftd2xx.dll.orig"
fi
# use a locally built dll if present, else the prebuilt one
if command -v i686-w64-mingw32-gcc >/dev/null 2>&1 && [ "${BUILD_SHIM:-0}" = "1" ]; then
    echo "Building shim from source (BUILD_SHIM=1)..."
    (cd "$REPO_DIR/shim" && i686-w64-mingw32-gcc -shared -O2 -o ftd2xx.dll \
        ftd2xx_shim.c ftd2xx.def -lws2_32 -static-libgcc)
    cp "$REPO_DIR/shim/ftd2xx.dll" "$PCLINK_DIR/ftd2xx.dll"
else
    cp "$REPO_DIR/prebuilt/ftd2xx.dll" "$PCLINK_DIR/ftd2xx.dll"
fi

# restart the bottle so PCLink loads the new dll next launch
for WS in "/Applications/CrossOver.app" "$HOME/Applications/CrossOver.app"; do
    [ -x "$WS/Contents/SharedSupport/CrossOver/bin/wineserver" ] && \
        "$WS/Contents/SharedSupport/CrossOver/bin/wineserver" -k 2>/dev/null || true
done

# ---------------------------------------------------------------- launcher
step "Creating one-click launcher app"
LAUNCHER="$(find "$HOME/Applications/CrossOver" -maxdepth 2 -name "PCLink*.app" 2>/dev/null | head -1)"
if [ -n "$LAUNCHER" ]; then
    OSA_SRC="$(mktemp)"
    cat > "$OSA_SRC" <<EOF
do shell script "pgrep -f 'pclink-bridge/daemon.py' >/dev/null || { nohup \$HOME/.pclink-bridge/venv/bin/python -u \$HOME/.pclink-bridge/daemon.py > \$HOME/.pclink-bridge/daemon.log 2>&1 & sleep 1; }"
do shell script "open -a \"$LAUNCHER\""
EOF
    osacompile -o "$HOME/Applications/PCLink G5 (ECU).app" "$OSA_SRC"
    rm -f "$OSA_SRC"
    ICON="$LAUNCHER/Contents/Resources/CrossOverHelper.icns"
    [ -f "$ICON" ] && cp "$ICON" \
        "$HOME/Applications/PCLink G5 (ECU).app/Contents/Resources/applet.icns" && \
        touch "$HOME/Applications/PCLink G5 (ECU).app"
    echo "Launcher: ~/Applications/PCLink G5 (ECU).app"
else
    echo "NOTE: no CrossOver launcher app found — start the daemon manually"
    echo "      with ~/.pclink-bridge/start-bridge.sh before opening PCLink."
fi

# ---------------------------------------------------------------- done
step "Install complete!"
cat <<'EOF'

  To tune:
    1. Plug the ECU into USB (ECU powered by the car / bench supply)
    2. Open "PCLink G5 (ECU)" from ~/Applications  (drag it to your Dock!)
    3. In PCLink: Options > Connection > Port: USB, then connect (F3)

  Troubleshooting: check ~/.pclink-bridge/daemon.log

  IMPORTANT: this bridge is unofficial. It is solid for tuning and
  logging, but do ECU firmware updates from a real Windows machine,
  and never with a weak battery.
EOF
