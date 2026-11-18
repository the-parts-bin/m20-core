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
# span_persp alone, against sc_persp: random and extreme operands
cc -O2 -Wall -Wno-unused-function -Wno-unused-variable -I../firmware spantest/gen_persp.c -lm -o spantest/build/gen_persp
spantest/build/gen_persp "${1:-1}" 30000 > persp_vectors.txt
iverilog -g2012 -s tb -I../rtl -o persp.vvp tb_persp.v ../rtl/span_core.v
vvp -n persp.vvp
