#!/bin/bash
# PCLink CrossOver/Wine Bridge — installer
#
# Lets PCLink G5 (running under CrossOver OR plain Wine on macOS) talk
# to a Link ECU over USB. Run this AFTER installing PCLink G5 in your
# CrossOver bottle or Wine prefix.
#
# Usage:
#   ./install.sh                     # auto-detect CrossOver / Wine
#   PCLINK_DIR=/path/to/PCLink\ G5 ./install.sh   # explicit override
#   BUILD_SHIM=1 ./install.sh        # compile the DLL yourself (mingw-w64)
set -euo pipefail

BRIDGE_DIR="$HOME/.pclink-bridge"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

step() { printf "\n\033[1;36m==> %s\033[0m\n" "$*"; }
die()  { printf "\n\033[1;31mERROR: %s\033[0m\n" "$*" >&2; exit 1; }

# ---------------------------------------------------------------- checks
step "Checking prerequisites"

[ "$(uname)" = "Darwin" ] || die "This installer is for macOS."

command -v brew >/dev/null 2>&1 || die "Homebrew is required. Install it from https://brew.sh then re-run."

# ---- find PCLink G5 in a CrossOver bottle or a Wine prefix ----
PCLINK_EXE=""
FLAVOR=""

find_pclink() {  # $1 = root dir to search
    [ -d "$1" ] || return 0
    find "$1" -maxdepth "${2:-6}" -path "*/PCLink G5/PCLink.exe" 2>/dev/null | head -1
}

if [ -n "${PCLINK_DIR:-}" ]; then
    [ -f "$PCLINK_DIR/PCLink.exe" ] || die "PCLINK_DIR set but no PCLink.exe inside it."
    PCLINK_EXE="$PCLINK_DIR/PCLink.exe"
    FLAVOR="custom"
fi

if [ -z "$PCLINK_EXE" ]; then
    PCLINK_EXE="$(find_pclink "$HOME/Library/Application Support/CrossOver/Bottles" 6)"
    [ -n "$PCLINK_EXE" ] && FLAVOR="crossover"
fi

if [ -z "$PCLINK_EXE" ]; then
    for PREFIX in "${WINEPREFIX:-}" "$HOME/.wine"; do
        [ -n "$PREFIX" ] || continue
        PCLINK_EXE="$(find_pclink "$PREFIX/drive_c" 5)"
        if [ -n "$PCLINK_EXE" ]; then
            FLAVOR="wine"
            WINE_PREFIX_DIR="$PREFIX"
            break
        fi
    done
fi

[ -n "$PCLINK_EXE" ] || die "PCLink G5 not found.
Searched: CrossOver bottles, \$WINEPREFIX, ~/.wine
Install PCLink G5 first, or point me at it:  PCLINK_DIR='/path/to/PCLink G5' ./install.sh"

PCLINK_DIR="$(dirname "$PCLINK_EXE")"
echo "Found PCLink ($FLAVOR): $PCLINK_DIR"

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
# PCLink ECU bridge daemon — run before launching PCLink.
# Logs: ~/.pclink-bridge/daemon.log
exec ~/.pclink-bridge/venv/bin/python -u ~/.pclink-bridge/daemon.py
EOF
chmod +x "$BRIDGE_DIR/start-bridge.sh"

# ---------------------------------------------------------------- shim dll
step "Installing the ftd2xx.dll shim"
if [ ! -f "$PCLINK_DIR/ftd2xx.dll.orig" ]; then
    cp "$PCLINK_DIR/ftd2xx.dll" "$PCLINK_DIR/ftd2xx.dll.orig"
    echo "Original ftd2xx.dll backed up as ftd2xx.dll.orig"
fi
if command -v i686-w64-mingw32-gcc >/dev/null 2>&1 && [ "${BUILD_SHIM:-0}" = "1" ]; then
    echo "Building shim from source (BUILD_SHIM=1)..."
    (cd "$REPO_DIR/shim" && i686-w64-mingw32-gcc -shared -O2 -o ftd2xx.dll \
        ftd2xx_shim.c ftd2xx.def -lws2_32 -static-libgcc)
    cp "$REPO_DIR/shim/ftd2xx.dll" "$PCLINK_DIR/ftd2xx.dll"
else
    cp "$REPO_DIR/prebuilt/ftd2xx.dll" "$PCLINK_DIR/ftd2xx.dll"
fi

# restart wine so PCLink loads the new dll on next launch
case "$FLAVOR" in
    crossover)
        for WS in "/Applications/CrossOver.app" "$HOME/Applications/CrossOver.app"; do
            [ -x "$WS/Contents/SharedSupport/CrossOver/bin/wineserver" ] && \
                "$WS/Contents/SharedSupport/CrossOver/bin/wineserver" -k 2>/dev/null || true
        done
        ;;
    wine)
        command -v wineserver >/dev/null 2>&1 && \
            WINEPREFIX="$WINE_PREFIX_DIR" wineserver -k 2>/dev/null || true
        ;;
esac

# ---------------------------------------------------------------- autostart
step "Installing LaunchAgent (daemon starts at login, restarts if it dies)"
if [ "${NO_AUTOSTART:-0}" = "1" ]; then
    echo "Skipped (NO_AUTOSTART=1). Start manually with ~/.pclink-bridge/start-bridge.sh"
else
    PLIST="$HOME/Library/LaunchAgents/com.pclink.bridge.plist"
    mkdir -p "$HOME/Library/LaunchAgents"
    sed "s|__HOME__|$HOME|g" "$REPO_DIR/launchd/com.pclink.bridge.plist.template" > "$PLIST"
    pkill -f "pclink-bridge/daemon.py" 2>/dev/null || true
    launchctl bootout "gui/$(id -u)/com.pclink.bridge" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || true
    sleep 2
    if launchctl print "gui/$(id -u)/com.pclink.bridge" 2>/dev/null | grep -q "state = running"; then
        echo "LaunchAgent active — daemon survives reboots."
    else
        echo "WARNING: LaunchAgent did not start; use ~/.pclink-bridge/start-bridge.sh"
    fi
fi

# ---------------------------------------------------------------- launcher
step "Creating one-click launcher app"
make_launcher() {  # $1 = shell command that opens PCLink
    local OSA_SRC
    OSA_SRC="$(mktemp)"
    cat > "$OSA_SRC" <<EOF
do shell script "pgrep -f 'pclink-bridge/daemon.py' >/dev/null || { nohup \$HOME/.pclink-bridge/venv/bin/python -u \$HOME/.pclink-bridge/daemon.py > \$HOME/.pclink-bridge/daemon.log 2>&1 & sleep 1; }"
do shell script "$1"
EOF
    osacompile -o "$HOME/Applications/PCLink G5 (ECU).app" "$OSA_SRC"
    rm -f "$OSA_SRC"
    echo "Launcher: ~/Applications/PCLink G5 (ECU).app"
}

mkdir -p "$HOME/Applications"
if [ "$FLAVOR" = "crossover" ]; then
    CX_APP="$(find "$HOME/Applications/CrossOver" -maxdepth 2 -name "PCLink*.app" 2>/dev/null | head -1)"
    if [ -n "$CX_APP" ]; then
        make_launcher "open -a \\\"$CX_APP\\\""
        ICON="$CX_APP/Contents/Resources/CrossOverHelper.icns"
        [ -f "$ICON" ] && cp "$ICON" \
            "$HOME/Applications/PCLink G5 (ECU).app/Contents/Resources/applet.icns" && \
            touch "$HOME/Applications/PCLink G5 (ECU).app"
    else
        echo "NOTE: no CrossOver launcher app found — start the daemon manually"
        echo "      with ~/.pclink-bridge/start-bridge.sh before opening PCLink."
    fi
elif [ "$FLAVOR" = "wine" ] && command -v wine >/dev/null 2>&1; then
    WINE_BIN="$(command -v wine)"
    # C:-style path for wine (prefix-relative)
    WIN_PATH="C:\\\\${PCLINK_EXE#"$WINE_PREFIX_DIR"/drive_c/}"
    WIN_PATH="${WIN_PATH//\//\\\\}"
    make_launcher "WINEPREFIX=\\\"$WINE_PREFIX_DIR\\\" \\\"$WINE_BIN\\\" \\\"$WIN_PATH\\\" >/dev/null 2>&1 &"
else
    echo "NOTE: couldn't build a launcher for flavor '$FLAVOR' — start the"
    echo "      daemon manually with ~/.pclink-bridge/start-bridge.sh first."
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
