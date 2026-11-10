// sdimg IMG SIZE_MB DIR [LABEL]: an SD card image holding DIR's files, made
// with the firmware's own FatFs: an MBR with one exFAT partition from 4 MB
// (an SD card's erase block), 128 KB clusters, as the cards in use are.
//
// Why exFAT with large clusters: Quake keeps pak0.pak open and seeks to
// each file it loads, and FatFs follows the cluster chain from the start
// of the file on every backward seek. exFAT marks a file written in one
// piece as contiguous and skips the chain; FAT32 on a small image needs
// 512-byte clusters, which cost about 140 FAT sector reads per seek in
// an 18 MB pak. Reads are by sector whatever the cluster size.
//
// Files get their modification times (sdput.py sync compares them).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#define DIR FF_DIR   // (FatFs's DIR, unused here, against the host's)
#include "ff.h"
#include "diskio.h"
#undef DIR
#include <dirent.h>

#define PART_START 8192u   // sectors: 4 MB
#define CLUSTER    131072u

static FILE *img;
static LBA_t base, nsect;   // the partition, in sectors

DSTATUS disk_initialize(BYTE pdrv) { return 0; }
DSTATUS disk_status(BYTE pdrv) { return 0; }
DRESULT disk_read(BYTE pdrv, BYTE *buf, LBA_t s, UINT n) {
    if (fseeko(img, (off_t)(base + s) * 512, SEEK_SET) || fread(buf, 512, n, img) != n) return RES_ERROR;
    return RES_OK;
}
DRESULT disk_write(BYTE pdrv, const BYTE *buf, LBA_t s, UINT n) {
    if (fseeko(img, (off_t)(base + s) * 512, SEEK_SET) || fwrite(buf, 512, n, img) != n) return RES_ERROR;
    return RES_OK;
}
DRESULT disk_ioctl(BYTE pdrv, BYTE cmd, void *buf) {
    switch (cmd) {
    case CTRL_SYNC: return fflush(img) ? RES_ERROR : RES_OK;
    case GET_SECTOR_COUNT: *(LBA_t *)buf = nsect; return RES_OK;
    case GET_SECTOR_SIZE: *(WORD *)buf = 512; return RES_OK;
    case GET_BLOCK_SIZE: *(DWORD *)buf = PART_START; return RES_OK;
    }
    return RES_PARERR;
}

static DWORD fat_time(time_t t) {   // FAT's fields, UTC (as sdput.py)
    struct tm *g = gmtime(&t);
    if (g->tm_year < 80) return (DWORD)1 << 21 | (DWORD)1 << 16;   // 1980-01-01
    return (DWORD)(g->tm_year - 80) << 25 | (DWORD)(g->tm_mon + 1) << 21 | (DWORD)g->tm_mday << 16 |
           (DWORD)g->tm_hour << 11 | (DWORD)g->tm_min << 5 | (DWORD)(g->tm_sec / 2);
}
DWORD get_fattime(void) { return fat_time(time(NULL)); }

static int fail(const char *what, const char *path, FRESULT fr) {
    fprintf(stderr, "sdimg: %s %s: FatFs error %d\n", what, path, fr);
    return 1;
}

// Copies the directory host/ into the volume's dir/ (both without a trailing slash).
static int copy_dir(const char *host, const char *dir) {
    DIR *d = opendir(host);
    if (!d) { perror(host); return 1; }
    struct dirent *e;
    static BYTE buf[1 << 20];
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char hp[4096], vp[1024];
        snprintf(hp, sizeof hp, "%s/%s", host, e->d_name);
        snprintf(vp, sizeof vp, "%s/%s", dir, e->d_name);
        struct stat st;
        if (stat(hp, &st)) { perror(hp); return 1; }
        FRESULT fr;
        if (S_ISDIR(st.st_mode)) {
            if ((fr = f_mkdir(vp)) != FR_OK) return fail("mkdir", vp, fr);
            if (copy_dir(hp, vp)) return 1;
        } else {
            FILE *src = fopen(hp, "rb");
            if (!src) { perror(hp); return 1; }
            FIL f;
            if ((fr = f_open(&f, vp, FA_WRITE | FA_CREATE_NEW)) != FR_OK) return fail("create", vp, fr);
            // (written in order onto a fresh volume, each file is one
            // contiguous run, which exFAT records: no FAT chain to follow)
            size_t n;
            UINT done;
            while ((n = fread(buf, 1, sizeof buf, src)) > 0)
                if ((fr = f_write(&f, buf, (UINT)n, &done)) != FR_OK || done != n) return fail("write", vp, fr ? fr : FR_DENIED);
            fclose(src);
            if ((fr = f_close(&f)) != FR_OK) return fail("close", vp, fr);
        }
        FILINFO fi;
        DWORD t = fat_time(st.st_mtime);
        fi.fdate = (WORD)(t >> 16);
        fi.ftime = (WORD)t;
        if ((fr = f_utime(vp, &fi)) != FR_OK) return fail("set the time of", vp, fr);
    }
    closedir(d);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: sdimg IMG SIZE_MB DIR [LABEL]\n");
        return 2;
    }
    long mb = atol(argv[2]);
    if (mb < 8) { fprintf(stderr, "sdimg: at least 8 MB\n"); return 2; }
    img = fopen(argv[1], "w+b");
    if (!img) { perror(argv[1]); return 1; }
    LBA_t total = (LBA_t)mb * 2048u;
    if (ftruncate(fileno(img), (off_t)total * 512)) { perror(argv[1]); return 1; }

    // The MBR: one partition, type 07 (exFAT), from PART_START to the end
    BYTE mbr[512] = {0};
    BYTE *p = mbr + 446;
    nsect = total - PART_START;
    p[0] = 0x00;                                   // not bootable
    p[1] = 0xFE; p[2] = 0xFF; p[3] = 0xFF;         // CHS: unused (LBA)
    p[4] = 0x07;
    p[5] = 0xFE; p[6] = 0xFF; p[7] = 0xFF;
    for (int i = 0; i < 4; i++) p[8 + i] = (BYTE)(PART_START >> (8 * i)), p[12 + i] = (BYTE)(nsect >> (8 * i));
    mbr[510] = 0x55; mbr[511] = 0xAA;
    if (fwrite(mbr, 512, 1, img) != 1) { perror(argv[1]); return 1; }
    base = PART_START;

    static BYTE work[1 << 16];
    MKFS_PARM opt = {FM_EXFAT | FM_SFD, 0, 0, 0, CLUSTER};   // (SFD: inside the partition above)
    FRESULT fr;
    FATFS fs;
    if ((fr = f_mkfs("", &opt, work, sizeof work)) != FR_OK) return fail("format", argv[1], fr);
    if ((fr = f_mount(&fs, "", 1)) != FR_OK) return fail("mount", argv[1], fr);
    if (argc > 4 && (fr = f_setlabel(argv[4])) != FR_OK) return fail("label", argv[4], fr);
    if (copy_dir(argv[3], "")) return 1;
    DWORD free_cl;
    FATFS *pfs;
    f_getfree("", &free_cl, &pfs);
    f_unmount("");
    if (fclose(img)) { perror(argv[1]); return 1; }
    printf("%s: %ld MB, exFAT from %u KB, clusters of %u KB, %lu MB free\n", argv[1], mb, PART_START / 2u,
           CLUSTER / 1024u, (unsigned long)((QWORD)free_cl * CLUSTER >> 20));
    return 0;
}
