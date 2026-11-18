// The span engine's arithmetic, in integers only: the reference for the
// RTL (rtl/span_core.v). Shared by the Quake port's span_engine.c
// (../quake) and sim/spantest (the RTL's test vectors, sim/run_span.sh),
// so that both compute the same thing bit for bit. See span_engine.c for
// what it does.
//
// The includer defines SC_PIXEL(i, tex_off, z16) first: pixel i of the
// span (u + i), its offset in the surface cache, and its 16-bit z. For
// the lit spans (sc_span_lit) also SC_LPIXEL(i, tex_off, scale, z16):
// the offset in the texture and the brightness, 1..256 (128 = 1.0, Quake's
// normal light, colormap row 32; 256 = 2.0, row 0), for sc_shade, and
// SC_LIGHTMAP(k): the surface's lightmap sample k, 8 bits (Quake's light
// value >> 6).
#ifndef SPAN_CORE_H
#define SPAN_CORE_H

#include <stdint.h>

#define SC_SEG 16   // pixels between perspective divisions

typedef struct {
    int32_t tex_w;          // surface cache width (cachewidth)
    int32_t s0, su, sv;     // s/z: origin, d/du, d/dv, scaled by 2^es
    int32_t t0, tu, tv;     // t/z, scaled by 2^et
    int32_t z0, zu, zv;     // 1/z, scaled by 2^31
    int32_t es, et;         // 0..60
    int32_t sadj, tadj;     // 16.16
    int32_t smax, tmax;     // bbextents, bbextentt
    // Lit spans (sc_span_lit): the texture itself, lit per pixel from the
    // surface's lightmap, instead of the surface cache
    int32_t tw_log2, th_log2;   // the texture's size at this mip level: powers of 2
                                // (tw_log2 15: any width, rows tex_w apart, s not
                                // wrapped, never tiled: sc_span_lit)
    int32_t soff, toff;         // the texel of the surface's (0, 0) ((texturemins >> mip) & (size - 1))
    int32_t lshift;             // texels per lightmap sample: 2^lshift (4 - mip)
    int32_t lw;                 // lightmap samples per row ((extents[0] >> 4) + 1)
    int32_t tiled;              // the texture in 8 x 8 tiles of 64 bytes, a row of tiles
                                // after another (sizes >= 8; LIT_A bit 29): sc_tiled()
} sc_regs_t;

// A texel's offset in a tiled texture (2^tw_log2 wide): the tile row, the
// tile, the texel in the tile
static inline int32_t sc_tiled(int32_t x, int32_t y, int32_t tw_log2) {
    return ((y >> 3) << (tw_log2 + 3)) | ((x >> 3) << 6) | ((y & 7) << 3) | (x & 7);
}

// 1/m for m in [1, 2): 2^17 / (1 + i/1024), i = 0..1024 (17-18 bits),
// and 1/n for the last segment's step: 65536 / n, n = 1..SC_SEG-1
static uint32_t sc_recip[1025];
static uint32_t sc_inv_n[SC_SEG];

// The edge walk (span_engine.v's EDGE command): a row's span from the two
// edges' x at that row (16.16, signed) and the window (clip_l .. clip_r):
// from min(xl, xr) >> 16 to max(xl, xr) >> 16 (exclusive), clamped. Returns
// its count (0: no span) and sets *x0. The engine then steps both x.
static inline int32_t sc_edge_row(int32_t xl, int32_t xr, int32_t clip_l, int32_t clip_r,
                                  int32_t *x0) {
    int32_t a = (xl <= xr ? xl : xr) >> 16, b = (xl <= xr ? xr : xl) >> 16;
    a = a < clip_l ? clip_l : a;
    b = b > clip_r + 1 ? clip_r + 1 : b;
    *x0 = a;
    return b > a ? b - a : 0;
}

static void sc_tables(void) {
    for (int i = 0; i <= 1024; i++) sc_recip[i] = (uint32_t)((1u << 27) / (1024u + (uint32_t)i));
    for (int n = 1; n < SC_SEG; n++) sc_inv_n[n] = 65536u / (uint32_t)n;
}

// s (or t) = v / izi in 16.16, plus adj, clamped to [lo, hi].
// v: s/z * 2^e; izi: 1/z * 2^31.
static int32_t sc_persp(int32_t v, int32_t izi, int32_t e, int32_t adj, int32_t lo, int32_t hi) {
    if (izi < 1) izi = 1;
    int lz = __builtin_clz((uint32_t)izi);
    uint32_t m = (uint32_t)izi << lz;          // top bit set
    uint32_t idx = (m >> 21) & 1023u;          // the 10 bits after the leading 1
    uint32_t frac = (m >> 13) & 255u;          // the next 8
    uint32_t r = sc_recip[idx] - (((sc_recip[idx] - sc_recip[idx + 1u]) * frac) >> 8);
    // r ~ 2^17 * 2^31 / m = 2^48 / m, so 1/izi = r * 2^lz / 2^48, and
    // s = v / 2^e / (izi / 2^31) * 2^16 = v * r * 2^(lz - 48 + 31 + 16 - e)
    int64_t p = (int64_t)v * (int64_t)r;       // 32 x 18 bits
    int sh = 1 + e - lz;                        // 48 - 31 - 16 + e - lz
    int64_t s;
    if (sh >= 63) s = 0;
    else if (sh >= 0) s = p >> sh;
    else if (sh > -16) s = p * ((int64_t)1 << -sh);
    else s = p < 0 ? INT32_MIN : INT32_MAX;     // (out of range either way)
    // saturated at +-2^33 (lo, adj and hi are 32-bit: the same results),
    // as the hardware does; and so p = -2^48 shifted left by 15, -2^63,
    // doesn't wrap when adj is negative
    if (s > ((int64_t)1 << 33)) s = (int64_t)1 << 33;
    else if (s < -((int64_t)1 << 33)) s = -((int64_t)1 << 33);
    s += adj;
    if (s > hi) s = hi;
    else if (s < lo) s = lo;
    return (int32_t)s;
}

// a + b * c in 32 bits, wrapping (as the hardware's adders do)
static int32_t sc_mac(int32_t a, int32_t b, int32_t c) {
    return (int32_t)((uint32_t)a + (uint32_t)b * (uint32_t)c);
}

static void sc_span(const sc_regs_t *r, int32_t u, int32_t v, int32_t count) {
    int32_t sdz = sc_mac(sc_mac(r->s0, v, r->sv), u, r->su);
    int32_t tdz = sc_mac(sc_mac(r->t0, v, r->tv), u, r->tu);
    int32_t izi = sc_mac(sc_mac(r->z0, v, r->zv), u, r->zu);
    int32_t zpix = izi;
    int32_t i = 0;

    int32_t s = sc_persp(sdz, izi, r->es, r->sadj, 0, r->smax);
    int32_t t = sc_persp(tdz, izi, r->et, r->tadj, 0, r->tmax);
    do {
        int32_t n = count >= SC_SEG ? SC_SEG : count;
        count -= n;
        int32_t s1, t1, ss = 0, ts = 0;
        int32_t adv = count ? SC_SEG : n - 1;
        sdz = sc_mac(sdz, adv, r->su);
        tdz = sc_mac(tdz, adv, r->tu);
        izi = sc_mac(izi, adv, r->zu);
        // (the ends are kept SC_SEG units above 0, so that stepping toward
        // them never takes s or t below 0; Quake's 8 for its 8 pixels)
        s1 = sc_persp(sdz, izi, r->es, r->sadj, SC_SEG, r->smax);
        t1 = sc_persp(tdz, izi, r->et, r->tadj, SC_SEG, r->tmax);
        if (count) {
            ss = (s1 - s) >> 4;
            ts = (t1 - t) >> 4;
        } else if (n > 1) {
            // rounded toward 0, as Quake's division: never past the end
            int64_t ps = (int64_t)(s1 - s) * sc_inv_n[n - 1];
            int64_t pt = (int64_t)(t1 - t) * sc_inv_n[n - 1];
            ss = (int32_t)((ps + (ps < 0 ? 65535 : 0)) >> 16);
            ts = (int32_t)((pt + (pt < 0 ? 65535 : 0)) >> 16);
        }
        for (int32_t k = 0; k < n; k++, i++) {
            SC_PIXEL(i, (s >> 16) + (t >> 16) * r->tex_w, (int16_t)(zpix >> 16));
            s += ss;
            t += ts;
            zpix = sc_mac(zpix, 1, r->zu);
        }
        s = s1;
        t = t1;
    } while (count > 0);
}

#ifdef SC_LPIXEL
// The light at s, t (16.16 texels), 8.8: the lightmap's samples are
// 2^lshift texels apart, from the surface's (0, 0); bilinear, with 8-bit
// fractions. (s and t stay below the extents, so i + 1 and j + 1 are
// samples.)
static int32_t sc_light(const sc_regs_t *r, int32_t s, int32_t t) {
    int32_t ls = s >> r->lshift, lt = t >> r->lshift;     // 16.16 samples
    int32_t i = ls >> 16, j = lt >> 16;
    int32_t fs = (ls >> 8) & 255, ft = (lt >> 8) & 255;
    int32_t k = j * r->lw + i;
    int32_t a = SC_LIGHTMAP(k), b = SC_LIGHTMAP(k + 1);
    int32_t c = SC_LIGHTMAP(k + r->lw), d = SC_LIGHTMAP(k + r->lw + 1);
    int32_t top = (a << 8) + (b - a) * fs;
    int32_t bot = (c << 8) + (d - c) * fs;
    return top + (((bot - top) * ft) >> 8);
}

// The brightness for a light (8.8, 0 brightest): (65536 - l) / 256, so
// 1..256 (the steps between segment ends can take l a little below 0)
static int32_t sc_scale(int32_t l) {
    return l < 0 ? 256 : (65536 - l) >> 8;
}

// A lit texel's colour, RGB565: the palette's RGB888 times the brightness
// (128 = 1.0), saturated; the fullbright colours (224..255) unlit, as
// Quake's colormap has them
static inline uint16_t sc_shade(uint32_t rgb888, int32_t texel, int32_t scale) {
    if (texel >= 224) scale = 128;
    uint32_t c[3];
    for (int k = 0; k < 3; k++) {
        uint32_t v = ((rgb888 >> (16 - 8 * k)) & 255u) * (uint32_t)scale >> 7;
        c[k] = v > 255u ? 255u : v;
    }
    return (uint16_t)((c[0] >> 3) << 11 | (c[1] >> 2) << 5 | (c[2] >> 3));
}

// A lit span: as sc_span, with the texel from the texture (wrapping, sizes
// powers of 2) and the light from the lightmap, at the segments' ends and
// linear between them (it's smooth: the error is small)
static void sc_span_lit(const sc_regs_t *r, int32_t u, int32_t v, int32_t count) {
    int32_t sdz = sc_mac(sc_mac(r->s0, v, r->sv), u, r->su);
    int32_t tdz = sc_mac(sc_mac(r->t0, v, r->tv), u, r->tu);
    int32_t izi = sc_mac(sc_mac(r->z0, v, r->zv), u, r->zu);
    int32_t zpix = izi;
    int32_t i = 0;
    const int32_t smask = (1 << r->tw_log2) - 1, tmask = (1 << r->th_log2) - 1;

    int32_t s = sc_persp(sdz, izi, r->es, r->sadj, 0, r->smax);
    int32_t t = sc_persp(tdz, izi, r->et, r->tadj, 0, r->tmax);
    int32_t l = sc_light(r, s, t);
    do {
        int32_t n = count >= SC_SEG ? SC_SEG : count;
        count -= n;
        int32_t s1, t1, l1, ss = 0, ts = 0, ls = 0;
        int32_t adv = count ? SC_SEG : n - 1;
        sdz = sc_mac(sdz, adv, r->su);
        tdz = sc_mac(tdz, adv, r->tu);
        izi = sc_mac(izi, adv, r->zu);
        s1 = sc_persp(sdz, izi, r->es, r->sadj, SC_SEG, r->smax);
        t1 = sc_persp(tdz, izi, r->et, r->tadj, SC_SEG, r->tmax);
        l1 = sc_light(r, s1, t1);
        if (count) {
            ss = (s1 - s) >> 4;
            ts = (t1 - t) >> 4;
            ls = (l1 - l) >> 4;
        } else if (n > 1) {
            int64_t ps = (int64_t)(s1 - s) * sc_inv_n[n - 1];
            int64_t pt = (int64_t)(t1 - t) * sc_inv_n[n - 1];
            int64_t pl = (int64_t)(l1 - l) * sc_inv_n[n - 1];
            ss = (int32_t)((ps + (ps < 0 ? 65535 : 0)) >> 16);
            ts = (int32_t)((pt + (pt < 0 ? 65535 : 0)) >> 16);
            ls = (int32_t)((pl + (pl < 0 ? 65535 : 0)) >> 16);
        }
        for (int32_t k = 0; k < n; k++, i++) {
            int32_t y = ((t >> 16) + r->toff) & tmask;
            int32_t off;
            if (r->tw_log2 == 15) {   // rows tex_w apart (16- and 24-bit sums, as the RTL)
                int32_t x = ((s >> 16) + r->soff) & 0xFFFF;
                off = (int32_t)(((uint32_t)x + (uint32_t)(y & 0xFFFF) * (uint32_t)r->tex_w) & 0xFFFFFFu);
            } else {
                int32_t x = ((s >> 16) + r->soff) & smask;
                off = r->tiled ? sc_tiled(x, y, r->tw_log2) : (y << r->tw_log2) + x;
            }
            SC_LPIXEL(i, off, sc_scale(l), (int16_t)(zpix >> 16));
            s += ss;
            t += ts;
            l += ls;
            zpix = sc_mac(zpix, 1, r->zu);
        }
        s = s1;
        t = t1;
        l = l1;
    } while (count > 0);
}

#endif   // SC_LPIXEL

#endif
