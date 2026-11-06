#!/usr/bin/env bash
# The one-clock SDRAM test (see sdram_dumb.v): ./build.sh MHZ, with 54, 108,
# 120, 135, 162 or 189. Then test.py against the loaded bitstream (SRAM, not the flash).
set -euo pipefail
cd "$(dirname "$0")"
MHZ=${1:-108}
case "$MHZ" in
  54) P="0 1 16" ;; 108) P="0 3 8" ;; 120) P="8 39 8" ;; 135) P="0 4 4" ;; 162) P="0 5 4" ;; 189) P="0 6 4" ;;
  *) echo "clock: 54, 108, 120, 135, 162 or 189" >&2; exit 1 ;;
esac
set -- $P
printf '`define CLK_MHZ %s\n`define PLL_IDIV %s\n`define PLL_FBDIV %s\n`define PLL_ODIV %s\n' "$MHZ" "$1" "$2" "$3" > clk_sel.vh
PERIOD=$(python3 -c "print(round(1000/$MHZ,3))")
cat > sdram_dumb.sdc <<X
create_clock -name osc -period 37.037 [get_ports {ext_clk}]
create_clock -name clk -period $PERIOD [get_pins {pll/rpll_inst/CLKOUT}]
X
../../tools/gw_sh.sh build.tcl > build.log 2>&1 || true
if grep -qE '^ERROR' build.log || [ ! -e impl/pnr/sdram_dumb.fs ]; then
    grep -E '^ERROR' build.log | head; echo "build failed, see build.log" >&2; exit 1
fi
