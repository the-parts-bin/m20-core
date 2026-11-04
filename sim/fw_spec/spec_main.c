// Do faults on wrong-path instructions reach the trap handler? For
// sim/tb_soc.v (sim/run_soc.sh fw_spec): a branch is trained taken, past a
// load through a0; then, with a0 a bad address (the I/O region, like the
// crash in Quake's R_LeadingEdge) and the condition coming late from a cache
// miss, the branch falls through, while the predictor sends the loads and
// the store down the wrong path. A trap means a wrong-path fault escaped.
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
    puts_("\nspec FAIL\ndone\n");
    for (;;) {
    }
}

static volatile uint32_t good[16] __attribute__((aligned(64)));
static volatile uint32_t cond[256 * 16] __attribute__((aligned(64)));   // one per line

// The branch on c[0]: taken (nonzero) goes to the loads through p.
__attribute__((noinline)) static uint32_t step(volatile uint32_t *c, const volatile uint32_t *p) {
    uint32_t r, t;
    asm volatile(
        "lw   %1, 0(%2)\n"          // the condition: a cache miss
        "li   %0, 0\n"
        "bnez %1, 1f\n"
        "j    2f\n"
        "1:\n"
        "flw  fa4, 44(%3)\n"        // as R_LeadingEdge
        "lw   %0, 12(%3)\n"
        "sh   %0, 62(%3)\n"
        "2:\n"
        : "=&r"(r), "=&r"(t) : "r"(c), "r"(p) : "fa4", "memory");
    return r;
}

int main(void) {
    asm volatile("csrw mtvec, %0" :: "r"(trap));
    asm volatile("csrs mstatus, %0" :: "r"(3u << 13));
    puts_("spec test\n");
    uint32_t n = 0;
    for (uint32_t round = 0; round < 64u; round++) {
        for (uint32_t i = 0; i < 16u; i++) {
            cond[i * 16u] = 1;
            n += step(&cond[i * 16u], good);
        }
        cond[255u * 16u] = 0;
        asm volatile("cbo.flush (%0)" :: "r"(&cond[255u * 16u]) : "memory");
        n += step(&cond[255u * 16u], (const volatile uint32_t *)0x7A8E1Cu);
    }
    puts_("no trap ");
    puthex(n);
    puts_("\nspec PASS\ndone\n");
    for (;;) {
    }
}
