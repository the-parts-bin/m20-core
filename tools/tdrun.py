#!/usr/bin/env python3
"""Runs a Quake build's timedemo on the board in one process that never stops
reading the UART (the BL616 bridge seems to hang when the board prints and
the host doesn't read), and ends with the hardware reset, so that the board
waits silently in the core firmware. Run it with the system python3 for
screenshots (PIL).

tdrun.py BIN LOG [--prof OUT | --perf OUT] [--shot SECS:OUT.png ...]
  --prof OUT   reset the PC-sample profile when the demo starts, save it at
               the timedemo's end (make PROFILE=1)
  --perf OUT   save the per-region counters printed after the result
               (make PERF=1, a CPU with performance counters)
  --shot S:F   a screenshot S seconds after the start (it pauses the game
               while it's sent, so the timedemo's result doesn't count)
  --start TXT  the output that starts the clock (default: the demo's start);
               without a demo the run ends after the last screenshot
  --prof-after SECS  with --prof and no timedemo: save the profile this
               long after the start
  --max SECS   give up after this long; without a timedemo that's the
               normal end, when nothing went wrong
TDRUN_SILENCE=SECS (environment): how long without output counts as a hang
               (default 60; games that print nothing need more)"""
import argparse
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import m9bctl   # noqa: E402
import run      # noqa: E402

DEMO = "Playing demo"
SILENCE = int(os.environ.get("TDRUN_SILENCE", "60"))
ap = argparse.ArgumentParser()
ap.add_argument("bin")
ap.add_argument("log")
ap.add_argument("--prof")
ap.add_argument("--perf")
ap.add_argument("--shot", action="append", default=[])
ap.add_argument("--start", default=DEMO)
ap.add_argument("--max", type=float, default=400)
ap.add_argument("--prof-after", type=float)
ap.add_argument("--port", default=None)
a = ap.parse_args()
shots = sorted((float(s.split(":", 1)[0]), s.split(":", 1)[1]) for s in a.shot)
port = a.port or run.default_port()

# The upload; run.py exits right after it, and the board starts printing:
# reopen at once.
python = os.path.join(HERE, "..", ".venv", "bin", "python")
r = subprocess.run([python, "-I", os.path.join(HERE, "run.py"), a.bin, "--baud", "921600",
                    "--port", port, "--no-terminal"], capture_output=True, text=True)
fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
run.set_raw(fd, 115200)
print(r.stderr.strip().splitlines()[-1] if r.stderr else "", flush=True)
log = open(a.log, "wb")


last_rx = [time.time()]


def read(t):
    end, got = time.time() + t, b""
    while time.time() < end:
        try:
            d = os.read(fd, 65536)
        except BlockingIOError:
            d = b""
        if d:
            got += d
        else:
            time.sleep(0.01)
    if got:
        last_rx[0] = time.time()
    log.write(got)
    log.flush()
    return got


def finish(code):
    os.write(fd, b"\x1bM9BRESET")
    read(10)          # the firmware's boot messages, then it's quiet
    sys.exit(code)


def save(path, buf, begin, end):
    text = buf[buf.index(begin):buf.index(end) + len(end)].decode(errors="replace").replace("\r", "")
    open(path, "w").write(text + "\n")
    return text


if r.returncode:
    print("upload failed", flush=True)
    finish(1)

buf = b""
state = "wait"
t0 = time.time()
tstart = None
while time.time() - t0 < a.max:
    buf += read(0.1)
    if time.time() - last_rx[0] > SILENCE:     # (the BL616 dropped off USB, or the board hung)
        print(f"no output for {SILENCE} s, after {time.time() - t0:.0f} s", flush=True)
        sys.exit(1)
    if state == "wait" and a.start.encode() in buf:
        tstart = time.time()
        buf = b""
        if a.prof:
            os.write(fd, b"\x10")
            state = "reset"
        else:
            state = "run"
    elif state == "reset" and b"prof end" in buf:
        os.write(fd, b"\x10")   # again: the first report's printing is sampled
        state, buf = "reset2", buf[buf.index(b"prof end") + 8:]
    elif state == "reset2" and b"prof end" in buf:
        state, buf = "run", buf[buf.index(b"prof end") + 8:]
    if state == "run" and shots and time.time() - tstart >= shots[0][0]:
        m9bctl.shot(fd, shots.pop(0)[1], 2)
        if not shots and a.start != DEMO:
            finish(0)
    if state == "run" and a.prof_after and time.time() - tstart >= a.prof_after:
        os.write(fd, b"\x10")
        state, buf = "collect", b""
    if state == "run" and b" seconds " in buf:
        i = buf.index(b" seconds ")
        print(buf[buf.rfind(b"\n", 0, i) + 1:].split(b"\n")[0].decode(errors="replace").strip(), flush=True)
        if a.prof:
            os.write(fd, b"\x10")
            state, buf = "collect", buf[i:]
        elif a.perf:
            state, buf = "perf", buf[i:]
        else:
            finish(0)
    if state == "perf" and b"perf end" in buf:
        print(save(a.perf, buf, b"perf begin", b"perf end"), flush=True)
        finish(0)
    if state == "collect" and b"prof end" in buf:
        save(a.prof, buf, b"prof begin", b"prof end")
        print("saved", a.prof, flush=True)
        finish(0)
    if b"trap:" in buf or b"Sys_Error" in buf:
        buf += read(1)      # the rest of the trap's report
        print("FAILED:", buf[-600:].decode(errors="replace"), flush=True)
        finish(1)
print(f"no result after {time.time() - t0:.0f} s", flush=True)
finish(1)
