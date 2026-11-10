# sdimg: an SD card image (MBR, one exFAT partition) of a directory, made
# on the PC with the firmware's own FatFs (see sdimg.c).
CC     ?= cc
FW     := ../../firmware
CFLAGS := -O2 -Wall -Wno-unused-parameter -DFF_FS_READONLY=0 -DFF_USE_CHMOD=1 -DFF_USE_MKFS=1 -I$(FW)/fatfs
SRCS   := sdimg.c $(FW)/fatfs/ff.c $(FW)/fatfs/ffunicode.c

build/sdimg: $(SRCS) $(FW)/fatfs/ffconf.h | build
	$(CC) $(CFLAGS) $(SRCS) -o $@

build:
	mkdir -p build

clean:
	rm -rf build
