#!/usr/bin/env python3
"""Writes the build information block (firmware/m20_build_info.h) for the
boot ROM, and the bitstream's user code for the Gowin build.

Usage (from bootrom/, by its Makefile): gen_build_info.py bootrom.bin
    build_info.bin ../impl/build_id.tcl

Environment: LAYOUT names the layout (default: made from top.sdc's clk_sys
multiplier and build.tcl's options, e.g. 44_1_2); CORE_REV stands in for
`git describe` where there's no git (copies of core).

The id is the first 32 bits of SHA-256 over the design's inputs (the RTL,
pins, constraints, build options, the ROM's code) and the block's other
fields except the build time: the same sources and layout give the same id.
It's also written as set_option -user_code, so the flash's copy of the
bitstream carries it."""
import hashlib
import os
import re
import struct
import subprocess
import sys
import time

CORE = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
MAGIC = 0x4932304D
VERSION = 1
SIZE = 160          # sizeof(struct m20_build_info)
BLOCK = 256         # its room at the end of the ROM
PIX_HZ = 74250000   # the MS5351's HDMI reference (outside the FPGA)


def read(rel):
    with open(os.path.join(CORE, rel), "rb") as f:
        return f.read()


def text(rel):
    return read(rel).decode()


def one(pattern, s, what):
    m = re.search(pattern, s, re.M)
    if not m:
        sys.exit(f"gen_build_info: can't find {what}")
    return m.group(1)


def fixed(s, n):
    b = s.encode()[: n - 1]
    return b.ljust(n, b"\0")


def main():
    rom_code, out_bin, out_tcl = sys.argv[1:4]

    # Clocks: pll_main's settings, the CPU's CLKDIV /2, and clock.h must agree
    pll = text("rtl/gowin_rpll/pll_main.v")
    fclkin = float(one(r'FCLKIN = "([0-9.]+)"', pll, "pll_main FCLKIN"))
    idiv = int(one(r"IDIV_SEL = (\d+)", pll, "pll_main IDIV_SEL"))
    fbdiv = int(one(r"FBDIV_SEL = (\d+)", pll, "pll_main FBDIV_SEL"))
    sys_hz = round(fclkin * 1e6 * (fbdiv + 1) / (idiv + 1))
    if not re.search(r'CLKDIV #\(\.DIV_MODE\("2"\)[^\n]*\)\s*cpu_div', text("rtl/top.v")):
        sys.exit("gen_build_info: top.v's cpu_div isn't a CLKDIV /2")
    cpu_hz = sys_hz // 2
    clock_h = int(one(r"#define CLOCK_HZ\s+(\d+)u", text("firmware/clock.h"), "CLOCK_HZ"))
    if clock_h != cpu_hz:
        sys.exit(f"gen_build_info: firmware/clock.h says {clock_h} Hz, pll_main gives {cpu_hz}")

    # Features
    soc = text("rtl/soc.v")
    opts = text("rtl/VexiiRiscv.options")
    rtl_all = "".join(text(os.path.join("rtl", f)) for f in sorted(os.listdir(os.path.join(CORE, "rtl")))
                      if f.endswith(".v") and f != "bootrom.v")
    features = 0
    if "--with-rvf" in opts:
        features |= 1 << 0
    if re.search(r"^`define M20_USB\b", soc, re.M):
        features |= 1 << 1
    if not re.search(r"^`define SPAN_STATS_NEVER\b", rtl_all, re.M):
        features |= 1 << 2
    cpu_opts = int.from_bytes(hashlib.sha256(read("rtl/VexiiRiscv.options")).digest()[:4], "little")

    # Layout
    sdc = text("rtl/top.sdc")
    mul = one(r"-multiply_by (\d+) -divide_by \d+ \[get_pins \{pll_main", sdc, "clk_sys's multiplier")
    div = one(r"-multiply_by \d+ -divide_by (\d+) \[get_pins \{pll_main", sdc, "clk_sys's divider")
    tcl = text("build.tcl")
    place = one(r"^set_option -place_option (\d+)", tcl, "place_option")
    route = one(r"^set_option -route_option (\d+)", tcl, "route_option")
    pnr = f"clk_sys {mul}/{div}, place {place}, route {route}"
    layout = os.environ.get("LAYOUT") or f"{mul}_{place}_{route}"

    # Revision
    rev = os.environ.get("CORE_REV")
    if not rev:
        try:
            rev = subprocess.run(["git", "-C", CORE, "describe", "--always", "--dirty", "--abbrev=7"],
                                 capture_output=True, text=True, check=True).stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            rev = "unknown"

    name = "m20 SoC, Tang Nano 20K"

    # The id: the design's inputs, then the block without id and time
    h = hashlib.sha256()
    inputs = ["top.cst", "build.tcl", "m20.gprj"]
    for root, _, files in os.walk(os.path.join(CORE, "rtl")):
        for f in files:
            rel = os.path.relpath(os.path.join(root, f), CORE)
            if f.endswith((".v", ".sv", ".vh", ".hex", ".sdc")) and rel != os.path.join("rtl", "bootrom.v"):
                inputs.append(rel)
    for rel in sorted(inputs):
        data = read(rel)
        h.update(rel.encode() + b"\0" + struct.pack("<I", len(data)) + data)
    code = open(rom_code, "rb").read()
    h.update(b"bootrom\0" + struct.pack("<I", len(code)) + code)

    def block(bid, t):
        b = struct.pack("<IHHIIIIIIII", MAGIC, VERSION, SIZE, bid, t, cpu_hz, sys_hz, PIX_HZ,
                        features, cpu_opts, 0)
        b += fixed(name, 32) + fixed(layout, 24) + fixed(pnr, 32) + fixed(rev, 32)
        assert len(b) == SIZE
        return b.ljust(BLOCK, b"\0")

    h.update(block(0, 0))
    bid = int.from_bytes(h.digest()[:4], "big")
    if bid in (0, 0xFFFFFFFF):
        bid ^= 0x5A5A5A5A

    with open(out_bin, "wb") as f:
        f.write(block(bid, int(time.time())))
    os.makedirs(os.path.dirname(os.path.abspath(out_tcl)), exist_ok=True)
    with open(out_tcl, "w") as f:
        f.write(f"# Written by bootrom/gen_build_info.py: the build information id as the user code\n"
                f"set_option -user_code {bid:08X}\n")
    print(f"build info: id {bid:08X}, layout {layout} ({pnr}), {rev}, "
          f"clk_cpu {cpu_hz / 1e6:g} MHz, features {features:#x}")


main()
