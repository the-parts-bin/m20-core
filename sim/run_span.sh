#!/usr/bin/env bash
# The span engine's arithmetic (rtl/span_core.v) against the reference
# (firmware/span_core.h): builds sim/spantest/gen.c for the PC, makes test
# vectors (random surfaces and spans), and runs tb_span_core.v on them.
# Usage: run_span.sh [SEED [SURFACES]]
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p spantest/build
cc -O2 -Wall -I../firmware spantest/gen.c -lm -o spantest/build/gen
spantest/build/gen "${1:-1}" "${2:-300}" > span_vectors.txt
python3 ../rtl/gen_span_rom.py
iverilog -g2012 -s tb -I../rtl -o span.vvp tb_span_core.v ../rtl/span_core.v
vvp -n span.vvp
