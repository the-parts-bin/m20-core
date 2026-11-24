// m20: the disk image in the SPI flash (see flashdisk.h). Reads at 30 MHz
// with the flash's plain READ (0x03), 32 bits at a time through SPI_STREAM,
// and releases the flash's pins after each read (they are the FPGA's MSPI
// configuration pins, see README).
#include "flashdisk.h"
#include "m20_image.h"
#include "sd.h"

static void flash_read(uint32_t addr, uint8_t *buf, uint32_t n) {
    uint32_t div = SPI_DIV;   // the SD card's setting, restored after
    SPI_DIV = 0;              // CLOCK_HZ / 2: 30 MHz
    SPI_CTRL = SPI_FLASH_OE | SPI_CS_FLASH;
    spi_xfer(0x03u);
    spi_xfer((addr >> 16) & 0xFFu);
    spi_xfer((addr >> 8) & 0xFFu);
    spi_xfer(addr & 0xFFu);
    SPI_STREAM = 0;
    for (uint32_t i = 0; i < n; i += 4u) {
        uint32_t w = i + 4u < n ? SPI_STREAM : SPI_LAST;
        if (((uintptr_t)buf & 3u) == 0) {
            *(uint32_t *)(buf + i) = w;
        } else {
            buf[i] = (uint8_t)w;
            buf[i + 1u] = (uint8_t)(w >> 8);
            buf[i + 2u] = (uint8_t)(w >> 16);
            buf[i + 3u] = (uint8_t)(w >> 24);
        }
    }
    SPI_CTRL = SPI_FLASH_OE;   // CS high
    SPI_CTRL = 0;              // release the pins
    SPI_DIV = div;
}

int flashdisk_probe(void) {
    uint8_t s[512];
    flash_read(M20_DISK_FLASH, s, sizeof s);
    return s[510] == 0x55u && s[511] == 0xAAu;
}

int flashdisk_read(uint32_t lba, uint8_t *buf, uint32_t count) {
    if (lba + count > FLASHDISK_SECTORS) return 1;
    flash_read(M20_DISK_FLASH + 512u * lba, buf, 512u * count);
    return 0;
}
