#!/usr/bin/env python3
"""Reads or writes the Tang Nano 20K's BL616 (the USB debugger chip) flash
through its ROM bootloader. Put the BL616 in its bootloader first: hold the
UPDATE button (behind the HDMI socket) while plugging the board in; it then
shows up as a USB serial port (Bouffalo, 349b:6160, /dev/ttyACM*).

  bl616flash.py info                      boot info, flash JEDEC ID
  bl616flash.py read OUT.bin [SIZE]       dump the flash (default 4 MB)
  bl616flash.py write IN.bin [ADDR]       erase, write, verify (SHA-256 by
                                          the chip) at ADDR (default 0)

The ROM can't be overwritten: a failed write leaves the bootloader, so the
chip can always be written again (keep a dump of the original).
Options: --port (default the first /dev/ttyACM*)."""
import argparse
import glob
import hashlib
import struct
import sys
import time

import serial


class ISP:
    def __init__(self, port):
        self.s = serial.Serial(port, 2000000, timeout=2)
        self.s.write(b"BOUFFALOLAB5555RESET\x00\x01")
        time.sleep(0.05)
        self.s.reset_input_buffer()
        self.s.write(b"\x55" * 600)
        time.sleep(0.2)
        r = self.s.read(2)
        if r != b"OK":
            sys.exit(f"no handshake ({r!r}): is the BL616 in its bootloader?")
        time.sleep(0.05)
        self.s.reset_input_buffer()

    def cmd(self, cid, data=b"", resp=True, timeout=2):
        ln = struct.pack("<H", len(data))
        ck = (sum(ln) + sum(data)) & 0xFF
        self.s.timeout = timeout
        self.s.write(bytes([cid, ck]) + ln + data)
        r = self.s.read(2)
        if r != b"OK":
            r += self.s.read(2)
            raise RuntimeError(f"command {cid:#04x}: {r!r}")
        if not resp:
            return b""
        n = struct.unpack("<H", self.s.read(2))[0]
        d = self.s.read(n)
        if len(d) != n:
            raise RuntimeError(f"command {cid:#04x}: short reply")
        return d

    def setup_flash(self):
        bi = self.cmd(0x10)                     # get_boot_info
        sw = struct.unpack("<I", bi[8:12])[0]
        pin = (sw >> 14) & 0x3F
        # flash_set_para: pin, clock 0x41, io mode 1 (bflb-mcu-tool's defaults)
        self.cmd(0x3B, struct.pack("<I", pin | 0x41 << 8 | 1 << 16), resp=False)
        return bi

    def jedec(self):
        return self.cmd(0x36)[:3]

    def read(self, addr, n, chunk=2048):
        out = bytearray()
        while len(out) < n:
            c = min(chunk, n - len(out))
            out += self.cmd(0x32, struct.pack("<II", addr + len(out), c))
        return bytes(out)

    def sha(self, addr, n):
        return self.cmd(0x3D, struct.pack("<II", addr, n), timeout=30)

    def erase(self, start, end):                # end inclusive
        self.cmd(0x30, struct.pack("<II", start, end), resp=False, timeout=60)

    def write(self, addr, data, chunk=2048):
        for off in range(0, len(data), chunk):
            self.cmd(0x31, struct.pack("<I", addr + off) + data[off:off + chunk], resp=False, timeout=5)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["info", "read", "write"])
    ap.add_argument("file", nargs="?")
    ap.add_argument("arg", nargs="?")
    ap.add_argument("--port")
    a = ap.parse_args()
    port = a.port or (sorted(glob.glob("/dev/ttyACM*")) or [None])[0]
    if not port:
        sys.exit("no /dev/ttyACM* (is the BL616 in its bootloader?)")
    isp = ISP(port)
    bi = isp.setup_flash()
    print(f"boot info {bi.hex()}, flash JEDEC id {isp.jedec().hex()}")
    if a.cmd == "read":
        n = int(a.arg, 0) if a.arg else 4 << 20
        d = isp.read(0, n)
        ok = isp.sha(0, n) == hashlib.sha256(d).digest()
        open(a.file, "wb").write(d)
        print(f"{a.file}: {n} bytes, SHA-256 {'checked' if ok else 'MISMATCH'}")
    elif a.cmd == "write":
        data = open(a.file, "rb").read()
        addr = int(a.arg, 0) if a.arg else 0
        end = addr + len(data) - 1
        t0 = time.time()
        isp.erase(addr & ~0xFFF, end | 0xFFF)
        isp.write(addr, data)
        ok = isp.sha(addr, len(data)) == hashlib.sha256(data).digest()
        print(f"wrote {len(data)} bytes at {addr:#x} in {time.time() - t0:.1f} s: "
              f"{'verified' if ok else 'VERIFY FAILED'}")
        if not ok:
            sys.exit(1)


if __name__ == "__main__":
    main()
