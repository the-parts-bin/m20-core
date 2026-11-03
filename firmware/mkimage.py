#!/usr/bin/env python3
"""Wraps a raw binary in the m20 firmware image header (m20_image.h) for
the boot ROM: magic "M20F", size, load address, entry, and the sum of the
code's 32-bit words. The image goes into the SPI flash at 0x100000
(../build.sh, openFPGALoader -o).

Usage: mkimage.py in.bin out.img [load [entry]]   (default 0xF00000)"""
import struct
import sys

MAGIC = 0x4630324D   # "M20F"
MAX = 0x80000        # M20_FW_MAX

code = open(sys.argv[1], "rb").read()
code += b"\0" * (-len(code) % 4)
load = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0xF00000
entry = int(sys.argv[4], 0) if len(sys.argv) > 4 else load
if len(code) > MAX:
    sys.exit(f"{sys.argv[1]}: {len(code)} bytes, more than {MAX}")
total = sum(struct.unpack(f"<{len(code) // 4}I", code)) & 0xFFFFFFFF
header = struct.pack("<8I", MAGIC, len(code), load, entry, total, 0, 0, 0)
open(sys.argv[2], "wb").write(header + code)
print(f"{sys.argv[2]}: {len(code)} bytes to 0x{load:06x}, entry 0x{entry:06x}, sum {total:08x}")
