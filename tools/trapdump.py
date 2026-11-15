#!/usr/bin/env python3
"""Reads a trap dump (runtime/trap.c: TRAP.BIN on the SD card, fetched with
tools/sdput/sdput.py get TRAP.BIN trap.bin) with the program's ELF:

trapdump.py DUMP ELF [--mem ADDR LEN] [--image ADDR W H OUT.png]

Prints the trap (cause, pc, the faulting address, the instruction), the
registers with the functions they point into, a backtrace guessed from the
code addresses on the stack, and how the code and read-only data in the
dumped SDRAM compare with the ELF (bad instruction words there would mean
the memory was damaged, not the program wrong). --mem hexdumps memory;
--image saves RGB565 pixels as a PNG (a frame buffer).
"""
import argparse
import struct
import subprocess
import sys

TOOL = "riscv64-unknown-elf-"
ABI = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1", "a0", "a1", "a2", "a3", "a4", "a5",
       "a6", "a7", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11", "t3", "t4", "t5", "t6"]
CAUSES = {0: "instruction address misaligned", 1: "instruction access fault", 2: "illegal instruction",
          3: "breakpoint", 4: "load address misaligned", 5: "load access fault",
          6: "store address misaligned", 7: "store access fault", 8: "ecall"}


def load_dump(path):
    d = open(path, "rb").read()
    if d[:7] != b"M20TRAP":
        sys.exit(f"{path}: not a trap dump")
    if d[7:8] != b"1":
        sys.exit(f"{path}: the dump is incomplete (marked {d[:8]!r}): no trap since the file was made, "
                 "or the dump was cut short")
    w = struct.unpack_from("<128I", d, 0)
    h = {"header_size": w[2], "ram_base": w[3], "ram_size": w[4], "mcause": w[5], "mepc": w[6],
         "mtval": w[7], "insn": w[8], "mstatus": w[9], "clock": w[10], "clock_hz": w[11], "fcsr": w[12],
         "x": list(w[13:45]), "f": list(w[45:77]), "note": d[384:512].split(b"\0")[0].decode(errors="replace")}
    ram = d[h["header_size"]:h["header_size"] + h["ram_size"]]
    return h, ram


def elf_sections(path):
    """(name, addr, flags, bytes) of each allocated section with contents
    (flags: SHF_WRITE 1, SHF_EXECINSTR 4). Sections, not segments: m9b.ld
    puts everything in one writable segment."""
    e = open(path, "rb").read()
    if e[:4] != b"\x7fELF" or e[4] != 1:
        sys.exit(f"{path}: not a 32-bit ELF")
    shoff, = struct.unpack_from("<I", e, 32)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", e, 46)
    hdrs = [struct.unpack_from("<10I", e, shoff + i * shentsize) for i in range(shnum)]
    strtab = hdrs[shstrndx]
    names = e[strtab[4]:strtab[4] + strtab[5]]
    out = []
    for name_off, sh_type, flags, addr, offset, size, *_ in hdrs:
        if flags & 2 and sh_type == 1 and size:   # SHF_ALLOC, SHT_PROGBITS
            name = names[name_off:names.index(b"\0", name_off)].decode()
            out.append((name, addr, flags, e[offset:offset + size]))
    return out


class Symbols:
    def __init__(self, elf, sections):
        out = subprocess.run([TOOL + "nm", "-n", "-S", "--defined-only", elf], capture_output=True, text=True).stdout
        self.syms = []
        for line in out.splitlines():
            p = line.split()
            if len(p) >= 3 and p[-2].lower() in "tw":
                self.syms.append((int(p[0], 16), int(p[1], 16) if len(p) == 4 else 0, p[-1]))
        code = [(a, a + len(d)) for _, a, f, d in sections if f & 4]
        self.lo = min((c[0] for c in code), default=0)
        self.hi = max((c[1] for c in code), default=0)
        self.elf = elf

    def is_code(self, a):
        return self.lo <= a < self.hi and a % 4 == 0

    def name(self, a):
        best = None
        for s in self.syms:
            if s[0] <= a and (best is None or s[0] >= best[0]):
                best = s
        if best is None or not self.is_code(a):
            return ""
        return f"{best[2]}+{a - best[0]:#x}"

    def line(self, addrs):
        if not addrs:
            return {}
        out = subprocess.run([TOOL + "addr2line", "-f", "-C", "-e", self.elf] + [f"{a:#x}" for a in addrs],
                             capture_output=True, text=True).stdout.splitlines()
        return {a: f"{out[2 * i]} {out[2 * i + 1].rsplit('/', 1)[-1]}" for i, a in enumerate(addrs) if 2 * i + 1 < len(out)}


def word(ram, base, a):
    o = a - base
    return struct.unpack_from("<I", ram, o)[0] if 0 <= o <= len(ram) - 4 else None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("dump")
    ap.add_argument("elf")
    ap.add_argument("--mem", nargs=2, metavar=("ADDR", "LEN"))
    ap.add_argument("--image", nargs=4, metavar=("ADDR", "W", "H", "OUT"))
    ap.add_argument("--stack", type=int, default=4096, help="bytes of stack to scan for return addresses")
    a = ap.parse_args()
    h, ram = load_dump(a.dump)
    base = h["ram_base"]
    sections = elf_sections(a.elf)
    sym = Symbols(a.elf, sections)
    x = h["x"]

    if a.mem:
        addr, n = int(a.mem[0], 0), int(a.mem[1], 0)
        for o in range(0, n, 16):
            ws = [word(ram, base, addr + o + 4 * i) for i in range(4)]
            print(f"{addr + o:08x}: " + " ".join("--------" if w is None else f"{w:08x}" for w in ws))
        return
    if a.image:
        from PIL import Image
        addr, w, hgt, out = int(a.image[0], 0), int(a.image[1]), int(a.image[2]), a.image[3]
        px = bytearray()
        for i in range(w * hgt):
            o = addr - base + 2 * i
            c = ram[o] | ram[o + 1] << 8
            r, g, b = (c >> 11) & 31, (c >> 5) & 63, c & 31
            px += bytes((r << 3 | r >> 2, g << 2 | g >> 4, b << 3 | b >> 2))
        Image.frombytes("RGB", (w, hgt), bytes(px)).save(out)
        print(f"saved {out}")
        return

    cause = h["mcause"]
    print(f"{h['note']}; at {h['clock'] / h['clock_hz']:.1f} s on the board's clock ({h['clock_hz'] / 1e6:.0f} MHz)")
    print(f"trap: mcause {cause} ({CAUSES.get(cause, '?')}), mtval {h['mtval']:#010x}")
    epc = h["mepc"]
    lines = sym.line([epc, x[1]])
    print(f"pc   {epc:#010x} {sym.name(epc)}  {lines.get(epc, '')}")
    print(f"ra   {x[1]:#010x} {sym.name(x[1])}  {lines.get(x[1], '')}")
    # The instruction: as the handler read it, in the dumped RAM, in the ELF
    elf_word = None
    for _, vaddr, flags, data in sections:
        if vaddr <= epc < vaddr + len(data) - 3:
            elf_word = struct.unpack_from("<I", data, epc - vaddr)[0]
    ram_word = word(ram, base, epc)
    print(f"insn {h['insn']:#010x} (handler), " + (f"{ram_word:#010x} (RAM now), " if ram_word is not None else "")
          + (f"{elf_word:#010x} (ELF)" if elf_word is not None else "not in the ELF"))
    if elf_word is not None and h["insn"] != elf_word:
        print("     the instruction the CPU trapped on is not the program's: damaged on its way in"
              + (" (RAM holds the right one: a bad fetch or cache line)" if ram_word == elf_word else
                 " (RAM holds a wrong one too)"))

    print("\nregisters:")
    for i in range(1, 32):
        v = x[i]
        tag = sym.name(v) if sym.is_code(v) else ""
        print(f"  x{i:<2} {ABI[i]:>4} {v:08x} {tag}")
    if any(h["f"]):
        print("float registers:")
        for i in range(0, 32, 4):
            print("  " + "  ".join(f"f{j:<2} {struct.unpack('<f', struct.pack('<I', h['f'][j]))[0]:>12.6g}"
                                   for j in range(i, i + 4)))
        print(f"  fcsr {h['fcsr']:#x}")

    # Return addresses on the stack (a guess: any word pointing just after a call)
    sp = x[2]
    found = []
    for a4 in range(sp, sp + a.stack, 4):
        v = word(ram, base, a4)
        if v is None:
            break
        if sym.is_code(v) and v - 4 >= sym.lo and not sym.name(v).endswith("+0x0"):   # (not a function pointer)
            prev = word(ram, base, v - 4)
            if prev is not None and (prev & 0x7F) in (0x6F, 0x67):   # jal / jalr before it: a return address
                found.append((a4, v))
    lines = sym.line([v for _, v in found[:24]])
    print(f"\nreturn addresses on the stack (from sp {sp:#010x}, a guess):")
    for a4, v in found[:24]:
        print(f"  [{a4:#010x}] {v:#010x} {sym.name(v)}  {lines.get(v, '')}")

    # The code and read-only data in RAM against the ELF
    print("\nRAM against the ELF (code and read-only sections):")
    for name, vaddr, flags, data in sections:
        if flags & 1:   # SHF_WRITE: the program changes it
            continue
        o = vaddr - base
        if o < 0 or o + len(data) > len(ram):
            continue
        cur = ram[o:o + len(data)]
        bad = [i for i in range(0, len(data) - 3, 4) if cur[i:i + 4] != data[i:i + 4]]
        print(f"  {name:12s} {vaddr:#010x} +{len(data):#x}: "
              + ("identical" if not bad else f"{len(bad)} words differ"))
        for i in bad[:12]:
            got, want = struct.unpack_from("<I", cur, i)[0], struct.unpack_from("<I", data, i)[0]
            print(f"    {vaddr + i:#010x} {got:08x} want {want:08x} (xor {got ^ want:08x}) {sym.name(vaddr + i)}")


if __name__ == "__main__":
    main()
