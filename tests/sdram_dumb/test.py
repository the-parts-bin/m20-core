#!/usr/bin/env python3
"""Drives sdram_dumb.v: test.py PORT [--passes N]. For each read latency: fills
the buffer with a pattern, bursts it to a row, fills the buffer with something
else, bursts the row back, and counts the wrong words."""
import argparse, os, random, sys, termios, time
ap = argparse.ArgumentParser()
ap.add_argument("port")
ap.add_argument("--passes", type=int, default=2)
ap.add_argument("--lat", type=int, default=None, help="only this latency")
a = ap.parse_args()
fd = os.open(a.port, os.O_RDWR | os.O_NOCTTY)
t = termios.tcgetattr(fd)
t[0] = t[1] = t[3] = 0
t[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
t[4] = t[5] = termios.B115200
t[6][termios.VMIN] = 0
t[6][termios.VTIME] = 5
termios.tcsetattr(fd, termios.TCSANOW, t)
termios.tcflush(fd, termios.TCIOFLUSH)
def rd(n):
    b = b""
    end = time.time() + 3
    while len(b) < n and time.time() < end:
        b += os.read(fd, n - len(b))
    if len(b) < n:
        sys.exit(f"no answer: got {b!r}")
    return b
def cmd(b, n=1):
    os.write(fd, bytes(b))
    return rd(n)
def fill(words):
    for i, w in enumerate(words):
        cmd(b"W" + bytes([i]) + w.to_bytes(4, "big"))
def get():
    for i in range(256):
        yield int.from_bytes(cmd(b"R" + bytes([i]), 4), "big")
def one(lat, bank, row, seed):
    r = random.Random(seed)
    want = [r.getrandbits(32) for _ in range(256)]
    fill(want)
    cmd([ord("S"), bank, row >> 8, row & 255])
    fill([0x55AA55AA ^ i for i in range(256)])
    cmd([ord("L"), bank, row >> 8, row & 255])
    got = list(get())
    bad = [i for i in range(256) if got[i] != want[i]]
    bits = 0
    for i in bad:
        bits |= got[i] ^ want[i]
    return len(bad), bits, bad[:6]
for lat in ([a.lat] if a.lat is not None else range(1, 10)):
    cmd([ord("T"), lat])
    tot = 0
    bits = 0
    first = []
    for p in range(a.passes):
        n, b, f = one(lat, p & 3, (p * 37 + lat) & 2047, p * 100 + lat)
        tot += n
        bits |= b
        first = first or f
    print(f"latency {lat}: {tot} of {256 * a.passes} words wrong, bits {bits:08x}, first {first}", flush=True)
