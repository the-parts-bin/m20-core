# Builds hello.c (+ the SD driver, the flash disk and FatFs) into
# firmware.img: the code linked for 0xF00000 in SDRAM, with the header the
# boot ROM reads (mkimage.py, m20_image.h). ../build.sh writes it into the
# SPI flash at 0x100000. Requires a riscv32/riscv64-elf GCC toolchain.

CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
OBJDUMP := $(CROSS)objdump

MARCH := rv32im_zba_zicbop_zicsr_zifencei_zicbom
MABI  := ilp32

CFLAGS  := -march=$(MARCH) -mabi=$(MABI) -Os -ffreestanding -fno-builtin -Iinclude \
           -nostdlib -nostartfiles -Wall -Wextra
LDFLAGS := -T link.ld -Wl,--gc-sections -Wl,-Map=firmware.map

all: firmware.img

SRCS := crt0.S hello.c boot.c sd.c diskio.c flashdisk.c loader.c uart_rx.c libc.c fatfs/ff.c fatfs/ffunicode.c

firmware.elf: $(SRCS) assets.h boot.h sd.h loader.h uart_rx.h clock.h flashdisk.h m20_image.h fatfs/ff.h fatfs/ffconf.h fatfs/diskio.h link.ld
	$(CC) $(CFLAGS) $(LDFLAGS) $(SRCS) -lgcc -o $@

firmware.bin: firmware.elf
	$(OBJCOPY) -O binary $< $@

# The image for the SPI flash (mkimage.py checks it fits in 512 KB)
firmware.img: firmware.bin mkimage.py
	python3 mkimage.py firmware.bin $@

disasm: firmware.elf
	$(OBJDUMP) -d firmware.elf

clean:
	rm -f firmware.elf firmware.bin firmware.img firmware.map

.PHONY: all disasm clean

# The boot screen's fonts, palette and logo (needs Python with PIL; the
# generated file is kept in the repository, and kept as it is without PIL:
# a fresh checkout can leave it older than its sources).
assets.h: gen_assets.py fonts/PixelOperator.ttf fonts/PixelOperator-Bold.ttf
	if python3 -c 'import PIL' 2> /dev/null; then python3 gen_assets.py $@; \
	else echo "no PIL: keeping the $@ in the repository"; touch $@; fi
