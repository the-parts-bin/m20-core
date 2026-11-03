// Span engine test for sim/tb_soc.v (sim/run_soc.sh fw_span): surfaces and
// spans from sim/spantest/gen.c (spans.h) drawn by the engine
// (rtl/span_engine.v) into a frame and z buffer in SDRAM, compared with
// the same drawn by the reference arithmetic (firmware/span_core.h) on the
// CPU. The cache handling is the driver's: the texture cleaned before the
// engine reads it, the buffers flushed before and invalidated after.
#include <stdint.h>
#include "m9b_map.h"

static uint8_t *ref_fb;
static int16_t *ref_zb;
static const uint8_t *tex;
#define SC_PIXEL(i, tex_off, z16) do { ref_fb[i] = tex[tex_off]; ref_zb[i] = (z16); } while (0)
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
    uint8_t *fb = (uint8_t *)AT(FB_OFF), *rfb = (uint8_t *)AT(RFB_OFF);
    int16_t *zb = (int16_t *)AT(ZB_OFF), *rzb = (int16_t *)AT(RZB_OFF);
    for (uint32_t i = 0; i < 320u * ROWS; i++) {
        fb[i] = rfb[i] = 0xEE;
        zb[i] = rzb[i] = (int16_t)0xEEEE;
    }
    flush(AT(FB_OFF), 320u * ROWS);
    flush(AT(ZB_OFF), 640u * ROWS);

    SPAN[16] = FB_OFF;
    SPAN[17] = 320;
    SPAN[18] = ZB_OFF;
    SPAN[19] = 320;
    uint32_t nsurf = sizeof surf / sizeof surf[0], nspan = sizeof span / sizeof span[0];
    uint32_t j = 0;
    for (uint32_t k = 0; k < nsurf; k++) {
        const int32_t *r = surf[k];
        SPAN[1] = TEX_OFF;
        SPAN[2] = (uint32_t)r[0] | (uint32_t)r[10] << 12 | (uint32_t)r[11] << 18;
        SPAN[3] = r[1];  SPAN[4] = r[2];  SPAN[5] = r[3];
        SPAN[6] = r[4];  SPAN[7] = r[5];  SPAN[8] = r[6];
        SPAN[9] = r[7];  SPAN[10] = r[8]; SPAN[11] = r[9];
        SPAN[12] = r[12]; SPAN[13] = r[13]; SPAN[14] = r[14]; SPAN[15] = r[15];
        for (; j < nspan && (uint32_t)span[j][0] == k; j++)
            SPAN[0] = (uint32_t)span[j][3] << 17 | (uint32_t)span[j][2] << 9 | (uint32_t)span[j][1];
    }
    while (SPAN_STATUS & 0x80000000u) {
    }
    inval(AT(FB_OFF), 320u * ROWS);
    inval(AT(ZB_OFF), 640u * ROWS);

    // The reference, in the same order
    sc_tables();
    uint32_t pixels = 0;
    j = 0;
    for (uint32_t k = 0; k < nsurf; k++) {
        const int32_t *r = surf[k];
        sc_regs_t g = {r[0], r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9],
                       r[10], r[11], r[12], r[13], r[14], r[15]};
        for (; j < nspan && (uint32_t)span[j][0] == k; j++) {
            ref_fb = rfb + span[j][2] * 320 + span[j][1];
            ref_zb = rzb + span[j][2] * 320 + span[j][1];
            sc_span(&g, span[j][1], span[j][2], span[j][3]);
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
    puts_("span pixels ");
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
    puts_(errors ? "span FAIL\n" : "span PASS\n");
    puts_("done\n");
    for (;;) {
    }
}
