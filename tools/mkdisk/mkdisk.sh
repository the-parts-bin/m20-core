#!/usr/bin/env bash
# Makes a FAT image of DIR (mkfs.fat + mtools) and writes it into the Tang
# Nano 20K's SPI flash at 0x200000 (M20_DISK_FLASH), where the firmware
# reads it when no SD card answers (firmware/flashdisk.c). Up to 6 MB; by
# default the contents plus some room, rounded up to 64 KB, at least 256 KB.
#
# Usage: mkdisk.sh DIR [--no-write]    (the image: tools/mkdisk/build/disk.img)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=${1:?usage: mkdisk.sh DIR [--no-write]}
mkdir -p "$here/build"
img="$here/build/disk.img"

content_kb=$(du -sk "$dir" | cut -f1)
size_kb=$(( (content_kb + content_kb / 8 + 128 + 63) / 64 * 64 ))
[ "$size_kb" -lt 256 ] && size_kb=256
# (the room above is generous: when the files alone fit, take all 6 MB)
[ "$size_kb" -gt 6144 ] && [ $((content_kb + 128)) -le 6144 ] && size_kb=6144
if [ "$size_kb" -gt 6144 ]; then
    echo "$dir needs $size_kb KB, the flash has room for 6144 KB" >&2
    exit 1
fi

[ -e "$img" ] && mv -f "$img" "$img.old"
mkfs.fat -C -n M20 "$img" "$size_kb" > /dev/null
mcopy -s -i "$img" "$dir"/* ::/
echo "$img: $size_kb KB"
mdir -/ -i "$img" ::/ | grep -v "^$"

if [ "${2-}" != --no-write ]; then
    # (-r restarts the FPGA afterwards, so the firmware finds the new disk)
    openFPGALoader -b tangnano20k -f --verify -r --file-type bin -o 0x200000 "$img"
fi
