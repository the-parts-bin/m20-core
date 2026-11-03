// Test vectors for rtl/span_core.v (sim/run_span.sh): random surfaces and
// spans, and what the reference arithmetic (firmware/span_core.h) makes
// of them, pixel by pixel. Built and run on the PC.
//
// Output, one record per line, numbers in hex:
//   S tex_w s0 su sv t0 tu tv z0 zu zv es et sadj tadj smax tmax
//   P u v count                       a span, followed by count lines:
//   X tex_off z16                     its pixels
//   E                                 the end
// Usage: gen SEED SURFACES > vectors.txt
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static FILE *out;
#define SC_PIXEL(i, tex_off, z16) fprintf(out, "X %x %x\n", (unsigned)(tex_off), (unsigned)(uint16_t)(z16))
#include "span_core.h"

static double rnd(double lo, double hi) { return lo + (hi - lo) * (rand() / (RAND_MAX + 1.0)); }

// As the driver (span_engine.c): the exponent that fits the largest
// |o + u du + v dv| over 320 x 240 into 30 bits, and the conversion.
static int32_t exponent(double o, double du, double dv) {
    double m = fabs(o), c;
    c = fabs(o + 319 * du); if (c > m) m = c;
    c = fabs(o + 239 * dv); if (c > m) m = c;
    c = fabs(o + 319 * du + 239 * dv); if (c > m) m = c;
    if (m < 1e-30) return 60;
    int e;
    frexp(m, &e);
    e = 30 - e;
    return e > 60 ? 60 : e;
}

static int32_t fix(double x, int32_t e) {
    double v = ldexp(x, e);
    if (v > 2147483647.0) v = 2147483647.0;
    if (v < -2147483648.0) v = -2147483648.0;
    return (int32_t)llrint(v);
}

int main(int argc, char **argv) {
    out = stdout;
    srand(argc > 1 ? atoi(argv[1]) : 1);
    int surfaces = argc > 2 ? atoi(argv[2]) : 100;
    sc_tables();
    for (int k = 0; k < surfaces; k++) {
        sc_regs_t r;
        int kind = k % 3;   // 0 mild, 1 steep, 2 near-degenerate
        int w = 8 << (rand() % 6);              // 8 .. 256 texels
        int h = 8 << (rand() % 6);
        double zc = kind == 2 ? rnd(1e-6, 1e-3) : rnd(1e-3, 0.4);   // 1/z at the centre
        double zspread = kind == 1 ? 0.95 : kind == 2 ? 2.0 : 0.3;
        double zu = rnd(-1, 1) * zc * zspread / 160, zv = rnd(-1, 1) * zc * zspread / 120;
        double zo = zc - 160 * zu - 120 * zv;
        double sc = rnd(0, w), tc = rnd(0, h);   // texel at the centre
        double sdu = rnd(-1, 1) * zc * rnd(0.05, 2), sdv = rnd(-1, 1) * zc * rnd(0.05, 2);
        double tdu = rnd(-1, 1) * zc * rnd(0.05, 2), tdv = rnd(-1, 1) * zc * rnd(0.05, 2);
        double so = sc * zc - 160 * sdu - 120 * sdv, to = tc * zc - 160 * tdu - 120 * tdv;
        r.tex_w = w;
        r.es = exponent(so, sdu, sdv);
        r.et = exponent(to, tdu, tdv);
        r.s0 = fix(so, r.es); r.su = fix(sdu, r.es); r.sv = fix(sdv, r.es);
        r.t0 = fix(to, r.et); r.tu = fix(tdu, r.et); r.tv = fix(tdv, r.et);
        r.z0 = fix(zo, 31); r.zu = fix(zu, 31); r.zv = fix(zv, 31);
        r.sadj = (int32_t)rnd(-65536, 65536);
        r.tadj = (int32_t)rnd(-65536, 65536);
        r.smax = (w << 16) - 1;
        r.tmax = (h << 16) - 1;
        printf("S %x %x %x %x %x %x %x %x %x %x %x %x %x %x %x %x\n", r.tex_w,
               (unsigned)r.s0, (unsigned)r.su, (unsigned)r.sv, (unsigned)r.t0, (unsigned)r.tu,
               (unsigned)r.tv, (unsigned)r.z0, (unsigned)r.zu, (unsigned)r.zv, r.es, r.et,
               (unsigned)r.sadj, (unsigned)r.tadj, (unsigned)r.smax, (unsigned)r.tmax);
        int spans = 1 + rand() % 6;
        for (int j = 0; j < spans; j++) {
            int u = rand() % 320, v = rand() % 240;
            int maxc = 320 - u;
            int count = 1 + rand() % (maxc < 80 ? maxc : (rand() % 4 ? 40 : maxc));
            printf("P %x %x %x\n", u, v, count);
            sc_span(&r, u, v, count);
        }
    }
    printf("E\n");
    return 0;
}
