// Vectors for span_persp (sim/tb_persp.v, run_span.sh): random and extreme
// operands with sc_persp's result, a line each:
//   v izi e adj lo hi result   (hex, 32-bit; e 0..63)
// The extremes: izi 1 and other small values (big left shifts), e at both
// ends, v and adj at the limits, hi spanning everything (lo 0 or 16, as span_core), which reach the
// saturation and the 2^48 boundary of a left shift by 15.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

// (only sc_persp is used: the pixel hooks do nothing)
#define SC_PIXEL(i, off, z) ((void)0)
#define SC_LPIXEL(i, off, scale, z) ((void)0)
#define SC_LIGHTMAP(k) 0
#include "span_core.h"

static uint32_t rnd32(void) { return (uint32_t)rand() << 17 ^ (uint32_t)rand() << 3 ^ (uint32_t)rand(); }

static int32_t pick(const int32_t *extremes, int n) {
    return rand() % 3 ? (int32_t)rnd32() >> (rand() % 32) : extremes[rand() % n];
}

int main(int argc, char **argv) {
    srand(argc > 1 ? atoi(argv[1]) : 1);
    int n = argc > 2 ? atoi(argv[2]) : 20000;
    sc_tables();
    static const int32_t vx[] = {0, 1, -1, INT32_MAX, INT32_MIN, 1 << 30, -(1 << 30), 0x7FFF, -0x8000};
    static const int32_t zx[] = {1, 2, 3, 0, -5, INT32_MIN, INT32_MAX, 0x10000, 0x7FFF, 0x40000000};
    static const int32_t ax[] = {0, INT32_MAX, INT32_MIN, 0x10000, -0x10000};
    // (first the case where sc_persp's 64-bit sum wraps: v * r = -2^48
    // shifted left by 15 is -2^63, and a negative adj)
    static const int32_t fixed[][6] = {
        {INT32_MIN, 1, 15, -1, 0, 100}, {INT32_MIN, 1, 15, INT32_MIN, 0, INT32_MAX},
        {INT32_MIN, 1, 15, 0, 0, 100}, {INT32_MIN, -7, 15, 5, 16, INT32_MAX}};
    for (int i = 0; i < 4; i++)
        printf("%08x %08x %02x %08x %08x %08x %08x\n", (uint32_t)fixed[i][0], (uint32_t)fixed[i][1],
               (unsigned)fixed[i][2], (uint32_t)fixed[i][3], (uint32_t)fixed[i][4], (uint32_t)fixed[i][5],
               (uint32_t)sc_persp(fixed[i][0], fixed[i][1], fixed[i][2], fixed[i][3], fixed[i][4], fixed[i][5]));
    for (int i = 0; i < n; i++) {
        int32_t v = pick(vx, 9), izi = pick(zx, 10);
        int32_t e = rand() % 4 ? rand() % 64 : (rand() % 2 ? 63 : rand() % 3);
        int32_t adj = pick(ax, 5), lo, hi;
        switch (rand() % 3) {
        // (lo is 0 or 16, as span_core uses it; hi anything)
        case 0: lo = rand() % 2 ? 16 : 0; hi = INT32_MAX; break;
        case 1: lo = 0; hi = (int32_t)(rnd32() >> 1); break;
        default: lo = 16; hi = (int32_t)rnd32(); break;
        }
        printf("%08x %08x %02x %08x %08x %08x %08x\n", (uint32_t)v, (uint32_t)izi, (unsigned)e, (uint32_t)adj,
               (uint32_t)lo, (uint32_t)hi, (uint32_t)sc_persp(v, izi, e, adj, lo, hi));
    }
    return 0;
}
