// Soak test for what a cached CPU sees of the SDRAM, on the board, with the
// video scanning a 16 bpp screen as Quake's does:
//   fetch  a 1 MB block of generated addi instructions, run over and over:
//          far bigger than the 8 KB instruction cache, so every line is a
//          refill, and a wrong word gives a wrong sum or a trap
//   data   1 MB written, flushed from the data cache, read back
//   mixed  the same size of code, but each 64-byte line also loads from a
//          table and stores the running sum, at strides that miss the data
//          cache: instruction refills, data refills and write-backs at once
// Each SDRAM phase around the boot ROM's choice gets STEP_S seconds (the
// mixed test, -DMIXED: only the boot phase). A line every 10 s; a trap prints
// what it can and stops.
#include <stdint.h>
#include "m9b_map.h"
#include "clock.h"

#define UART_DATA   (((volatile uint32_t *)M9B_UART)[0])
#define UART_STATUS (((volatile uint32_t *)M9B_UART)[1])
#define CLOCK_CNT   (*(volatile uint32_t *)(M9B_TIMING + 0xCu))
#define SDRAM_CFG   (*(volatile uint32_t *)M9B_SDRAM)
#define VRAM_TABLE  ((volatile uint32_t *)M9B_VRAM + 640)
#define VIDEO_CTRL  (*(volatile uint32_t *)M9B_CTRL)
#define VIDEO_HWIN  (*(volatile uint32_t *)(M9B_CTRL + 0x18u))
#define HZ          CLOCK_HZ
#define STEP_S      60u

#define CODE  0xA00000u
#define CODE_N (1u << 18)       // instructions: 1 MB
#define DATA  0xC00000u
#define DATA_N (1u << 18)       // words: 1 MB
#define FB    0xF00000u
#define TABLE   0xB00000u        // read by the mixed code: stride 68 bytes
#define SCRATCH 0xC40000u        // written by it: stride 132 bytes
#define LINES   (CODE_N / 16u)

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
static void putdec(uint32_t v) {
    char b[11];
    int i = 0;
    do b[i++] = (char)('0' + v % 10u); while (v /= 10u);
    while (i) putc_(b[--i]);
}

static void __attribute__((interrupt("machine"), aligned(4))) trap(void) {
    uint32_t cause, epc, val;
    asm volatile("csrr %0, mcause" : "=r"(cause));
    asm volatile("csrr %0, mepc" : "=r"(epc));
    asm volatile("csrr %0, mtval" : "=r"(val));
    puts_("TRAP cause ");
    puthex(cause);
    puts_(" pc ");
    puthex(epc);
    puts_(" val ");
    puthex(val);
    puts_(" mem ");
    puthex(*(volatile uint32_t *)epc);
    putc_('\n');
    for (;;) {
    }
}

static uint32_t imm_at(uint32_t i) {
    return (i * 2654435761u >> 12) & 0x7FFu;
}

uint32_t rnd(uint32_t i, uint32_t seed) {
    uint32_t x = (i + seed) * 2654435761u;
    return x ^ x >> 15;
}

static uint32_t fetch_want;
uint32_t rnd(uint32_t i, uint32_t seed);

static void make_code(void) {
    volatile uint32_t *c = (volatile uint32_t *)CODE;
    fetch_want = 0;
    for (uint32_t i = 0; i < CODE_N - 1u; i++) {
        uint32_t k = imm_at(i);
        c[i] = k << 20 | 10u << 15 | 10u << 7 | 0x13u;   // addi a0, a0, k
        fetch_want += k;
    }
    c[CODE_N - 1u] = 0x00008067u;                         // ret
    for (uint32_t a = CODE; a < CODE + 4u * CODE_N; a += 64u)
        asm volatile("cbo.flush (%0)" :: "r"(a) : "memory");
    asm volatile("fence.i" ::: "memory");
}

static uint32_t fetch_errs, data_errs, passes, shown;

#ifdef MIXED
static uint32_t mixed_want;
static uint32_t sums[LINES];

static uint32_t i_addi(uint32_t rd, uint32_t rs, uint32_t k) { return k << 20 | rs << 15 | rd << 7 | 0x13u; }

// Registers: a0 the sum, s1 (9) the table, s2 (18) the scratch, t0 (5)
static void make_mixed(void) {
    volatile uint32_t *c = (volatile uint32_t *)CODE;
    volatile uint32_t *t = (volatile uint32_t *)TABLE;
    for (uint32_t i = 0; i < LINES * 17u + 64u; i++) t[i] = rnd(i, 77u);
    uint32_t sum = 0, n = 0;
    for (uint32_t l = 0; l < LINES; l++) {
        c[n++] = 9u << 15 | 2u << 12 | 5u << 7 | 0x03u;                        // lw t0, 0(s1)
        c[n++] = 5u << 20 | 10u << 15 | 10u << 7 | 0x33u;                      // add a0, a0, t0
        c[n++] = 10u << 20 | 18u << 15 | 2u << 12 | 0x23u;                     // sw a0, 0(s2)
        c[n++] = i_addi(9, 9, 68u);
        c[n++] = i_addi(18, 18, 132u);
        sum += t[l * 17u];
        for (uint32_t k = 0; k < 11u; k++) {
            uint32_t v = imm_at(n);
            c[n++] = i_addi(10, 10, v);
            if (l + 1u < LINES || k < 10u) sum += v;
        }
        sums[l] = sum;
    }
    c[n - 1u] = 0x00008067u;                                                    // ret
    mixed_want = sum;
    for (uint32_t a = CODE; a < CODE + 4u * CODE_N; a += 64u)
        asm volatile("cbo.flush (%0)" :: "r"(a) : "memory");
    for (uint32_t a = TABLE; a < TABLE + 4u * (LINES * 17u + 64u); a += 64u)
        asm volatile("cbo.flush (%0)" :: "r"(a) : "memory");
    asm volatile("fence.i" ::: "memory");
}

// The sums stored are each line's sum so far, before its addis
static uint32_t stored_want(uint32_t l) {
    return (l ? sums[l - 1u] : 0u) + ((volatile uint32_t *)TABLE)[l * 17u];
}

static void mixed_pass(void) {
    register uint32_t a0 asm("a0") = 0;
    register uint32_t s1 asm("s1") = TABLE;
    register uint32_t s2 asm("s2") = SCRATCH;
    asm volatile("jalr ra, %3, 0" : "+r"(a0), "+r"(s1), "+r"(s2) : "r"(CODE)
                 : "ra", "t0", "memory");
    if (a0 != mixed_want) {
        fetch_errs++;
        if (shown < 40u) {
            shown++;
            puts_("mixed sum ");
            puthex(a0);
            puts_(" want ");
            puthex(mixed_want);
            putc_('\n');
        }
    }
    for (uint32_t a = SCRATCH; a < SCRATCH + 132u * LINES + 64u; a += 64u)
        asm volatile("cbo.flush (%0)" :: "r"(a) : "memory");
    for (uint32_t l = 0; l < LINES; l++) {
        uint32_t got = *(volatile uint32_t *)(SCRATCH + 132u * l), want = stored_want(l);
        if (got != want) {
            data_errs++;
            if (shown < 40u) {
                shown++;
                puts_("stored line ");
                putdec(l);
                puts_(" got ");
                puthex(got);
                puts_(" want ");
                puthex(want);
                putc_('\n');
            }
        }
    }
}
#endif

static void data_pass(uint32_t seed) {
    volatile uint32_t *d = (volatile uint32_t *)DATA;
    for (uint32_t i = 0; i < DATA_N; i++) d[i] = rnd(i, seed);
    for (uint32_t a = DATA; a < DATA + 4u * DATA_N; a += 64u)
        asm volatile("cbo.flush (%0)" :: "r"(a) : "memory");
    for (uint32_t i = 0; i < DATA_N; i++) {
        uint32_t got = d[i], want = rnd(i, seed);
        if (got != want) {
            data_errs++;
            if (shown < 40u) {
                shown++;
                puts_("data ");
                puthex(DATA + 4u * i);
                puts_(" got ");
                puthex(got);
                puts_(" want ");
                puthex(want);
                putc_('\n');
            }
        }
    }
}

// (The read capture is the boot ROM's, centred by its sweep: left as it is.)
static void set_phase(uint32_t cfg, uint32_t phase) {
    (void)cfg;
    (void)phase;
}

int main(void) {
    asm volatile("csrw mtvec, %0" :: "r"(trap));
    for (uint32_t i = 0; i < 320u * 240u; i++) ((volatile uint16_t *)FB)[i] = (uint16_t)(i * 37u);
    for (uint32_t a = FB; a < FB + 2u * 320u * 240u; a += 64u)
        asm volatile("cbo.clean (%0)" :: "r"(a) : "memory");
    for (uint32_t y = 0; y < 480u; y++) {
        uint32_t off = FB - M9B_PSRAM_BASE + (y / 2u) * 640u;
        VRAM_TABLE[y] = 1u << 22 | 1u << 28 | ((off & 255u) / 2u) << 15 | off >> 8;
    }
    VIDEO_HWIN = (40u + 640u) << 16 | 40u;
    VIDEO_CTRL = 1;
#ifdef MIXED
    make_mixed();
#else
    make_code();
#endif
    uint32_t cfg = SDRAM_CFG, base = cfg & 15u;
#ifdef MIXED
    static const int8_t steps[] = {0, 0, 0, 0, 0};
#else
    static const int8_t steps[] = {0, 0, 0};
#endif
    puts_("soak: boot phase ");
    putdec(base);
    puts_(" read +");
    putdec(cfg >> 4 & 3u);
    putc_('\n');
    for (uint32_t st = 0; st < sizeof steps; st++) {
        uint32_t phase = (base + (uint32_t)(int32_t)steps[st]) & 15u;
        set_phase(cfg, phase);
        fetch_errs = data_errs = passes = shown = 0;
        uint32_t t0 = CLOCK_CNT, tl = t0, seed = 1;
        for (;;) {
#ifdef MIXED
            mixed_pass();
#else
            register uint32_t a0 asm("a0") = 0;
            asm volatile("jalr ra, %1, 0" : "+r"(a0) : "r"(CODE)
                         : "ra", "memory");
            if (a0 != fetch_want) {
                fetch_errs++;
                if (shown < 40u) {
                    shown++;
                    puts_("fetch sum ");
                    puthex(a0);
                    puts_(" want ");
                    puthex(fetch_want);
                    putc_('\n');
                }
            }
            data_pass(seed++);
#endif
            passes++;
            uint32_t now = CLOCK_CNT;
            if (now - tl > 10u * HZ || now - t0 > STEP_S * HZ) {
                tl = now;
                puts_("phase ");
                putdec(phase);
                puts_(" passes ");
                putdec(passes);
                puts_(" fetch errors ");
                putdec(fetch_errs);
                puts_(" data errors ");
                putdec(data_errs);
                putc_('\n');
            }
            if (now - t0 > STEP_S * HZ) break;
        }
    }
    set_phase(cfg, base);
    puts_("soak done\n");
    for (;;) {
    }
}

asm(".section .text.start\n.global _start\n_start:\n li sp, 0x900000\n"
    " la t0, __bss_start\n la t1, __bss_end\n1: bgeu t0, t1, 2f\n sw zero, 0(t0)\n addi t0, t0, 4\n j 1b\n"
    "2: call main\n3: j 3b\n");
