// The span engine emulated in C (span_emu.h): rtl/span_engine.v's command
// decoding, edge walk, lightmap, palettes and depth test, over span_core.h.
#include <stdio.h>
#include <string.h>
#include "span_emu.h"

span_emu_stats_t span_emu_stats;

static uint8_t *e_mem;                 // SDRAM offset 0
#define AMASK 0x7FFFFFu                // 23-bit offsets

// Direct registers. One stride for both buffers: a pixel's z sits in the
// line zoff_line (zb_base's line - fb_base's) past its own, at the same
// offset; the z stride only says whether there's z (0: none written).
static uint32_t e_fb_base, e_fb_stride, e_zb_base, e_zb_stride, e_zoff_line;
static uint32_t e_pal[512], e_pal_wa;
static int e_ztest, e_zskip0;

// Surface registers
static uint32_t e_tex_base;
static int e_lit, e_pal_bank;
static uint8_t e_lmram[512];

// The edge walk
static uint32_t e_todo;                // words to come: clip, xl, dl, xr, dr (bits 4..0)
static uint32_t e_gy, e_gy1;
static int32_t e_xl, e_dl, e_xr, e_dr;
static uint32_t e_clip_l, e_clip_r;

// The z cache (with the depth test): 32 lines of 64 bytes, direct-mapped
// and tagged by the pixels' frame line (z goes by its pixel's frame address
// inside the engine), emptied by a frame or z base write. Anything else
// that writes the z buffer
// (the depth writes without the test, the CPU) goes around it, so a line
// it holds can be stale: its depths are what the test compares with, and
// its write-back (whole lines, here at once) puts them back in memory.
// (The RTL also prefetches the next span's lines: where lines are stale,
// which ones it holds can differ from this.)
#define ZLINES 32u
static uint8_t e_zc[ZLINES][64];
static uint32_t e_zc_line[ZLINES], e_zc_valid;

// The span being drawn
static uint32_t e_fb;                  // its first pixel's address

static void warn_once(int *done, const char *msg) {
    if (!*done) {
        *done = 1;
        fprintf(stderr, "span_emu: %s\n", msg);
    }
}

static inline uint16_t sc_shade(uint32_t rgb888, int32_t texel, int32_t scale);   // (span_core.h)

static inline void e_pixel(int32_t i, int32_t tex_off, int32_t z16, int32_t scale) {
    uint32_t texel = e_mem[(e_tex_base + ((uint32_t)tex_off & AMASK)) & AMASK];
    uint32_t fa = (e_fb + 2u * (uint32_t)i) & AMASK;
    uint32_t fl = fa >> 6, zl6 = ((fl + e_zoff_line) & 0x1FFFFu) << 6;   // the z's line
    uint32_t za = zl6 | (fa & 63u);
    uint16_t z = (uint16_t)z16;
    span_emu_stats.pixels_in++;
    int keep = !(e_zskip0 && texel == 0);
    uint8_t *zl = 0;
    if (e_ztest) {
        static int ws;
        uint32_t k = fl & (ZLINES - 1u);
        zl = e_zc[k];
        if (!(e_zc_valid >> k & 1u) || e_zc_line[k] != fl) {
            memcpy(zl, e_mem + zl6, 64);
            e_zc_line[k] = fl;
            e_zc_valid |= 1u << k;
        } else if (memcmp(zl + (za & 63u), e_mem + za, 2) != 0) {
            span_emu_stats.z_stale++;
            warn_once(&ws, "the z cache holds a stale depth (the z buffer written around it since: "
                           "the depth test switched, or the CPU wrote it, without a z base write)");
        }
        uint16_t zold = (uint16_t)(zl[za & 63u] | zl[(za & 63u) + 1u] << 8);
        keep = keep && z >= zold;
    }
    if (keep) {
        uint16_t c = sc_shade(e_pal[(uint32_t)e_pal_bank << 8 | texel], (int32_t)texel, e_lit ? scale : 128);
        e_mem[fa] = (uint8_t)c;
        e_mem[fa + 1] = (uint8_t)(c >> 8);
        span_emu_stats.pixels++;
    }
    if (zl && keep) {
        zl[za & 63u] = (uint8_t)z;
        zl[(za & 63u) + 1u] = (uint8_t)(z >> 8);
        memcpy(e_mem + zl6, zl, 64);
    } else if (!e_ztest && e_zb_stride != 0) {
        e_mem[za] = (uint8_t)z;
        e_mem[za + 1] = (uint8_t)(z >> 8);
    }
}

#define SC_PIXEL(i, tex_off, z16) e_pixel((i), (tex_off), (z16), 128)
#define SC_LPIXEL(i, tex_off, scale, z16) e_pixel((i), (tex_off), (z16), (scale))
#define SC_LIGHTMAP(k) ((int32_t)e_lmram[(uint32_t)(k) & 511u])
#include "span_core.h"

static sc_regs_t e_r;

static void e_span(uint32_t u, uint32_t v, uint32_t count) {
    static int w0, wz;
    if (count == 0) {
        span_emu_stats.zero_spans++;
        warn_once(&w0, "a span of 0 pixels (the engine's 10-bit count: 1024 on the board?)");
        return;
    }
    if ((e_ztest || e_zb_stride != 0) &&
        ((e_zb_stride != 0 && e_zb_stride != e_fb_stride) || ((e_zb_base - e_fb_base) & 2047u) != 0)) {
        span_emu_stats.z_layout++;
        warn_once(&wz, "z buffer not a multiple of 2 KB from the frame, or a z stride other than the frame's "
                       "(the engine uses the frame's: z sits zb_base - fb_base past each pixel)");
    }
    span_emu_stats.spans++;
    e_fb = (e_fb_base + 2u * (v * e_fb_stride) + 2u * u) & AMASK;
    if (e_lit) sc_span_lit(&e_r, (int32_t)u, (int32_t)v, (int32_t)count);
    else sc_span(&e_r, (int32_t)u, (int32_t)v, (int32_t)count);
}

// The edge walk's rows y .. y1 - 1 (span_engine.v: g_act, g1_*)
static void e_rows(void) {
    while (e_gy < e_gy1) {
        int16_t xl = (int16_t)((uint32_t)e_xl >> 16), xr = (int16_t)((uint32_t)e_xr >> 16);
        int lt = e_xl <= e_xr;
        int16_t a = lt ? xl : xr, b = lt ? xr : xl;
        int16_t cl = (int16_t)e_clip_l, cr = (int16_t)(e_clip_r + 1u);
        int16_t x0 = a < cl ? cl : a, xe = b > cr ? cr : b;
        if (x0 < xe) e_span((uint32_t)x0 & 1023u, e_gy, ((uint32_t)xe - (uint32_t)x0) & 1023u);
        e_xl = (int32_t)((uint32_t)e_xl + (uint32_t)e_dl);
        e_xr = (int32_t)((uint32_t)e_xr + (uint32_t)e_dr);
        e_gy = (e_gy + 1u) & 511u;
        if (e_gy == 0) break;   // (9 bits: y + 1 >= y1 compares the wrapped value)
    }
}

static void e_command(uint32_t reg, uint32_t v) {
    if (e_todo) {   // a word EDGE flagged, whatever its register
        if (e_todo & 16u) { e_clip_l = v & 1023u; e_clip_r = (v >> 16) & 1023u; e_todo &= ~16u; }
        else if (e_todo & 8u) { e_xl = (int32_t)v; e_todo &= ~8u; }
        else if (e_todo & 4u) { e_dl = (int32_t)v; e_todo &= ~4u; }
        else if (e_todo & 2u) { e_xr = (int32_t)v; e_todo &= ~2u; }
        else { e_dr = (int32_t)v; e_todo &= ~1u; }
        if (!e_todo) e_rows();
        return;
    }
    switch (reg) {
    case 0:
        switch (v >> 30) {
        case 0:
            e_span(v & 1023u, (v >> 10) & 511u, (v >> 19) & 1023u);
            break;
        case 1:   // LIT_A
            e_r.soff = (int32_t)(v & 511u);
            e_r.toff = (int32_t)((v >> 9) & 511u);
            e_r.tw_log2 = (int32_t)((v >> 18) & 15u);
            e_r.th_log2 = (int32_t)((v >> 22) & 15u);
            e_r.lshift = (int32_t)((v >> 26) & 7u);
            e_r.tiled = (int32_t)((v >> 29) & 1u);
            break;
        case 2: {   // LIT_B
            e_lit = (int)((v >> 27) & 1u);
            uint32_t lh = (v >> 22) & 31u, lw = (v >> 17) & 31u;
            e_r.lw = (int32_t)lw;
            e_pal_bank = (int)((v >> 28) & 1u);
            if (e_lit) {
                uint32_t lines = ((lw * lh + 63u) >> 6) & 7u, base = (v & 0x1FFFFu) << 6;
                for (uint32_t k = 0; k < lines * 64u; k++) e_lmram[k & 511u] = e_mem[(base + k) & AMASK];
                span_emu_stats.lightmaps++;
            }
            break;
        }
        default:   // EDGE {L[29], R[28], clip[27], y0[17:9], y1[8:0]}
            span_emu_stats.edges++;
            e_todo = ((v >> 27) & 1u) << 4 | ((v >> 29) & 1u) * 12u | ((v >> 28) & 1u) * 3u;
            e_gy = (v >> 9) & 511u;
            e_gy1 = v & 511u;
            if (!e_todo) e_rows();
            break;
        }
        break;
    case 1: e_tex_base = v & AMASK; break;
    case 2:
        e_r.tex_w = (int32_t)(v & 4095u);
        e_r.es = (int32_t)((v >> 12) & 63u);
        e_r.et = (int32_t)((v >> 18) & 63u);
        break;
    case 3: e_r.s0 = (int32_t)v; break;
    case 4: e_r.su = (int32_t)v; break;
    case 5: e_r.sv = (int32_t)v; break;
    case 6: e_r.t0 = (int32_t)v; break;
    case 7: e_r.tu = (int32_t)v; break;
    case 8: e_r.tv = (int32_t)v; break;
    case 9: e_r.z0 = (int32_t)v; break;
    case 10: e_r.zu = (int32_t)v; break;
    case 11: e_r.zv = (int32_t)v; break;
    case 12: e_r.sadj = (int32_t)v; break;
    case 13: e_r.tadj = (int32_t)v; break;
    case 14: e_r.smax = (int32_t)v; break;
    default: e_r.tmax = (int32_t)v; break;
    }
}

void span_emu_init(void *sdram) {
    e_mem = (uint8_t *)sdram;
    sc_tables();
    memset(&e_r, 0, sizeof e_r);
    memset(&span_emu_stats, 0, sizeof span_emu_stats);
    e_todo = 0;
    e_lit = e_pal_bank = 0;
    e_ztest = e_zskip0 = 0;
    e_zc_valid = 0;
}

void span_emu_write(uint32_t reg, uint32_t v) {
    reg &= 31u;
    if (reg < 16u) {   // the command FIFO
        e_command(reg, v);
        return;
    }
    if (reg & 4u) return;   // (20..23, 28..31: no register)
    switch ((reg >> 1 & 4u) | (reg & 3u)) {
    case 0: e_fb_base = v & AMASK; e_zc_valid = 0; break;
    case 1: e_fb_stride = v & 1023u; break;
    case 2: e_zb_base = v & AMASK; e_zc_valid = 0; break;
    case 3: e_zb_stride = v & 1023u; break;
    case 4: e_pal_wa = v & 511u; break;
    case 5: e_pal[e_pal_wa] = v & 0xFFFFFFu; e_pal_wa = (e_pal_wa + 1u) & 511u; break;
    case 6: e_ztest = (int)(v & 1u); e_zskip0 = (int)(v >> 1 & 1u); break;
    default: break;
    }
    e_zoff_line = ((e_zb_base >> 6) - (e_fb_base >> 6)) & 0x1FFFFu;
}

uint32_t span_emu_read(uint32_t reg) {
    switch (reg & 3u) {
    case 0: return 0;   // never busy, the FIFO empty
    case 1: return span_emu_stats.pixels;
    default: return 0;  // misses, cycles
    }
}
