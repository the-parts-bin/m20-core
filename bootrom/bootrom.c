// m20 boot ROM (4 KB of block RAM at 0x000000, rtl/bootrom.v): finds the
// SDRAM's read capture delay, then copies the firmware from the SPI flash
// into SDRAM and jumps to it.
//
// 1. The SDRAM sweep. The SDRAM's clock is the controller's, and its CAS
//    latency is fixed (2, the mode register), but the round trip (the
//    clock out to the SDRAM, its access time, the data back in) is close
//    to a cycle and isn't timed, so where to sample the read data is found
//    here: at each of the eight capture points (SDRAM_CFG: the rising edge
//    0..3 cycles after the earliest, or the falling edge after it), and at
//    every fourth step of the IODELAYs' range (about 18 ps a step: the
//    data later, so the sample earlier in it), a 7 KB pattern is written,
//    flushed from the data cache, and read back; the middle of the longest
//    passing run is kept. When that run is a whole point (the eye is wider
//    than the IODELAY's range), its middle says nothing, so the eye's centre
//    comes from the neighbours instead: the data changes between d1 (where
//    the point half a cycle earlier stops passing) and d2 (where the one
//    half a cycle later starts) after each edge, so the eye sampled half way
//    is centred at delay (d1 + d2) / 2, whatever the period or step size.
//    The map goes out on the UART, a line per point:
//      sdram: +1.0 .........#######################   (# pass, a < 16
//                                          words wrong, b < 256)
//      sdram: read +1.0, delay 76 (window 92 steps)
// 2. The firmware: the image's header at M20_FW_FLASH in the SPI flash
//    (m20_image.h) says how much to copy, where, and where to start; the
//    copy is checked against its sum, written back from the data cache,
//    and run.
//
// Everything lives in registers and on the stack, which sits in SDRAM at
// 0x801C00 - 0x801FFF: cache sets 112-127, which the test pattern
// (0x800000 - 0x801BFF, sets 0-111) never evicts it from, so it stays in
// the data cache while the latency is wrong. No .data or .bss (link.ld).
#include <stdint.h>
#include "m9b_map.h"
#include "m20_image.h"
#include "clock.h"

#define UART_DATA    (*(volatile uint32_t *)M9B_UART)
#define UART_STATUS  (*(volatile uint32_t *)(M9B_UART + 0x4u))
#define CLOCK_CNT    (*(volatile uint32_t *)(M9B_TIMING + 0xCu))
#define SPI_DATA     (*(volatile uint32_t *)M9B_SPI)
#define SPI_CTRL     (*(volatile uint32_t *)(M9B_SPI + 0x4u))
#define SPI_DIV      (*(volatile uint32_t *)(M9B_SPI + 0x8u))
#define SPI_STREAM   (*(volatile uint32_t *)(M9B_SPI + 0xCu))
#define SPI_LAST     (*(volatile uint32_t *)(M9B_SPI + 0x1Cu))
#define SPI_CS_FLASH (1u << 0)
#define SPI_FLASH_OE (1u << 4)
#define SPI_BUSY     (1u << 8)
#define SDRAM_CFG    (*(volatile uint32_t *)M9B_SDRAM)
#define SDRAM_REINIT (1u << 8)
#define SDRAM_FALL   (1u << 6)
#define DELAY_DYNAMIC (1u << 16)
#define DELAY_STEP   (1u << 18)   // (a falling edge of it: one step up)
#define SDRAM_READY  (1u << 16)

#define TEST_BASE    0x800000u
#ifdef SIM
#define TEST_WORDS   64u              // simulation: 4 lines, to be quick
#define POINTS       4u
#define COLS         2u
#else
#define TEST_WORDS   (0x1C00u / 4u)
#define POINTS       8u               // rising and falling edges, 0..3 cycles extra
#define COLS         32u              // IODELAY steps 0, 4, .. 124
#endif

static void putc_(uint32_t c) {
    while (UART_STATUS & 1u) {
    }
    UART_DATA = c;
}

static void puts_(const char *s) {
    while (*s) putc_((uint8_t)*s++);
}

static void puthex(uint32_t v, int digits) {
    while (digits--) putc_("0123456789abcdef"[(v >> (4 * digits)) & 15u]);
}

static void putdec(uint32_t v) {
    char b[10];
    int n = 0;
    do { b[n++] = (char)('0' + v % 10u); v /= 10u; } while (v);
    while (n) putc_((uint8_t)b[--n]);
}

static void wait_cycles(uint32_t n) {
    uint32_t t0 = CLOCK_CNT;
    while (CLOCK_CNT - t0 < n) {
    }
}

// Sets the capture point (point >> 1: cycles extra, SDRAM_CFG bits 5:4;
// point & 1: the falling edge after it) with the IODELAYs at 0, and re-runs
// the SDRAM's init sequence. Returns the SDRAM_CFG bits it set.
static uint32_t sdram_config(uint32_t point) {
    uint32_t cfg = (point >> 1) << 4 | (point & 1u ? SDRAM_FALL : 0u);
    SDRAM_CFG = cfg | SDRAM_REINIT;
    wait_cycles(400);   // the controller finishes a transfer, starts the init
    while (!(SDRAM_CFG & SDRAM_READY)) {
    }
    SDRAM_CFG = cfg | DELAY_DYNAMIC;   // (dynamic, from 0)
    return cfg | DELAY_DYNAMIC;
}

// The IODELAYs n steps up
static void delay_steps(uint32_t cfg, uint32_t n) {
    while (n--) {
        SDRAM_CFG = cfg | DELAY_STEP;
        SDRAM_CFG = cfg;
    }
}

static uint32_t xorshift(uint32_t x) {
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return x;
}

// Writes the pattern, pushes it out of the data cache, reads it back.
static uint32_t sdram_test(uint32_t seed) {
    volatile uint32_t *p = (volatile uint32_t *)TEST_BASE;
    uint32_t x = seed;
    for (uint32_t i = 0; i < TEST_WORDS; i++) {
        x = xorshift(x);
        p[i] = x ^ i;
    }
    for (uint32_t a = TEST_BASE; a < TEST_BASE + 4u * TEST_WORDS; a += 64u)
        asm volatile("cbo.flush (%0)" :: "r"(a) : "memory");
    uint32_t errors = 0;
    x = seed;
    for (uint32_t i = 0; i < TEST_WORDS; i++) {
        x = xorshift(x);
        if (p[i] != (x ^ i)) errors++;
    }
    for (uint32_t a = TEST_BASE; a < TEST_BASE + 4u * TEST_WORDS; a += 64u)
        asm volatile("cbo.inval (%0)" :: "r"(a) : "memory");
    return errors;
}

static void sdram_sweep(void) {
    uint32_t best_p = 2, best_c = 0, best_n = 0;   // (none passing: the old default, +1.0)
    uint8_t lead[POINTS], trail[POINTS];   // passing columns from the first; the last run's start
    for (uint32_t p = 0; p < POINTS; p++) {
        uint32_t cfg = sdram_config(p);
        char map[COLS];
        uint32_t run = 0;
        lead[p] = 0;
        for (uint32_t c = 0; c < COLS; c++) {
            if (c) delay_steps(cfg, 4);
            uint32_t seed = 0x1234567u + 0x9E3779B9u * (p * COLS + c);
            uint32_t e = sdram_test(seed) + sdram_test(~seed);
            // # all good; a fewer than 16 words wrong, b fewer than 256, . more
            map[c] = e == 0 ? '#' : e < 16u ? 'a' : e < 256u ? 'b' : '.';
            run = e == 0 ? run + 1 : 0;
            if (run == c + 1u) lead[p] = (uint8_t)run;
            if (run > best_n) {
                best_n = run;
                best_p = p;
                best_c = c + 1 - run;
            }
        }
        trail[p] = (uint8_t)(COLS - run);
        puts_("sdram: +");
        putdec(p >> 1);
        puts_(p & 1u ? ".5 " : ".0 ");
        for (uint32_t c = 0; c < COLS; c++) putc_((uint8_t)map[c]);
        putc_('\n');
    }
    uint32_t mid = 4u * (best_c + best_n / 2u);   // (steps)
    // A whole point passing: centred between its neighbours' edges, each
    // half way between a passing and a failing column (steps 4 * k - 2).
    if (best_n == COLS && best_p > 0 && best_p + 1u < POINTS) {
        uint32_t a = lead[best_p - 1u], b = trail[best_p + 1u];
        if (a > 0 && a < COLS && b > 0 && b < COLS) mid = (4u * a - 2u + 4u * b - 2u) / 2u;
    }
    uint32_t cfg = sdram_config(best_p);
    delay_steps(cfg, mid);
    if (!best_n) puts_("sdram: no working read capture, trying anyway\n");
    puts_("sdram: read +");
    putdec(best_p >> 1);
    puts_(best_p & 1u ? ".5, delay " : ".0, delay ");
    putdec(mid);
    puts_(" (window ");
    putdec(4u * best_n);
    puts_(" steps)\n");
}

static uint32_t spi_xfer(uint32_t b) {
    SPI_DATA = b;
    while (SPI_CTRL & SPI_BUSY) {
    }
    return SPI_DATA & 0xFFu;
}

// Never returns: starts the firmware, or waits for a reset (the button, or
// the UART's reset string, which tools/run.py sends).
static void load_firmware(void) {
    SPI_DIV = 0;   // CLOCK_HZ / 2: 27 MHz
    SPI_CTRL = SPI_FLASH_OE | SPI_CS_FLASH;
    spi_xfer(0x9Fu);
    uint32_t id = spi_xfer(0) << 16;
    id |= spi_xfer(0) << 8;
    id |= spi_xfer(0);
    SPI_CTRL = SPI_FLASH_OE;
    puts_("flash: JEDEC id ");
    puthex(id, 6);
    putc_('\n');

    uint32_t t0 = CLOCK_CNT;
    SPI_CTRL = SPI_FLASH_OE | SPI_CS_FLASH;
    spi_xfer(0x03u);   // read
    spi_xfer(M20_FW_FLASH >> 16);
    spi_xfer((M20_FW_FLASH >> 8) & 0xFFu);
    spi_xfer(M20_FW_FLASH & 0xFFu);
    SPI_STREAM = 0;
    m20_fw_header_t h;
    uint32_t *hw = (uint32_t *)&h;
    for (uint32_t i = 0; i < sizeof h / 4u; i++) hw[i] = SPI_STREAM;
    int ok = h.magic == M20_FW_MAGIC && h.size <= M20_FW_MAX && !(h.size & 3u) &&
             h.load >= M9B_PSRAM_BASE && h.load + h.size <= M9B_PSRAM_BASE + M9B_PSRAM_SIZE &&
             !(h.load & 63u) && h.entry >= h.load && h.entry < h.load + h.size;
    uint32_t sum = 0;
    if (ok) {
        uint32_t *dst = (uint32_t *)h.load;
        uint32_t n = h.size / 4u;
        for (uint32_t i = 0; i < n; i++) {
            uint32_t w = i + 1u < n ? SPI_STREAM : SPI_LAST;
            dst[i] = w;
            sum += w;
        }
    } else {
        (void)SPI_LAST;
    }
    SPI_CTRL = SPI_FLASH_OE;   // CS high
    SPI_CTRL = 0;              // release the MSPI pins
    if (!ok) {
        puts_("firmware: no valid image at flash 0x");
        puthex(M20_FW_FLASH, 6);
        puts_(" (magic ");
        puthex(h.magic, 8);
        puts_(")\n");
        for (;;) {
        }
    }
    uint32_t ms = (CLOCK_CNT - t0) / CLOCK_PER_MS;
    puts_("firmware: ");
    putdec(h.size);
    puts_(" bytes to 0x");
    puthex(h.load, 6);
    puts_(" in ");
    putdec(ms);
    puts_(" ms, ");
    if (sum != h.sum) {
        puts_("checksum FAIL (");
        puthex(sum, 8);
        puts_(" vs ");
        puthex(h.sum, 8);
        puts_(")\n");
        for (;;) {
        }
    }
    puts_("checksum ok\n\n");
    for (uint32_t a = h.load; a < h.load + h.size; a += 64u)
        asm volatile("cbo.clean (%0)" :: "r"(a) : "memory");
    asm volatile("fence\n\tfence.i" ::: "memory");
    ((void (*)(void))h.entry)();
    for (;;) {
    }
}

int main(void) {
    puts_("\nm20 boot ROM\n");
    while (!(SDRAM_CFG & SDRAM_READY)) {
    }
    sdram_sweep();
    load_firmware();
    return 0;
}
