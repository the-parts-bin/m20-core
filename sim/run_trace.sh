#!/usr/bin/env bash
# The span engine (rtl/span_engine.v, Verilator) on a command trace from a
# program's host build (TRX: M20_TRACE=frames, s_hwr_span.h has the format):
# the cycles it takes and where they go (pixels, texel and z misses, the
# write buffers, span_core's sequencer, ...), and the SDRAM requests by
# kind. The SDRAM is a line responder (spantrace/tb.cpp): LAT sys_clk
# cycles from a request to its first beat. OUT.ppm (and OUT.ppm.z, the
# depth buffer) are the engine's frame, to compare between engine versions.
# Usage: run_trace.sh TRACE [LAT [OUT.ppm]]   (extra Verilator options, such
# as -GTB=5 -GPF=0, in VFLAGS)
set -euo pipefail
cd "$(dirname "$0")"
TR=$(realpath "$1"); shift
OUT=""
if [ $# -ge 2 ]; then OUT=$(realpath "$2"); fi
verilator --cc --exe --build -O3 --public-flat-rw -Wno-fatal -Wno-lint -Wno-style \
    --top-module span_engine -I../rtl ${VFLAGS:-} ../rtl/span_engine.v spantrace/tb.cpp \
    -o tb --Mdir spantrace/build -j 8 > spantrace/build.log 2>&1 || { tail -20 spantrace/build.log; exit 1; }
spantrace/build/tb "$TR" "${1:-14}" $OUT
