#!/usr/bin/env python3
"""PCLink D2XX daemon v2: async-libusb server driving the Link ECU FTDI.

v1 used pyftdi's synchronous reads: between two reads no USB request is
pending, so the FT232H's 1KB FIFO overflows during any host-side stall
at 4.8Mbaud (~2ms budget). That lost bytes mid-download.

v2 mirrors what Windows D2XX does: N async bulk-IN transfers are queued
at the kernel at all times, so the chip always has somewhere to put
data regardless of Python scheduling.

TCP protocol (unchanged, shim-compatible), port 45301, first byte:
  'C' control: ENUM / OPEN / BAUD n / LINE b s p / PURGE / CLOSE
  'D' data:    raw bidirectional stream
"""
import socket
import struct
import threading
import time
import queue

import usb1
from pyftdi.ftdi import Ftdi

VID, PID = 0x0403, 0x7069
HOST, PORT = "127.0.0.1", 45301
EP_IN, EP_OUT = 0x81, 0x02
IFACE = 0
SIO_IDX = 1          # FTDI wIndex for single-channel H chip
NUM_URBS = 32
URB_SIZE = 16384
LATENCY_MS = 1

# FTDI vendor requests
SIO_RESET, SIO_SET_FLOW, SIO_SET_BAUD, SIO_SET_DATA = 0, 2, 3, 4
SIO_SET_LATENCY = 9
RESET_ALL, PURGE_RX, PURGE_TX = 0, 1, 2

PARITY_BITS = {0: 0, 1: 1, 2: 2, 3: 3, 4: 4}   # N O E M S -> FTDI codes
STOP_BITS = {0: 0, 1: 1, 2: 2}                 # 1 / 1.5 / 2


class BaudMath(Ftdi):
    """pyftdi's divisor math without a device."""
    def __init__(self):
        self._index = SIO_IDX
    @property
    def device_version(self):
        return 0x0900          # FT232H
    @property
    def is_H_series(self):
        return True
    @property
    def is_bitbang_enabled(self):
        return False


class Daemon:
    def __init__(self):
        self.ctx = None
        self.handle = None
        self.mps = 512
        self.transfers = []
        self.usb_lock = threading.Lock()
        self.rx_queue = queue.Queue()
        self.data_client = None
        self.data_lock = threading.Lock()
        self.usb_serial = "LINKECU"
        self.usb_desc = "Link ECU"
        self.baud_math = BaudMath()
        threading.Thread(target=self.rx_sender, daemon=True).start()

    # ---------------- USB ----------------
    def ensure_usb(self):
        with self.usb_lock:
            if self.handle is not None:
                return True
            try:
                self.ctx = usb1.USBContext()
                h = self.ctx.openByVendorIDAndProductID(VID, PID)
                if h is None:
                    print("[daemon] device not found")
                    return False
                dev = h.getDevice()
                try:
                    self.usb_serial = h.getASCIIStringDescriptor(
                        dev.getSerialNumberDescriptor()) or "LINKECU"
                    self.usb_desc = h.getASCIIStringDescriptor(
                        dev.getProductDescriptor()) or "Link ECU"
                except Exception:
                    pass
                for cfg in dev.iterConfigurations():
                    for intf in cfg:
                        for setting in [intf[0]]:
                            for ep in setting:
                                if ep.getAddress() == EP_IN:
                                    self.mps = ep.getMaxPacketSize()
                h.claimInterface(IFACE)
                # reset, purge, latency — mirror FT_Open defaults
                self._ctrl(h, SIO_RESET, RESET_ALL)
                self._ctrl(h, SIO_SET_LATENCY, LATENCY_MS)
                self._ctrl(h, SIO_SET_FLOW, 0)
                self.handle = h
                print(f"[daemon] USB claimed: serial={self.usb_serial!r} "
                      f"desc={self.usb_desc!r} mps={self.mps}")
            except Exception as e:
                print(f"[daemon] USB open failed: {e}")
                self.ctx = None
                return False
        # async read pipeline + event loop
        self.transfers = []
        for _ in range(NUM_URBS):
            t = self.handle.getTransfer()
            t.setBulk(EP_IN, URB_SIZE, callback=self._on_in, timeout=0)
            t.submit()
            self.transfers.append(t)
        threading.Thread(target=self._event_loop, args=(self.ctx,),
                         daemon=True).start()
        return True

    def teardown_usb(self):
        """Drop a dead/stale device so the next ENUM can reclaim it
        (e.g. after the ECU power-cycles and re-enumerates)."""
        with self.usb_lock:
            h, ctx = self.handle, self.ctx
            self.handle = None
            self.ctx = None
        if h is None:
            return
        print("[daemon] tearing down stale USB state")
        for t in self.transfers:
            try:
                t.cancel()
            except Exception:
                pass
        self.transfers = []
        time.sleep(0.35)  # let the event loop thread notice and exit
        try:
            h.close()
        except Exception:
            pass
        try:
            ctx.close()
        except Exception:
            pass

    def _ctrl(self, h, req, value, index=SIO_IDX):
        h.controlWrite(0x40, req, value, index, b"", timeout=1000)

    def _on_in(self, transfer):
        if transfer.getStatus() == usb1.TRANSFER_COMPLETED:
            n = transfer.getActualLength()
            if n:
                raw = bytes(transfer.getBuffer()[:n])
                # strip 2 modem-status bytes per max-packet chunk
                payload = b"".join(
                    raw[i + 2:i + self.mps]
                    for i in range(0, n, self.mps))
                if payload:
                    self.rx_queue.put(payload)
            try:
                transfer.submit()
            except Exception:
                pass
        elif transfer.getStatus() in (usb1.TRANSFER_CANCELLED,):
            pass
        else:
            try:
                transfer.submit()
            except Exception:
                pass

    def _event_loop(self, ctx):
        while self.ctx is ctx and self.handle is not None:
            try:
                ctx.handleEventsTimeout(0.2)
            except Exception as e:
                print(f"[daemon] event loop error: {e}")
                return

    # ---------------- data plumbing ----------------
    def rx_sender(self):
        burst = 0
        first = b""
        while True:
            try:
                b = self.rx_queue.get(timeout=0.25)
            except queue.Empty:
                if burst:
                    print(f"[daemon] ECU->PC burst {burst}B, starts: "
                          f"{first[:16].hex(' ')}")
                    burst = 0
                    first = b""
                continue
            if not burst:
                first = b
            burst += len(b)
            with self.data_lock:
                c = self.data_client
            if c is not None:
                try:
                    c.sendall(b)
                except OSError:
                    pass

    # ---------------- control ----------------
    def dispatch(self, line):
        """USB-error-safe wrapper: a vanished device (ECU power cycle)
        tears down state and retries once — the device usually
        re-enumerates within moments."""
        try:
            return self._dispatch(line)
        except usb1.USBError as e:
            print(f"[daemon] USB error: {e} — resetting")
            self.teardown_usb()
            try:
                return self._dispatch(line)
            except usb1.USBError:
                return "ERR usb gone"
        except Exception as e:
            print(f"[daemon] dispatch error: {e}")
            return f"ERR {e}"

    def _dispatch(self, line):
        parts = line.split()
        if not parts:
            return "ERR empty"
        cmd = parts[0].upper()
        print(f"[daemon] ctrl: {line}")
        if cmd == "ENUM":
            n = 1 if self.ensure_usb() else 0
            return f"OK {n} {self.usb_serial}|{self.usb_desc}"
        if cmd == "OPEN":
            return "OK" if self.ensure_usb() else "ERR no device"
        if cmd == "BAUD" and len(parts) == 2:
            if not self.ensure_usb():
                return "ERR no device"
            est, value, index = self.baud_math._convert_baudrate(
                int(parts[1]))
            self.handle.controlWrite(0x40, SIO_SET_BAUD, value, index,
                                     b"", timeout=1000)
            print(f"[daemon] actual baud: {est}")
            return "OK"
        if cmd == "LINE" and len(parts) == 4:
            if not self.ensure_usb():
                return "ERR no device"
            bits, stop, par = (int(p) for p in parts[1:4])
            value = (bits & 0xFF) | (PARITY_BITS.get(par, 0) << 8) \
                | (STOP_BITS.get(stop, 0) << 11)
            self._ctrl(self.handle, SIO_SET_DATA, value)
            return "OK"
        if cmd == "PURGE":
            if self.handle is not None:
                self._ctrl(self.handle, SIO_RESET, PURGE_RX)
                self._ctrl(self.handle, SIO_RESET, PURGE_TX)
                # drop anything already queued host-side
                try:
                    while True:
                        self.rx_queue.get_nowait()
                except queue.Empty:
                    pass
            return "OK"
        if cmd == "CLOSE":
            return "OK"
        return f"ERR unknown {cmd}"

    def handle_control(self, conn):
        buf = b""
        while True:
            try:
                chunk = conn.recv(256)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                resp = self.dispatch(line.decode(errors="replace").strip())
                try:
                    conn.sendall((resp + "\n").encode())
                except OSError:
                    return

    def handle_data(self, conn):
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        with self.data_lock:
            old = self.data_client
            self.data_client = conn
        if old is not None:
            try:
                old.close()
            except OSError:
                pass
        print("[daemon] data channel attached")
        while True:
            try:
                data = conn.recv(4096)
            except OSError:
                break
            if not data:
                break
            with self.usb_lock:
                h = self.handle
            if h is None:
                break
            try:
                h.bulkWrite(EP_OUT, data, timeout=2000)
            except usb1.USBError as e:
                print(f"[daemon] USB write error: {e} — resetting")
                self.teardown_usb()
                break
            except Exception as e:
                print(f"[daemon] USB write error: {e}")
                break
        with self.data_lock:
            if self.data_client is conn:
                self.data_client = None
        print("[daemon] data channel detached")

    def serve(self):
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind((HOST, PORT))
        srv.listen(4)
        print(f"[daemon] v2 (async) listening on {HOST}:{PORT}, "
              f"{NUM_URBS}x{URB_SIZE}B URBs queued")
        while True:
            conn, _ = srv.accept()
            try:
                tag = conn.recv(1)
            except OSError:
                continue
            if tag == b"C":
                threading.Thread(target=self.handle_control,
                                 args=(conn,), daemon=True).start()
            elif tag == b"D":
                threading.Thread(target=self.handle_data,
                                 args=(conn,), daemon=True).start()
            else:
                conn.close()


if __name__ == "__main__":
    Daemon().serve()
