// Span engine test for sim/tb_soc.v (sim/run_soc.sh fw_span): surfaces and
// spans from sim/spantest/gen.c (spans.h) drawn by the engine
// (rtl/span_engine.v) into a frame and z buffer in SDRAM, compared with
// the same drawn by the reference arithmetic (firmware/span_core.h) on the
// CPU. The cache handling is the driver's: the texture cleaned before the
// engine reads it, the buffers flushed before and invalidated after.
// Every other surface is lit (sc_span_lit): the texture wrapping, a
// lightmap loaded by the engine. The frame buffer is RGB565, through a
// random palette (shaded by the light on lit surfaces).
// Then the same again with the depth test (direct register 6 = 3: drawn only
// if at least as near as the z buffer, and texel 0 skipped) over a z buffer
// of a pattern, against the reference doing the same.
#include <stdint.h>
#include "m9b_map.h"

static uint16_t *ref_fb;
static int16_t *ref_zb;
static const uint8_t *tex;
static const uint8_t *ref_lm;
static uint32_t pal[256];   // RGB888
static uint16_t rgb565(uint32_t c) {
    return (uint16_t)((c >> 19 & 31u) << 11 | (c >> 10 & 63u) << 5 | (c >> 3 & 31u));
}
static int zmode;   // the depth test and texel 0 skipped (the second pass)
// (and in the second pass, lit textures of 8 x 8 or more are tiled)
#define TILED(L) (zmode && (L)[1] >= 3 && (L)[2] >= 3)
#define ZPASS(t_, z16, i) (!zmode || ((uint16_t)(z16) >= (uint16_t)ref_zb[i] && (t_) != 0))
#define SC_PIXEL(i, tex_off, z16) do { uint8_t t_ = tex[tex_off]; \
    if (ZPASS(t_, z16, i)) { ref_fb[i] = rgb565(pal[t_]); ref_zb[i] = (z16); } } while (0)
#define SC_LPIXEL(i, tex_off, scale, z16) do { uint8_t t_ = tex[tex_off]; \
    if (ZPASS(t_, z16, i)) { ref_fb[i] = sc_shade(pal[t_], t_, scale); ref_zb[i] = (z16); } } while (0)
#define SC_LIGHTMAP(k) ((int32_t)ref_lm[k])
#include "span_core.h"
#include "spans.h"

#define UART_DATA   (((volatile uint32_t *)M9B_UART)[0])
#define UART_STATUS (((volatile uint32_t *)M9B_UART)[1])
#define SPAN        ((volatile uint32_t *)0x490000u)
#define SPAN_STATUS SPAN[20]

#define ROWS    24u
#define TEX_OFF 0x200000u   // SDRAM offsets (the engine's addresses)
#define FB_OFF  0x300000u
#define ZB_OFF  0x320000u
#define RFB_OFF 0x340000u
#define RZB_OFF 0x360000u
#define LM_OFF  0x380000u   // the lightmaps, 512 bytes apart
#define LIT_A   (1u << 30)
#define LIT_B   (2u << 30)
#define AT(off) (M9B_PSRAM_BASE + (off))

static void putc_(char c) {
    while (UART_STATUS & 1u) {
    }
    UART_DATA = (uint8_t)c;
}
static void puts_(const char *s) {
    while (*s) putc_(*s++);
}
static void puthex(uint32_t v) {
    for (int s = 28; s >= 0; s -= 4) putc_("0123456789abcdef"[(v >> s) & 15u]);
}

static void clean(uint32_t a, uint32_t n) {
    for (uint32_t p = a & ~63u; p < a + n; p += 64u) asm volatile("cbo.clean (%0)" :: "r"(p) : "memory");
}
static void flush(uint32_t a, uint32_t n) {
    for (uint32_t p = a & ~63u; p < a + n; p += 64u) asm volatile("cbo.flush (%0)" :: "r"(p) : "memory");
}
static void inval(uint32_t a, uint32_t n) {
    for (uint32_t p = a & ~63u; p < a + n; p += 64u) asm volatile("cbo.inval (%0)" :: "r"(p) : "memory");
}

int main(void) {
    puts_("span test\n");
    uint8_t *t = (uint8_t *)AT(TEX_OFF);
    for (uint32_t i = 0; i < 65536u; i++) t[i] = (uint8_t)(i * 7u ^ (i >> 8) ^ 0x5Au);
    tex = t;
    clean(AT(TEX_OFF), 65536u);
    uint16_t *fb = (uint16_t *)AT(FB_OFF), *rfb = (uint16_t *)AT(RFB_OFF);
    int16_t *zb = (int16_t *)AT(ZB_OFF), *rzb = (int16_t *)AT(RZB_OFF);
    for (uint32_t i = 0; i < 320u * ROWS; i++) {
        fb[i] = rfb[i] = 0xEEEE;
        zb[i] = rzb[i] = (int16_t)0xEEEE;
    }
    flush(AT(FB_OFF), 640u * ROWS);
    flush(AT(ZB_OFF), 640u * ROWS);

    // The palette: random
    for (uint32_t i = 0; i < 256u; i++) pal[i] = (i * 0x9E3779B9u ^ (i << 7)) & 0xFFFFFFu;
    SPAN[24] = 0;
    for (uint32_t i = 0; i < 256u; i++) SPAN[25] = pal[i];
    // The lightmaps into SDRAM
    uint32_t nsurf0 = sizeof surf / sizeof surf[0];
    for (uint32_t k = 0; k < nsurf0; k++) {
        uint8_t *m = (uint8_t *)AT(LM_OFF + 512u * k);
        for (uint32_t q = 0; q < 18u * 18u; q++) m[q] = lmap[k][q];
        clean(AT(LM_OFF + 512u * k), 18u * 18u);
    }

    SPAN[16] = FB_OFF;
    SPAN[17] = 320;
    SPAN[18] = ZB_OFF;
    SPAN[19] = 320;
    uint32_t total_errors = 0;
    sc_tables();
  for (zmode = 0; zmode < 2; zmode++) {
    if (zmode) {
        // the frame as before; the z buffer a pattern (some pass, some not)
        for (uint32_t i = 0; i < 320u * ROWS; i++) {
            fb[i] = rfb[i] = 0xEEEE;
            zb[i] = rzb[i] = (int16_t)((i * 2654435761u >> 12) & 0x7FFFu);
        }
        flush(AT(FB_OFF), 640u * ROWS);
        flush(AT(ZB_OFF), 640u * ROWS);
        SPAN[26] = 3;
        SPAN[18] = ZB_OFF;   // (empties the z cache)
    }
    uint32_t nsurf = sizeof surf / sizeof surf[0], nspan = sizeof span / sizeof span[0];
    uint32_t j = 0;
    for (uint32_t k = 0; k < nsurf; k++) {
        const int32_t *r = surf[k];
        const uint8_t *L = lit[k];
        if (L[0]) {
            SPAN[0] = LIT_B | 1u << 27 | (uint32_t)L[7] << 22 | (uint32_t)L[6] << 17 | (LM_OFF + 512u * k) >> 6;
            SPAN[0] = LIT_A | (uint32_t)TILED(L) << 29 | (uint32_t)L[5] << 26 | (uint32_t)L[2] << 22 |
                      (uint32_t)L[1] << 18 | (uint32_t)L[4] << 9 | L[3];
        } else {
            SPAN[0] = LIT_B;
        }
        SPAN[1] = TEX_OFF;
        SPAN[2] = (uint32_t)r[0] | (uint32_t)r[10] << 12 | (uint32_t)r[11] << 18;
        SPAN[3] = r[1];  SPAN[4] = r[2];  SPAN[5] = r[3];
        SPAN[6] = r[4];  SPAN[7] = r[5];  SPAN[8] = r[6];
        SPAN[9] = r[7];  SPAN[10] = r[8]; SPAN[11] = r[9];
        SPAN[12] = r[12]; SPAN[13] = r[13]; SPAN[14] = r[14]; SPAN[15] = r[15];
        for (; j < nspan && (uint32_t)span[j][0] == k; j++)
            SPAN[0] = (uint32_t)span[j][3] << 19 | (uint32_t)span[j][2] << 10 | (uint32_t)span[j][1];
    }
    while (SPAN_STATUS & 0x80000000u) {
    }
    inval(AT(FB_OFF), 640u * ROWS);
    inval(AT(ZB_OFF), 640u * ROWS);

    // The reference, in the same order
    uint32_t pixels = 0;
    j = 0;
    for (uint32_t k = 0; k < nsurf; k++) {
        const int32_t *r = surf[k];
        const uint8_t *L = lit[k];
        sc_regs_t g = {r[0], r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9],
                       r[10], r[11], r[12], r[13], r[14], r[15],
                       L[1], L[2], L[3], L[4], L[5], L[6], TILED(L)};
        ref_lm = lmap[k];
        for (; j < nspan && (uint32_t)span[j][0] == k; j++) {
            ref_fb = rfb + span[j][2] * 320 + span[j][1];
            ref_zb = rzb + span[j][2] * 320 + span[j][1];
            if (L[0]) sc_span_lit(&g, span[j][1], span[j][2], span[j][3]);
            else sc_span(&g, span[j][1], span[j][2], span[j][3]);
            pixels += (uint32_t)span[j][3];
        }
    }
    uint32_t errors = 0;
    for (uint32_t i = 0; i < 320u * ROWS; i++) {
        if (fb[i] != rfb[i] || zb[i] != rzb[i]) {
            if (errors < 8) {
                puts_("diff at ");
                puthex(i);
                puts_(": ");
                puthex(fb[i]);
                putc_('/');
                puthex(rfb[i]);
                putc_(' ');
                puthex((uint16_t)zb[i]);
                putc_('/');
                puthex((uint16_t)rzb[i]);
                putc_('\n');
            }
            errors++;
        }
    }
    puts_(zmode ? "zspan pixels " : "span pixels ");
    puthex(pixels);
    puts_(" errors ");
    puthex(errors);
    puts_(" engine: pixels ");
    puthex(SPAN[21]);
    puts_(" misses ");
    puthex(SPAN[22]);
    puts_(" cycles ");
    puthex(SPAN[23]);
    putc_('\n');
    puts_(zmode ? (errors ? "zspan FAIL\n" : "zspan PASS\n") : (errors ? "span FAIL\n" : "span PASS\n"));
    total_errors += errors;
  }
    SPAN[26] = 0;
    puts_("done\n");
    for (;;) {
    }
}
