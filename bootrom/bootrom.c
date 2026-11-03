// m20 boot ROM (4 KB of block RAM at 0x000000, rtl/bootrom.v): finds the
// SDRAM's working clock phase, then copies the firmware from the SPI flash
// into SDRAM and jumps to it.
//
// 1. The SDRAM sweep. The SDRAM's clock is pll_main's phase-shifted
//    output, and the controller captures read data a set number of
//    cycles after each command; both are set through SDRAM_CFG. For each
//    read capture delay and each of the 16 phases, the SDRAM is
//    re-initialized and a 7 KB pattern is written, flushed from the data
//    cache, and read back. The middle of the longest passing run of phases
//    is kept. The map goes out on the UART, one row per extra capture
//    delay:
//      sdram: read +0  ...#####........   (phase 0 on the left; # pass,
//                                          a < 16 words wrong, b < 256)
//    With no passing setting, it also prints what a few words read back
//    as, at phase 8 and each capture delay.
// 2. The firmware: the image's header at M20_FW_FLASH in the SPI flash
//    (m20_image.h) says how much to copy, where, and where to start; the
//    copy is checked against its sum, written back from the data cache,
//    and run.
//
// Everything lives in registers and on the stack, which sits in SDRAM at
// 0x801C00 - 0x801FFF: cache sets 112-127, which the test pattern
// (0x800000 - 0x801BFF, sets 0-111) never evicts it from, so it stays in
// the data cache while the phase is wrong. No .data or .bss (link.ld).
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
#define SDRAM_READY  (1u << 16)

#define TEST_BASE    0x800000u
#ifdef SIM
#define TEST_WORDS   64u              // simulation: 4 lines, to be quick
#define READS        2u
#else
#define TEST_WORDS   (0x1C00u / 4u)
#define READS        4u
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

// Sets the phase and capture delay and re-runs the SDRAM's init sequence.
// read is the extra read capture delay in cycles (SDRAM_CFG bits 5:4).
static void sdram_config(uint32_t phase, uint32_t read) {
    SDRAM_CFG = phase | (read << 4) | SDRAM_REINIT;
    wait_cycles(400);   // the controller finishes a transfer, starts the init
    while (!(SDRAM_CFG & SDRAM_READY)) {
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

// The longest run of set bits in a 16-bit circular mask: its length, and
// its middle in *mid.
static uint32_t longest_run(uint32_t mask, uint32_t *mid) {
    uint32_t best = 0;
    if (mask == 0xFFFFu) {
        *mid = 8;
        return 16;
    }
    for (uint32_t start = 0; start < 16u; start++) {
        if (!(mask >> start & 1u) || (mask >> ((start + 15u) & 15u) & 1u)) continue;
        uint32_t n = 0;
        while (n < 16u && (mask >> ((start + n) & 15u) & 1u)) n++;
        if (n > best) {
            best = n;
            *mid = (start + n / 2u) & 15u;
        }
    }
    return best;
}

static void sdram_sweep(void) {
    uint32_t best_len = 0, best_phase = 8, best_read = 0;
    for (uint32_t read = 0; read < READS; read++) {
        uint32_t mask = 0;
        char map[16];
        for (uint32_t phase = 0; phase < 16u; phase++) {
            sdram_config(phase, read);
            uint32_t seed = 0x1234567u + 0x9E3779B9u * (phase + 16u * read);
            uint32_t e = sdram_test(seed) + sdram_test(~seed);
            if (e == 0) mask |= 1u << phase;
            // # all good; a fewer than 16 words wrong, b fewer than 256, . more
            map[phase] = e == 0 ? '#' : e < 16u ? 'a' : e < 256u ? 'b' : '.';
        }
        puts_("sdram: read +");
        putdec(read);
        puts_("  ");
        for (uint32_t phase = 0; phase < 16u; phase++) putc_((uint8_t)map[phase]);
        uint32_t mid = 0, len = longest_run(mask, &mid);
        if (len > best_len) {
            best_len = len;
            best_phase = mid;
            best_read = read;
        }
        putc_('\n');
    }
    if (best_len == 0) {
        // What comes back: 8 words (0xA5000000 + i * 0x010101) at phase 8
        // with each capture delay.
        volatile uint32_t *p = (volatile uint32_t *)TEST_BASE;
        for (uint32_t read = 0; read < READS; read++) {
            sdram_config(8, read);
            for (uint32_t i = 0; i < 16u; i++) p[i] = 0xA5000000u + i * 0x010101u;
            asm volatile("cbo.flush (%0)" :: "r"(TEST_BASE) : "memory");
            puts_("sdram: phase 8 read +");
            putdec(read);
            puts_(":");
            for (uint32_t i = 0; i < 8u; i++) {
                putc_(' ');
                puthex(p[i], 8);
            }
            putc_('\n');
            asm volatile("cbo.inval (%0)" :: "r"(TEST_BASE) : "memory");
        }
        sdram_config(8, 0);
        puts_("sdram: no working setting, trying phase 8 anyway\n");
        return;
    }
    sdram_config(best_phase, best_read);
    puts_("sdram: phase ");
    putdec(best_phase);
    puts_(" (");
    putdec(best_phase * 225u / 10u);
    puts_(" deg), read +");
    putdec(best_read);
    puts_(", ");
    putdec(best_len);
    puts_("/16 phases pass\n");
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
