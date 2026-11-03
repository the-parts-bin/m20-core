// The SPI flash layout and the firmware image's header: shared by the boot
// ROM (bootrom/), the firmware, and mkimage.py (which repeats the numbers).
//
// The flash (W25Q64, 8 MB) holds:
//   0x000000  the FPGA's bitstream (about 0.9 MB)
//   0x100000  the firmware image: this header, then the code, which the
//             boot ROM copies to load and jumps to at entry
//   0x200000  up to the end: a FAT disk image, read like the SD card when
//             no card answers (diskio.c)
#ifndef M20_IMAGE_H
#define M20_IMAGE_H

#include <stdint.h>

#define M20_FW_FLASH     0x100000u
#define M20_FW_MAX       0x080000u          // 512 KB: the image's room in SDRAM
#define M20_DISK_FLASH   0x200000u
#define M20_DISK_SIZE    0x600000u          // to the end of the 8 MB flash
#define M20_FW_MAGIC     0x4630324Du        // "M20F"

typedef struct {
    uint32_t magic;     // M20_FW_MAGIC
    uint32_t size;      // bytes of code after the header (a multiple of 4)
    uint32_t load;      // where it goes (SDRAM)
    uint32_t entry;     // where it starts
    uint32_t sum;       // sum of the code's 32-bit words
    uint32_t reserved[3];
} m20_fw_header_t;      // 32 bytes

#endif
