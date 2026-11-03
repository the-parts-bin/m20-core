#!/usr/bin/env bash
# Whole-system simulation: builds sim/fw (the test program, as a firmware
# image in the SPI flash model) and the boot ROM's simulation build, and
# runs tb_soc.v. Pass +fst to also dump soc.fst for gtkwave. Extra iverilog
# defines go in IVFLAGS, e.g. IVFLAGS=-DSDRAM_TAC=7.5 (a slower SDRAM).
set -euo pipefail
cd "$(dirname "$0")"
make -s -C fw
make -s -C ../bootrom sim
PRIM=${GOWIN_HOME:-$HOME/gowin/IDE}/simlib/gw2a/prim_sim.v   # Gowin's primitives
iverilog -g2012 -s tb -DM20_SIM_BOOTROM ${IVFLAGS:-} -I. -I../rtl -o soc.vvp tb_soc.v ../rtl/soc.v \
    ../rtl/gowin_dpb/dpb_8k32_64.v sdram_model.v spi_flash_model.v "$PRIM"
cp fw/fw_image.hex .
cp ../rtl/vram_init0.hex ../rtl/vram_init1.hex ../rtl/vram_init2.hex ../rtl/usb_hid_host_rom.hex .
vvp -n soc.vvp "$@"
