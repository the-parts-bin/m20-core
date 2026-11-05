// Partial stores while a writeback uses the data bank's read port, for
// sim/tb_soc.v (FW=fw_ww sim/run_soc.sh). cbo.zero evicts a dirty line and
// the CPU goes on; halfword stores right after it hit other lines, in both
// ways. With --lsu-l1-word-writes a store merges with the word
// it read, so a read lost to the writeback shows as a wrong other half.
#include <stdint.h>
#include "m9b_map.h"

#define UART_DATA   (((volatile uint32_t *)M9B_UART)[0])
#define UART_STATUS (((volatile uint32_t *)M9B_UART)[1])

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

static void __attribute__((interrupt("machine"), aligned(4))) trap(void) {
    uint32_t c, e, v;
    asm volatile("csrr %0, mcause" : "=r"(c));
    asm volatile("csrr %0, mepc" : "=r"(e));
    asm volatile("csrr %0, mtval" : "=r"(v));
    puts_("TRAP cause ");
    puthex(c);
    puts_(" pc ");
    puthex(e);
    puts_(" val ");
    puthex(v);
    puts_("\nww FAIL\ndone\n");
    for (;;) {
    }
}

#define WAY_WORDS (8192u / 4u)     // lines this far apart share a set
static volatile uint32_t buf[3 * WAY_WORDS] __attribute__((aligned(8192)));

#define CLEAN(p) asm volatile("cbo.clean (%0)" :: "r"(p) : "memory")

int main(void) {
    asm volatile("csrw mtvec, %0" :: "r"(trap));
    // Video DMA, as in the game: with SDRAM busy, a writeback's reads are held
    // up, past the pipeline's restart after the cache operation.
    for (uint32_t y = 0; y < 480u; y++) ((volatile uint32_t *)M9B_VRAM)[640u + y] = (1u << 22) | 0x186u;
    ((volatile uint32_t *)M9B_CTRL)[0] = 1u;
    puts_("ww test\n");
    volatile uint32_t *d0 = &buf[16 * 16], *d1 = d0 + WAY_WORDS;     // set 16: being cleaned
    volatile uint32_t *h0 = &buf[40 * 16], *h1 = h0 + WAY_WORDS;     // set 40: both ways
    uint32_t bad = 0, told = 0, n = 0;
    for (uint32_t round = 0; round < 24u; round++) {
        for (uint32_t delay = 0; delay < 8u; delay++) {
            for (uint32_t i = 0; i < 16u; i++) {
                d0[i] = 0xD0000000u + i;
                d1[i] = 0xD1000000u + i;
                h0[i] = 0xA0000000u + i * 0x10001u;
                h1[i] = 0xB0000000u + i * 0x10001u;
            }
            // (cbo.zero doesn't wait, unlike a miss: it evicts a dirty line, and the
            // writeback runs while the CPU goes on. memset and memcpy use it.)
            if (round & 1)
                asm volatile(".insn i 0x0F, 2, x0, %0, 4" :: "r"(d0 + 2 * WAY_WORDS) : "memory");
            else {
                CLEAN(d0);
                CLEAN(d1);
            }
            for (uint32_t k = 0; k < delay; k++) asm volatile("nop");
            for (uint32_t i = 0; i < 16u; i++) {
                ((volatile uint16_t *)&h0[i])[0] = (uint16_t)(0x1000u + i);
                ((volatile uint16_t *)&h1[i])[1] = (uint16_t)(0x2000u + i);
            }
            for (uint32_t i = 0; i < 16u; i++) {
                uint32_t w0 = (0xA0000000u + i * 0x10001u) & 0xFFFF0000u, w1 = (0xB0000000u + i * 0x10001u) & 0xFFFFu;
                w0 |= 0x1000u + i;
                w1 |= (0x2000u + i) << 16;
                if (h0[i] != w0 || h1[i] != w1) {
                    bad++;
                    if (told++ < 6) {
                        puts_("bad word ");
                        puthex(i);
                        puts_(": ");
                        puthex(h0[i]);
                        putc_(' ');
                        puthex(h1[i]);
                        puts_(" delay ");
                        puthex(delay);
                        putc_('\n');
                    }
                }
                n++;
            }
        }
    }
    puts_("ww words ");
    puthex(n);
    puts_(" bad ");
    puthex(bad);
    puts_(bad ? "\nww FAIL\ndone\n" : "\nww PASS\ndone\n");
    for (;;) {
    }
}
