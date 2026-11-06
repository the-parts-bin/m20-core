#!/usr/bin/env python3
"""Keeps a generated rtl/VexiiRiscv.v inside Gowin's block RAM rules.

UG285: "Performing read and write operations to the same address at the same
time is not allowed". SpinalHDL's memories assume read-first, the simulation
model agrees, and VexiiRiscv relies on it: a halt doesn't stop a RAM read, so
every instruction cache miss reads the word its refill is writing. On silicon
this damages bits, depending on the layout and not on the clock.

So each block RAM's write goes through a one-entry pending register, and a read
of the pending address takes the register rather than the RAM. The two ports
then never meet, and what the logic sees is the same, cycle for cycle.

The register files go to LUT RAM, which has no such rule: Gowin's synthesis
ignores (* ram_style *) there and needs its own comment form.

Run after generating the CPU: tools/vexii_safe_ram.py rtl/VexiiRiscv.v
"""
import re
import sys

RAMS = ["LsuL1Plugin_logic_banks_0_mem_symbol0", "LsuL1Plugin_logic_banks_0_mem_symbol1",
        "LsuL1Plugin_logic_banks_1_mem_symbol0", "LsuL1Plugin_logic_banks_1_mem_symbol1",
        "LsuL1Plugin_logic_ways_0_mem", "LsuL1Plugin_logic_ways_1_mem", "LsuL1Plugin_logic_shared_mem",
        "FetchL1Plugin_logic_banks_0_mem", "FetchL1Plugin_logic_ways_0_mem", "BtbPlugin_logic_mem"]

path = sys.argv[1]
v = open(path).read()
if "safe_ram" in v:
    sys.exit(f"{path}: already patched")

# Register files
a = '(* ram_style = "distributed" *) reg [31:0] asMem_ram [0:31];'
b = 'reg [31:0] asMem_ram [0:31] /* synthesis syn_ramstyle = "distributed_ram" */;'
if v.count(b) != 2:
    assert v.count(a) == 2, "register file declarations"
    v = v.replace(a, b)

# The one-line write and read statements, each in its own if
ID = r"[A-Za-z_][A-Za-z_0-9]*"


def find(pattern):
    m = list(re.finditer(pattern, v))
    assert len(m) == 1, pattern
    return m[0]


decls, moved = [], []
for mem in RAMS:
    d = find(r"reg \[(\d+):0\] " + mem + r" \[0:(\d+)\]")
    dw, aw = int(d[1]) + 1, (int(d[2])).bit_length()
    w = find(r"( *)if\((.+)\) begin\n *" + mem + r"\[(" + ID + r")\] <= (.+);\n *end\n")
    v = v[:w.start()] + (
        f"{w[1]}{mem}_pw <= {w[2]};\n"
        f"{w[1]}if({w[2]}) begin\n{w[1]}  {mem}_pa <= {w[3]};\n{w[1]}  {mem}_pd <= {w[4]};\n{w[1]}end\n"
        f"{w[1]}if({mem}_pw) begin\n{w[1]}  {mem}[{mem}_pa] <= {mem}_pd;\n{w[1]}end\n") + v[w.end():]
    r = find(r"( *)(" + ID + r") <= " + mem + r"\[(" + ID + r")\];\n")
    q, ra = r[2], r[3]
    v = v[:r.start()] + (
        f"{r[1]}if(!{mem}_hit) begin\n{r[1]}  {q}_ram <= {mem}[{ra}];\n{r[1]}end\n"
        f"{r[1]}{mem}_bs <= {mem}_hit;\n{r[1]}{mem}_bd <= {mem}_pd;\n") + v[r.end():]
    dq = find(r"reg( +\[\d+:0\] +" + q + r";)")
    v = v[:dq.start()] + "wire" + dq[1] + v[dq.end():]
    decls.append(
        f"  reg {mem}_pw = 1'b0;\n  reg [{aw-1}:0] {mem}_pa;\n  reg [{dw-1}:0] {mem}_pd;\n"
        f"  wire {mem}_hit = {mem}_pw && {mem}_pa == {ra};\n"
        f"  reg {mem}_bs = 1'b0;\n  reg [{dw-1}:0] {mem}_bd;\n  reg [{dw-1}:0] {q}_ram;\n"
        f"  assign {q} = {mem}_bs ? {mem}_bd : {q}_ram;\n")

m = find(r"  always @\(\*\) begin\n    LsuL1Plugin_logic_banks_0_mem_spinal_port1 = ")
v = v[:m.start()] + "  // safe_ram: see tools/vexii_safe_ram.py\n" + "".join(decls) + "\n" + v[m.start():]
open(path, "w").write(v)
print(f"{path}: {len(RAMS)} block RAMs patched")
