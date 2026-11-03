// The span engine's arithmetic, in integers only: the reference for the
// RTL (rtl/span_core.v). Shared by the Quake port's span_engine.c
// (../m20-quake) and sim/spantest (the RTL's test vectors, sim/run_span.sh),
// so that both compute the same thing bit for bit. See span_engine.c for
// what it does.
//
// The includer defines SC_PIXEL(i, tex_off, z16) first: pixel i of the
// span (u + i), its offset in the surface cache, and its 16-bit z.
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
} sc_regs_t;

// 1/m for m in [1, 2): 2^17 / (1 + i/1024), i = 0..1024 (17-18 bits),
// and 1/n for the last segment's step: 65536 / n, n = 1..SC_SEG-1
static uint32_t sc_recip[1025];
static uint32_t sc_inv_n[SC_SEG];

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

#endif
