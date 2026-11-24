# Builds the boot ROM (bootrom.c) and writes it into ../rtl/bootrom.v as
# initialized block RAM (../rtl/gen_bootrom.py). Requires a riscv32/64 GCC.

CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
OBJDUMP := $(CROSS)objdump

MARCH := rv32im_zba_zicsr_zifencei_zicbom
MABI  := ilp32

CFLAGS  := -march=$(MARCH) -mabi=$(MABI) -Os -ffreestanding -fno-builtin \
           -I../firmware -nostdlib -nostartfiles -Wall -Wextra
LDFLAGS := -T link.ld -Wl,--gc-sections -Wl,-Map=bootrom.map

all: ../rtl/bootrom.v

bootrom.elf: start.S bootrom.c link.ld ../firmware/m9b_map.h ../firmware/m20_image.h ../firmware/clock.h
	$(CC) $(CFLAGS) $(LDFLAGS) start.S bootrom.c -lgcc -o $@

bootrom.bin: bootrom.elf
	$(OBJCOPY) -O binary $< $@
	@size=$$(stat -c %s $@); echo "bootrom.bin: $$size of 3840 bytes (the build information takes the last 256)"; \
	  test $$size -le 3840 || { echo "too big for the boot ROM" >&2; exit 1; }

# The build information block (gen_build_info.py, ../firmware/m20_build_info.h)
# and the bitstream's user code: written on every build (the build time).
build_info.bin: bootrom.bin gen_build_info.py FORCE
	python3 gen_build_info.py bootrom.bin $@ ../impl/build_id.tcl

../rtl/bootrom.v: bootrom.bin build_info.bin ../rtl/gen_bootrom.py
	python3 ../rtl/gen_bootrom.py bootrom.bin $@ build_info.bin

FORCE:

# The simulation build (-DSIM: no SDRAM sweep), for ../sim/run_soc.sh
sim: ../sim/bootrom_sim.v

bootrom_sim.elf: start.S bootrom.c link.ld ../firmware/m9b_map.h ../firmware/m20_image.h ../firmware/clock.h
	$(CC) $(CFLAGS) -DSIM $(LDFLAGS) start.S bootrom.c -lgcc -o $@

bootrom_sim.bin: bootrom_sim.elf
	$(OBJCOPY) -O binary $< $@

../sim/bootrom_sim.v: bootrom_sim.bin ../rtl/gen_bootrom.py
	python3 ../rtl/gen_bootrom.py bootrom_sim.bin $@

disasm: bootrom.elf
	$(OBJDUMP) -d bootrom.elf

clean:
	rm -f bootrom.elf bootrom.bin bootrom.map build_info.bin ../rtl/bootrom.v

.PHONY: all sim disasm clean
