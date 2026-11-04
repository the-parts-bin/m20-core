# soak: an SDRAM and instruction refill soak test for the board (soak.c).
# Run with ../run.py build/soak.bin --listen SECONDS.
CROSS  ?= riscv64-unknown-elf-
FW     := ../../firmware
CFLAGS := $(EXTRA) -march=rv32im_zba_zicsr_zifencei_zicbom -mabi=ilp32 -O2 -ffreestanding -nostdlib -Wall -Wextra \
          -I$(FW) -Wl,--no-warn-rwx-segments

build/soak.bin: build/soak.elf
	$(CROSS)objcopy -O binary $< $@

build/soak.elf: soak.c link.ld Makefile | build
	$(CROSS)gcc $(CFLAGS) -T link.ld soak.c -lgcc -o $@

build:
	mkdir -p build

clean:
	rm -rf build
