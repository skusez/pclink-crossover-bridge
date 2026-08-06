# PCLink CrossOver/Wine Bridge

**Tune your Link ECU from a Mac.** This bridge lets [PCLink G5](https://linkecu.com/software-support/pclink-downloads/) — Link's Windows-only tuning software — running under [CrossOver](https://www.codeweavers.com/crossover) **or free [Wine](https://www.winehq.org/)** connect to a Link ECU over USB, at full speed (80–90 Hz realtime rate on an M4 MacBook).

No Windows VM. No kernel extensions. No SIP changes.

```
PCLink G5  ──►  ftd2xx.dll shim  ──►  TCP (localhost)  ──►  daemon  ──►  Link ECU
(CrossOver)     (this repo)                                (libusb)      (USB)
```

## Why this exists

Link ECUs use an FTDI FT232H USB chip flashed with a **custom product ID** (`0403:7069`). No macOS driver matches it — not Apple's built-in FTDI driver, not even FTDI's official VCP driver — so the ECU never shows up as a serial port, and Wine/CrossOver can't see it.

PCLink talks to the chip through FTDI's `ftd2xx.dll` (the D2XX direct-USB API). It imports just 10 functions from that DLL, **by ordinal**. This repo replaces the DLL inside the bottle with a shim that implements those 10 functions and forwards them over a local TCP socket to a small macOS daemon, which drives the FTDI chip directly from user space via libusb — no kernel driver needed, because nothing else has claimed the device.

The daemon keeps 32 asynchronous 16 KB USB read requests permanently queued (the same strategy as FTDI's Windows driver), which is what makes the link reliable at 4.8 Mbaud — the FT232H only has a 1 KB internal FIFO, so a naive synchronous reader silently drops bytes.

## Requirements

- Apple Silicon or Intel Mac
- [Homebrew](https://brew.sh)
- **One of:**
  - [CrossOver](https://www.codeweavers.com/crossover) (paid) with PCLink G5 installed in a bottle, or
  - free [Wine](https://www.winehq.org/): `brew install --cask wine-stable`, then install PCLink with `wine PCLinkG5_Setup.exe` (prefix at `~/.wine`; set `WINEPREFIX` if you use a custom one)
- A Link G4X/G5-family ECU that appears in `ioreg -p IOUSB` as `Link ECU` (VID `0x0403`, PID `0x7069`)

## Install

```bash
git clone https://github.com/skusez/pclink-crossover-bridge.git
cd pclink-crossover-bridge
./install.sh
```

The installer:
1. auto-detects PCLink in your CrossOver bottles or Wine prefix (override with `PCLINK_DIR='/path/to/PCLink G5' ./install.sh`)
2. installs `libusb` via Homebrew and sets up a Python venv in `~/.pclink-bridge`
3. backs up the original `ftd2xx.dll` (as `ftd2xx.dll.orig`) and installs the shim
4. installs a **LaunchAgent** so the daemon starts at login and restarts if it ever dies (skip with `NO_AUTOSTART=1 ./install.sh`)
5. creates **`PCLink G5 (ECU).app`** in `~/Applications` — a one-click launcher that starts the daemon and then PCLink (via CrossOver or Wine, whichever you have)

It ships a prebuilt shim DLL. To compile it yourself instead: `brew install mingw-w64`, then run with `BUILD_SHIM=1 ./install.sh` (or see [shim/build.sh](shim/build.sh)).

## Use

1. Plug the ECU into USB. The ECU itself must be powered (car ignition on, or bench supply) — USB only powers the comms chip, not the ECU's processor.
2. Open **PCLink G5 (ECU)** from `~/Applications` (drag it to your Dock).
3. In PCLink: **Options → Connection → Port: USB** (or Auto), then connect (**F3**). The ECU appears in *Search For ECU* like on Windows.

## Troubleshooting

| Symptom | Meaning |
|---|---|
| ECU not in *Search For ECU* | Daemon not running (`pgrep -f daemon.py`), or ECU not enumerating — check `ioreg -p IOUSB \| grep -i link`. With the LaunchAgent installed the daemon should always be up: `launchctl print gui/$(id -u)/com.pclink.bridge` |
| PCLink won't launch / hangs on startup | Orphaned Wine processes wedging the bottle. Check for ones dated days ago with `ps -eo pid,lstart,command \| grep '\.exe'`, then `pkill -9 -f 'system32'` and relaunch |
| `NOT_ENOUGH_BYTES_RET` | Host-side byte loss — check `~/.pclink-bridge/daemon.log`; make sure only one daemon instance runs |
| `Protocol Error` mid-session | Usually the **ECU browning out** (e.g. cranking with a weak battery). The USB side is Mac-powered and survives; the ECU's processor resets. Not a bridge fault. |
| Daemon says `device not found` | Another process has claimed the FTDI chip, or the ECU is unplugged |

The daemon logs every connection and control command to `~/.pclink-bridge/daemon.log`; it prints one summary line per data burst from the ECU.

## Uninstall

```bash
./uninstall.sh
```

Restores the original `ftd2xx.dll`, removes `~/.pclink-bridge` and the launcher app.

## How it works (the longer story)

- `shim/ftd2xx_shim.c` — a 32-bit Windows PE DLL (built with mingw-w64) exporting `FT_Open`, `FT_Close`, `FT_Read`, `FT_Write`, `FT_SetBaudRate`, `FT_SetDataCharacteristics`, `FT_SetTimeouts`, `FT_Purge`, `FT_CreateDeviceInfoList`, `FT_GetDeviceInfoDetail` at the exact ordinals PCLink imports (see [shim/ftd2xx.def](shim/ftd2xx.def)). D2XX read semantics (block until N bytes or timeout, return partial) are implemented client-side over a 1 MB ring buffer fed by a non-blocking socket. Control and data travel on separate sockets so a blocking read can never deadlock a write.
- `daemon/daemon.py` — claims USB interface 0 of `0403:7069` via [python-libusb1](https://pypi.org/project/libusb1/), speaks the FTDI vendor-request protocol directly (reset, purge, baud divisors, line params, latency timer), and streams bulk data. Baud divisor math is borrowed from [pyftdi](https://github.com/eblot/pyftdi). PCLink requests 4,687,500 baud; FT232H hardware quantizes this to 4,800,000 — same as the Windows driver does, so it's correct on both ends.

## Caveats — read this

- **Unofficial.** Not affiliated with Link Engine Management, CodeWeavers, or FTDI. If it breaks your ECU, your tune, or your engine, that's on you.
- Proven solid for **tuning, live gauges, and datalogging**. For **firmware updates**, use a real Windows machine — a dropped link mid-flash can brick an ECU, and no amount of bridge engineering makes that risk worth it.
- Don't crank or tune with a battery too weak to hold the ECU up — the ECU resets and drops the connection (on any OS).
- Only one process can own the USB device at a time; don't run two daemons.

## License

MIT — see [LICENSE](LICENSE).
