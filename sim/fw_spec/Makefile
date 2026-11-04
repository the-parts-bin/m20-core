# Builds spec_main.c (traps from wrong-path instructions) into fw_image.hex for sim/tb_soc.v: a firmware image
# (the real firmware's start-up code and linker script, mkimage.py's
# header) as bytes for $readmemh, which spi_flash_model.v serves from
# 0x100000 for the boot ROM to load.
CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy

FW := ../../firmware
CFLAGS  := -march=rv32imf_zba_zicbop_zicsr_zifencei_zicbom -mabi=ilp32 -Os -ffreestanding -fno-builtin -I$(FW) \
           -nostdlib -nostartfiles -Wall -Wextra
LDFLAGS := -T $(FW)/link.ld -Wl,--gc-sections

all: fw_image.hex

firmware.elf: $(FW)/crt0.S spec_main.c $(FW)/link.ld
	$(CC) $(CFLAGS) $(LDFLAGS) $(FW)/crt0.S spec_main.c -lgcc -o $@

firmware.bin: firmware.elf
	$(OBJCOPY) -O binary $< $@

firmware.img: firmware.bin $(FW)/mkimage.py
	python3 $(FW)/mkimage.py firmware.bin $@

fw_image.hex: firmware.img
	python3 -c "import sys; d=open('firmware.img','rb').read(); open('fw_image.hex','w').write(''.join('%02x\n' % b for b in d))"

clean:
	rm -f firmware.elf firmware.bin firmware.img fw_image.hex

.PHONY: all clean
