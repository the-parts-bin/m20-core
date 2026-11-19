// firmware/span_emu.c on a command trace (the format of sim/run_trace.sh's,
// TRX's s_hwr_span.h): the frame and depth buffers it draws, as tb.cpp
// writes them, to compare the emulator with the RTL.
// Build: gcc -O2 -I../../firmware emu.c ../../firmware/span_emu.c -o emu
// Usage: emu TRACE OUT.ppm   (also OUT.ppm.z)
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "span_emu.h"

static uint8_t mem[8 << 20];

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "emu TRACE OUT.ppm\n"); return 1; }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 1; }
    fseek(f, 0, SEEK_END);
    long n = ftell(f) / 4;
    fseek(f, 0, SEEK_SET);
    uint32_t *tr = malloc((size_t)n * 4);
    if (fread(tr, 4, (size_t)n, f) != (size_t)n) { fprintf(stderr, "short read\n"); return 1; }
    fclose(f);
    // Memory records first, all of them (as tb.cpp)
    for (long i = 0; i < n;) {
        if (tr[i] == 2) { memcpy(mem + tr[i + 1], &tr[i + 2], 64); i += 18; }
        else i += 3;
    }
    span_emu_init(mem);
    for (long i = 0; i < n;) {
        uint32_t k = tr[i];
        if (k == 2) { i += 18; continue; }
        if (k == 0) span_emu_write(tr[i + 1], tr[i + 2]);
        else if (k == 1) span_emu_write(tr[i + 1] + 16, tr[i + 2]);
        i += 3;
    }
    printf("%s: spans %u, pixels %u of %u, edges %u, lightmaps %u\n", argv[1], span_emu_stats.spans,
           span_emu_stats.pixels, span_emu_stats.pixels_in, span_emu_stats.edges, span_emu_stats.lightmaps);
    FILE *o = fopen(argv[2], "wb");
    fprintf(o, "P6\n640 360\n255\n");
    for (int i = 0; i < 640 * 360; i++) {
        uint16_t p = (uint16_t)(mem[i * 2] | mem[i * 2 + 1] << 8);
        uint8_t rgb[3] = { (uint8_t)((p >> 11) << 3), (uint8_t)(((p >> 5) & 63) << 2), (uint8_t)((p & 31) << 3) };
        fwrite(rgb, 1, 3, o);
    }
    fclose(o);
    char zn[1024];
    snprintf(zn, sizeof zn, "%s.z", argv[2]);
    FILE *z = fopen(zn, "wb");
    fwrite(mem + 0x80000, 1, 640 * 360 * 2, z);
    fclose(z);
    return 0;
}
