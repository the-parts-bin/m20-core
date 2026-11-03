// m20: a read-only disk in the SPI flash (M20_DISK_FLASH, m20_image.h), a
// FAT image written there with openFPGALoader (tools/mkdisk). diskio.c
// uses it when no SD card answers.
#ifndef FLASHDISK_H
#define FLASHDISK_H

#include <stdint.h>

// 1 if the flash holds a disk image (a boot sector, 0x55AA at its end).
int flashdisk_probe(void);

// Reads count 512-byte sectors from lba. Returns 0 on success.
int flashdisk_read(uint32_t lba, uint8_t *buf, uint32_t count);

// The image's room, in sectors.
#define FLASHDISK_SECTORS (M20_DISK_SIZE / 512u)

#endif
