// FPU check for sim/tb_soc.v (sim/run_soc.sh fw_fpu): single-precision
// operations on fixed inputs, each result printed as bits ("name result")
// for comparison with IEEE results computed on the host.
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
static void out(const char *name, uint32_t v) {
    puts_(name);
    putc_(' ');
    puthex(v);
    putc_('\n');
}

#define OP2(insn, a, b) ({ uint32_t r_; __asm__ volatile( \
    "fmv.w.x ft0, %1\n fmv.w.x ft1, %2\n " insn " ft2, ft0, ft1\n fmv.x.w %0, ft2" \
    : "=r"(r_) : "r"(a), "r"(b) : "ft0", "ft1", "ft2"); r_; })

int main(void) {
    puts_("fpu test\n");
    __asm__ volatile("csrs mstatus, %0" :: "r"(3u << 13));   // FS = dirty: the FPU on
    __asm__ volatile("csrwi fcsr, 0");

    volatile uint32_t frames = 969;
    uint32_t f969, r;
    __asm__ volatile("fcvt.s.w ft0, %1\n fmv.x.w %0, ft0" : "=r"(f969) : "r"(frames) : "ft0");
    out("fcvt.s.w(969)", f969);
    const uint32_t f67 = 0x42860000u;          // 67.0
    out("fdiv(969,67)", OP2("fdiv.s", f969, f67));
    out("fdiv(1,3)", OP2("fdiv.s", 0x3f800000u, 0x40400000u));
    out("fdiv(10,4)", OP2("fdiv.s", 0x41200000u, 0x40800000u));
    out("fmul(969,67)", OP2("fmul.s", f969, f67));
    out("fadd(969,67)", OP2("fadd.s", f969, f67));
    out("fsub(969,67)", OP2("fsub.s", f969, f67));
    out("fmin(969,67)", OP2("fmin.s", f969, f67));
    out("fsgnjn(969,67)", OP2("fsgnjn.s", f969, f67));
    __asm__ volatile("fmv.w.x ft0, %1\n fsqrt.s ft1, ft0\n fmv.x.w %0, ft1" : "=r"(r) : "r"(f969) : "ft0", "ft1");
    out("fsqrt(969)", r);
    __asm__ volatile("fmv.w.x ft0, %1\n fmv.w.x ft1, %2\n fmadd.s ft2, ft0, ft1, ft1\n fmv.x.w %0, ft2"
                     : "=r"(r) : "r"(f969), "r"(f67) : "ft0", "ft1", "ft2");
    out("fmadd(969,67,67)", r);
    __asm__ volatile("fmv.w.x ft0, %1\n fcvt.w.s %0, ft0, rtz" : "=r"(r) : "r"(0x42c8cccdu) : "ft0");   // 100.4
    out("fcvt.w.s(100.4)", r);
    __asm__ volatile("fmv.w.x ft0, %1\n fmv.w.x ft1, %2\n flt.s %0, ft1, ft0" : "=r"(r) : "r"(f969), "r"(f67) : "ft0", "ft1");
    out("flt(67,969)", r);
    // The timedemo's line: frames / time in C
    volatile float t = 67.0f;
    volatile float fps = (float)frames / t;
    out("C 969/67.0", *(volatile uint32_t *)&fps);
    uint32_t fcsr;
    __asm__ volatile("csrr %0, fcsr" : "=r"(fcsr));
    out("fcsr", fcsr);
    puts_("done\n");
    for (;;) {
    }
}
