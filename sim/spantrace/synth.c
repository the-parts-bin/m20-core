// A synthetic command trace for sim/run_trace.sh and sim/spantrace/emu.c
// (the emulator against the RTL, frames compared bit for bit): random
// unlit and lit surfaces (tiled or not, both palette banks, a third of the
// lit ones of any width: tw_log2 15), spans and EDGE commands with and
// without clip windows, the depth test and texel-0 skip switched on and
// off (z written without the test leaves the z cache stale, as programs
// shouldn't: the emulator models it), the z stride sometimes 0 (no z
// without the test). Textures and lightmaps are random bytes, an eighth
// of them 0.
// Build: gcc -O2 synth.c -lm -o synth; usage: synth SEED SURFACES OUT.bin
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <stdint.h>
static FILE *o;
static void rec(uint32_t a, uint32_t b, uint32_t c) { uint32_t w[3] = {a, b, c}; fwrite(w, 4, 3, o); }
static void cmd(uint32_t r, uint32_t v) { rec(0, r, v); }
static void dir(uint32_t r, uint32_t v) { rec(1, r - 16, v); }
static double rnd(double lo, double hi) { return lo + (hi - lo) * (rand() / (RAND_MAX + 1.0)); }
static int32_t exponent(double o_, double du, double dv) {
    double m = fabs(o_), c;
    c = fabs(o_ + 639 * du); if (c > m) m = c;
    c = fabs(o_ + 359 * dv); if (c > m) m = c;
    c = fabs(o_ + 639 * du + 359 * dv); if (c > m) m = c;
    if (m < 1e-30) return 60;
    int e; frexp(m, &e); e = 30 - e; return e > 60 ? 60 : e;
}
static int32_t fix(double x, int32_t e) {
    double v = ldexp(x, e);
    if (v > 2147483647.0) v = 2147483647.0;
    if (v < -2147483648.0) v = -2147483648.0;
    return (int32_t)llrint(v);
}
int main(int argc, char **argv) {
    srand(atoi(argv[1]));
    int surfaces = atoi(argv[2]);
    o = fopen(argv[3], "wb");
    // memory: textures 0x100000..0x500000 random (some zero texels), lightmaps 0x500000..
    for (uint32_t a = 0x100000; a < 0x540000; a += 64) {
        uint32_t w[18] = {2, a};
        uint8_t *b = (uint8_t *)&w[2];
        for (int i = 0; i < 64; i++) { int r = rand(); b[i] = (r & 7) == 0 ? 0 : (uint8_t)(r >> 8); }
        fwrite(w, 4, 18, o);
    }
    dir(16, 0); dir(17, 640); dir(18, 0x80000); dir(19, 640);
    dir(24, 0);
    for (int i = 0; i < 512; i++) dir(25, (uint32_t)rand() & 0xFFFFFF);
    dir(26, 0);
    for (int k = 0; k < surfaces; k++) {
        // depth test / texel 0 / z stride occasionally changed (registers set while idle: the tb waits)
        if (k % 7 == 0) dir(26, (uint32_t)(rand() & 3));
        if (k % 23 == 0) dir(19, rand() % 5 == 0 ? 0 : 640);
        int kind = k % 3;
        int w = 8 << (rand() % 6), h = 8 << (rand() % 6);
        // a third lit textures of any width (tw_log2 15, rows tex_w apart: a
        // model's skin), mip 0 so that the lightmap stays small
        int stride = rand() % 3 == 0;
        if (stride) { w = 8 + rand() % 120; h = 8 + rand() % 56; }
        double zc = kind == 2 ? rnd(1e-6, 1e-3) : rnd(1e-3, 0.4);
        double zspread = kind == 1 ? 0.95 : kind == 2 ? 2.0 : 0.3;
        double zu = rnd(-1, 1) * zc * zspread / 320, zv = rnd(-1, 1) * zc * zspread / 180;
        double zo = zc - 320 * zu - 180 * zv;
        double sc = rnd(0, w), tc = rnd(0, h);
        double sdu = rnd(-1, 1) * zc * rnd(0.05, 2), sdv = rnd(-1, 1) * zc * rnd(0.05, 2);
        double tdu = rnd(-1, 1) * zc * rnd(0.05, 2), tdv = rnd(-1, 1) * zc * rnd(0.05, 2);
        double so = sc * zc - 320 * sdu - 180 * sdv, to = tc * zc - 320 * tdu - 180 * tdv;
        int es = exponent(so, sdu, sdv), et = exponent(to, tdu, tdv);
        int lit = rand() % 2;
        uint32_t tex = 0x100000u + ((uint32_t)rand() % 0x3C0000u);
        int tw = 3 + rand() % 6, th = 3 + rand() % 6, mip = rand() % 4;
        if (stride) { tw = 15; th = 6; mip = 0; }
        int lw = ((w << mip) >> 4) + 1, lh = ((h << mip) >> 4) + 1;
        if (lw > 17 || lh > 17 || lw * lh > 6 * 64) lit = 0;
        if (lit) {
            uint32_t lm = 0x500000u + ((uint32_t)rand() % 0x3F000u & ~63u);
            cmd(0, 1u << 30 | (uint32_t)(rand() & 1) << 29 | (uint32_t)(4 - mip > 0 ? 4 - mip : 0) << 26 |
                   (uint32_t)th << 22 | (uint32_t)tw << 18 | (uint32_t)(rand() & ((1 << th) - 1)) << 9 |
                   (uint32_t)(stride ? rand() % 64 : rand() & ((1 << tw) - 1)));
            cmd(0, 2u << 30 | (uint32_t)(rand() & 1) << 28 | 1u << 27 | (uint32_t)lh << 22 | (uint32_t)lw << 17 | lm >> 6);
        } else {
            cmd(0, 2u << 30 | (uint32_t)(rand() & 1) << 28);
        }
        cmd(1, tex);
        cmd(2, (uint32_t)w | (uint32_t)es << 12 | (uint32_t)et << 18);
        cmd(3, (uint32_t)fix(so, es)); cmd(4, (uint32_t)fix(sdu, es)); cmd(5, (uint32_t)fix(sdv, es));
        cmd(6, (uint32_t)fix(to, et)); cmd(7, (uint32_t)fix(tdu, et)); cmd(8, (uint32_t)fix(tdv, et));
        cmd(9, (uint32_t)fix(zo, 31)); cmd(10, (uint32_t)fix(zu, 31)); cmd(11, (uint32_t)fix(zv, 31));
        cmd(12, (uint32_t)(int32_t)rnd(-65536, 65536)); cmd(13, (uint32_t)(int32_t)rnd(-65536, 65536));
        cmd(14, (uint32_t)((w << 16) - 1)); cmd(15, (uint32_t)((h << 16) - 1));
        int n = 1 + rand() % 5;
        for (int j = 0; j < n; j++) {
            if (rand() % 2) {
                int u = rand() % 640, v = rand() % 360, maxc = 640 - u;
                int count = 1 + rand() % (maxc < 80 ? maxc : (rand() % 4 ? 40 : maxc));
                cmd(0, (uint32_t)count << 19 | (uint32_t)v << 10 | (uint32_t)u);
            } else {
                int L = rand() % 4 != 0 || j == 0, R = rand() % 4 != 0 || j == 0, C = rand() % 3 == 0 || (k == 0 && j == 0);
                int y0 = rand() % 360, y1 = y0 + 1 + rand() % 60; if (y1 > 360) y1 = 360;
                if (rand() % 20 == 0) y1 = y0;   // no rows
                cmd(0, 3u << 30 | (uint32_t)L << 29 | (uint32_t)R << 28 | (uint32_t)C << 27 | (uint32_t)y0 << 9 | (uint32_t)y1);
                if (C) { int cl = rand() % 640, cr = cl + rand() % (640 - cl); cmd(0, (uint32_t)cr << 16 | (uint32_t)cl); }
                if (L) { cmd(0, (uint32_t)(int32_t)rnd(-200 * 65536.0, 840 * 65536.0)); cmd(0, (uint32_t)(int32_t)rnd(-4 * 65536.0, 4 * 65536.0)); }
                if (R) { cmd(0, (uint32_t)(int32_t)rnd(-200 * 65536.0, 840 * 65536.0)); cmd(0, (uint32_t)(int32_t)rnd(-4 * 65536.0, 4 * 65536.0)); }
            }
        }
    }
    fclose(o);
    return 0;
}
