// FPU stress check for sim/tb_soc.v (sim/run_soc.sh fw_fpu2): Quake's
// timedemo result line (CL_FinishTimeDemo: a double difference to float,
// float to double, int to float, a float divide, through libgcc's
// soft-double helpers, which read frm) many times over, with varying
// timing; every result must equal the first. The CPU with
// --performance-counters 4 printed wrong values for it on the board.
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

volatile double realtime = 1234.5678, starttime = 1167.25;
volatile int framecount = 2000, startframe = 1030;
volatile uint32_t sink;

// As CL_FinishTimeDemo, the results (the two doubles printf gets) returned
__attribute__((noinline)) static void finish(double *t, double *fps) {
    int frames = framecount - startframe - 1;
    float time = realtime - starttime;
    if (!time) time = 1;
    *t = time;
    *fps = frames / time;
}

int main(void) {
    puts_("fpu2 test\n");
    __asm__ volatile("csrs mstatus, %0" :: "r"(3u << 13));
    __asm__ volatile("csrwi fcsr, 0");
    double t0, f0;
    finish(&t0, &f0);
    union { double d; uint32_t w[2]; } a = {t0}, b = {f0};
    puts_("first: ");
    puthex(a.w[1]); puthex(a.w[0]); putc_(' ');
    puthex(b.w[1]); puthex(b.w[0]); putc_('\n');
    uint32_t bad = 0;
    for (uint32_t i = 0; i < 3000u; i++) {
        for (uint32_t k = 0; k < (i % 13u); k++) sink += k;   // shift the timing
        double t, f;
        finish(&t, &f);
        union { double d; uint32_t w[2]; } x = {t}, y = {f};
        if (x.w[0] != a.w[0] || x.w[1] != a.w[1] || y.w[0] != b.w[0] || y.w[1] != b.w[1]) {
            if (bad < 6) {
                puts_("diff at "); puthex(i); putc_(' ');
                puthex(x.w[1]); puthex(x.w[0]); putc_(' ');
                puthex(y.w[1]); puthex(y.w[0]); putc_('\n');
            }
            bad++;
        }
    }
    puts_("mismatches "); puthex(bad); putc_('\n');
    puts_("done\n");
    for (;;) {
    }
}
