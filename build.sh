#!/usr/bin/env bash
# Build the boot ROM, firmware and FPGA bitstream, and/or write them to the
# Tang Nano 20K over JTAG (the BL616's FT2232 emulation). Stops at the
# first failure.
#
# Everything goes into the board's SPI flash (W25Q64, firmware/m20_image.h):
# the bitstream at 0, with the boot ROM inside it, and the firmware image
# at 0x100000, which the boot ROM copies into SDRAM. The bitstream doesn't
# depend on the firmware, so --fw writes just the firmware.
#
# Usage: build.sh [--build | --flash | --fw | --sram | --both] [-h|--help]
#   --build   build boot ROM, firmware and bitstream only, don't write
#   --flash   write the existing bitstream and firmware, don't rebuild
#   --fw      rebuild the firmware and write only it (no synthesis)
#   --sram    load the existing bitstream into the FPGA only (lost at
#             power-off; the firmware still comes from the flash)
#   --both    build, then write the flash (default)

set -euo pipefail

usage() {
    sed -n '/^# Usage/,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

MODE=both
case "${1-}" in
    ""|--both)   MODE=both ;;
    --build)     MODE=build ;;
    --flash)     MODE=flash ;;
    --fw)        MODE=fw ;;
    --sram)      MODE=sram ;;
    -h|--help)   usage; exit 0 ;;
    *)           echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
esac
if [ "$#" -gt 1 ]; then
    echo "Too many arguments" >&2
    usage >&2
    exit 1
fi

cd "$(dirname "$0")"

GOWIN_SH=tools/gw_sh.sh   # the Gowin IDE: $GOWIN_HOME, default ~/gowin/IDE
BITSTREAM=impl/pnr/m20.fs
FIRMWARE=firmware/firmware.img
FW_OFFSET=0x100000        # M20_FW_FLASH
SYN_LOG=impl/build.log
LOADER="openFPGALoader -b tangnano20k"

if [ "$MODE" = fw ]; then
    echo "== building firmware =="
    make -C firmware
fi

if [ "$MODE" = build ] || [ "$MODE" = both ]; then
    echo "== 1/3: building the boot ROM =="
    make -C bootrom

    echo
    echo "== 2/3: building firmware =="
    make -C firmware

    echo
    echo "== 3/3: synthesizing + place&route + bitstream =="
    mkdir -p impl
    "$GOWIN_SH" build.tcl 2>&1 | tee "$SYN_LOG"

    if grep -qE "^ERROR " "$SYN_LOG"; then
        echo "Gowin reported errors, see $SYN_LOG" >&2
        exit 1
    fi
    if [ ! -e "$BITSTREAM" ]; then
        echo "Bitstream not found at $BITSTREAM after build, aborting" >&2
        exit 1
    fi
fi

need() {
    if [ ! -e "$1" ]; then
        echo "No $2 at $1 -- build it first ($0 --build)" >&2
        exit 1
    fi
}

if [ "$MODE" = sram ]; then
    need "$BITSTREAM" bitstream
    echo "== loading the bitstream into SRAM =="
    $LOADER "$BITSTREAM"
fi

if [ "$MODE" = flash ] || [ "$MODE" = both ]; then
    need "$BITSTREAM" bitstream
    echo
    echo "== writing the bitstream to the SPI flash =="
    $LOADER -f --verify "$BITSTREAM"
fi

if [ "$MODE" = flash ] || [ "$MODE" = fw ] || [ "$MODE" = both ]; then
    need "$FIRMWARE" firmware
    echo
    echo "== writing the firmware to the SPI flash at $FW_OFFSET =="
    # (--file-type bin: a raw image; -r: restart the FPGA afterwards, so it
    # boots the new firmware)
    $LOADER -f --verify -r --file-type bin -o "$FW_OFFSET" "$FIRMWARE"
fi

echo
echo "Done. Serial console (the BL616's second port):"
echo "  tio /dev/serial/by-id/usb-SIPEED_20K*-if01-port0 -b 115200"
