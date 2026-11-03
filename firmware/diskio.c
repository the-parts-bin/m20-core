// FatFs disk I/O glue: drive 0 is the SD card, or, when no card answers,
// m20's disk image in the SPI flash (flashdisk.c, read-only). Read-only
// unless FatFs is built with FF_FS_READONLY 0 (tools/sdput).
#include "fatfs/ff.h"
#include "fatfs/diskio.h"
#include "sd.h"
#include "flashdisk.h"
#include "m20_image.h"

static DSTATUS status = STA_NOINIT;
static int from_flash;

int disk_from_flash(void) {
    return from_flash;
}

// Drive 0 from the flash's disk image from now on, card or not (for a
// card without the program's files); 0 if there's no image. Unmount first.
int disk_use_flash(void) {
    if (!flashdisk_probe()) return 0;
    from_flash = 1;
    status = STA_PROTECT;
    return 1;
}

DSTATUS disk_status(BYTE pdrv) {
    return pdrv ? STA_NOINIT : status;
}

DSTATUS disk_initialize(BYTE pdrv) {
    if (pdrv) return STA_NOINIT;
    if (status & STA_NOINIT) {
        sd_info_t info;
        if (sd_init(&info) == 0) {
            from_flash = 0;
            status = FF_FS_READONLY ? STA_PROTECT : 0;
        } else if (flashdisk_probe()) {
            from_flash = 1;
            status = STA_PROTECT;
        }
    }
    return status;
}

DRESULT disk_read(BYTE pdrv, BYTE *buff, LBA_t sector, UINT count) {
    if (pdrv || (status & STA_NOINIT)) return RES_NOTRDY;
    if (from_flash) return flashdisk_read((uint32_t)sector, buff, count) ? RES_ERROR : RES_OK;
    return sd_read((uint32_t)sector, buff, count) ? RES_ERROR : RES_OK;
}

#if !FF_FS_READONLY
DRESULT disk_write(BYTE pdrv, const BYTE *buff, LBA_t sector, UINT count) {
    if (pdrv || (status & STA_NOINIT)) return RES_NOTRDY;
    if (from_flash) return RES_WRPRT;
    return sd_write((uint32_t)sector, buff, count) ? RES_ERROR : RES_OK;
}
#endif

DRESULT disk_ioctl(BYTE pdrv, BYTE cmd, void *buff) {
    (void)buff;
    if (pdrv || (status & STA_NOINIT)) return RES_NOTRDY;
    return cmd == CTRL_SYNC ? RES_OK : RES_PARERR;
}
