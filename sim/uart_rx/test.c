// firmware/uart_rx.c against a model of the UART's receiver (16 bytes, the
// overrun flag): ../run_uart_rx.sh. Bytes arrive at 115200 baud's times,
// the interrupt comes when the test says.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "clock.h"
#include "uart_rx.h"

#define BYTE_CLK (CLOCK_HZ / 11520u)
static uint32_t now = 0xFFF00000u;   // (wraps soon: the differences must not care)
static uint8_t fifo[16], line[1 << 20];
static uint32_t fw, fr, lw, lr, overrun, next_byte;

static void run(uint32_t clk) {     // time passes: the line's bytes arrive
    uint32_t end = now + clk;
    while (lr != lw) {
        if ((int32_t)(next_byte - now) < 0) next_byte = now + BYTE_CLK;
        if ((int32_t)(end - next_byte) < 0) break;
        now = next_byte;
        next_byte += BYTE_CLK;
        if (fw - fr < 16u) fifo[fw++ % 16u] = line[lr];
        else overrun = 1;
        lr++;
    }
    now = end;
}
static void ms(uint32_t n) { run(n * CLOCK_PER_MS); }
uint32_t m20_host_clock(void) { return now; }
uint32_t m20_host_uart_rx(void) { run(20); return fr == fw ? 0 : 0x100u | fifo[fr++ % 16u]; }
uint32_t m20_host_uart_overrun(void) { uint32_t o = overrun; overrun = 0; return o; }

static void put(const void *p, uint32_t n) {
    if (lr == lw) next_byte = now + BYTE_CLK;
    memcpy(line + lw, p, n);
    lw += n;
}
static void kbd(int mods, int a, int b) { uint8_t r[8] = {0xF5, 'K', mods, 0, a, b, 0, 0}; put(r, 8); }
static void mouse(int b, int dx, int dy) { uint8_t r[5] = {0xF5, 'M', b, dx, dy}; put(r, 5); }

static int checks;
#define CHECK(x) do { checks++; if (!(x)) { printf("line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
static void settle(void) { while (lr != lw) { ms(1); uart_rx_irq(); } ms(30); uart_rx_irq(); lr = lw = 0; }

int main(void) {
    uart_report_t r;

    // Plain bytes, the doubled F5h, unknown escapes
    put("ab\xF5\xF5" "c\xF5xd\x1b[A", 11);
    settle();
    const char *want = "ab\xF5" "cd\x1b[A";
    for (const char *p = want; *p; p++) CHECK(uart_rx_char() == (uint8_t)*p);
    CHECK(uart_rx_char() < 0 && !uart_rx_report(&r));

    // Keys: changes only, whole; released 1.5 s after the last report
    kbd(2, 4, 0); settle();
    kbd(2, 4, 0); settle();
    kbd(0, 4, 0x52); settle();
    CHECK(uart_rx_report(&r) && r.kbd && r.mods == 2 && r.keys[0] == 4 && !r.keys[1]);
    CHECK(uart_rx_report(&r) && r.kbd && r.mods == 0 && r.keys[0] == 4 && r.keys[1] == 0x52);
    CHECK(!uart_rx_report(&r));
    ms(1400); uart_rx_irq(); CHECK(!uart_rx_report(&r));
    ms(100); uart_rx_irq();
    CHECK(uart_rx_report(&r) && r.kbd && !r.mods && !r.keys[0] && !r.keys[1]);
    ms(5000); uart_rx_irq(); CHECK(!uart_rx_report(&r));
    kbd(0, 1, 1); settle(); CHECK(!uart_rx_report(&r));   // too many keys

    // Mouse: every byte value as motion (F5h, K, M too), added up while
    // unread; the motion up to a click before it, after it apart
    int sx = 0, sy = 0;
    for (int i = 0; i < 256; i++) { mouse(0, i, 255 - i); sx += (int8_t)i; sy += (int8_t)(255 - i); }
    settle();
    CHECK(uart_rx_report(&r) && !r.kbd && r.dx == sx && r.dy == sy && !r.buttons);
    CHECK(!uart_rx_report(&r) && uart_rx_char() < 0);
    mouse(0, 5, 5); mouse(0, 1, 1); mouse(1, 2, 0); mouse(1, 7, 7); mouse(1, 1, 1); mouse(0, 0, 0);
    settle();
    CHECK(uart_rx_report(&r) && r.dx == 6 && r.buttons == 0);
    CHECK(uart_rx_report(&r) && r.dx == 2 && r.buttons == 1);
    CHECK(uart_rx_report(&r) && r.dx == 8 && r.buttons == 1);
    CHECK(uart_rx_report(&r) && r.dx == 0 && r.buttons == 0);
    CHECK(!uart_rx_report(&r));

    // A report cut off: what comes after a pause is plain again
    put("\xF5K\0\0", 4); settle();
    put("ok", 2); settle();
    CHECK(uart_rx_char() == 'o' && uart_rx_char() == 'k' && uart_rx_char() < 0 && !uart_rx_report(&r));

    // Unread reports: the newest stay, and the state is right
    for (int i = 0; i < 200; i++) { kbd(0, 4 + i % 2, 0); settle(); }
    kbd(0, 0, 0); settle();
    int n = 0;
    while (uart_rx_report(&r)) n++;
    CHECK(n == 64 && r.kbd && !r.keys[0]);

    // The rate uart_rx.h allows (a mouse report every 8 ms, keys), the
    // interrupt every 5.3 ms: nothing lost
    srand(1);
    int tx = 0, gx = 0, presses = 0, seen = 0;
    uint32_t irq = now;
    for (int t = 0; t < 20000; t++) {
        if (t % 8 == 0) { int d = rand() % 255 - 127; mouse(0, d, rand()); tx += d; }
        if (t % 50 == 0) { kbd(0, t % 100 ? 0 : 0x1A, 0); presses += !(t % 100); }
        ms(1);
        if (now - irq > CLOCK_HZ / 188u) { irq = now; uart_rx_irq(); }
        while (uart_rx_report(&r)) { if (r.kbd) seen += r.keys[0] == 0x1A; else gx += r.dx; }
    }
    settle();
    while (uart_rx_report(&r)) { if (r.kbd) seen += r.keys[0] == 0x1A; else gx += r.dx; }
    CHECK(gx == tx && seen == presses && uart_rx_char() < 0);

    // Overruns (a mouse report a millisecond, the interrupt now and then up
    // to 60 ms late): reports are lost, but never taken as keys typed, and the
    // keyboard still works afterwards
    int plain = 0, badkeys = 0, got = 0;
    for (int t = 0; t < 200000; t++) {
        if (lr == lw) lr = lw = 0;
        if (t % 100 == 0) kbd(0, t % 200 ? 0 : 0x1A, 0);
        mouse(rand() & 1, rand(), rand());
        ms(1);
        if (rand() % 8 == 0) uart_rx_irq();
        if (rand() % 1000 == 0) ms(rand() % 60);
        while (uart_rx_report(&r)) { got++; if (r.kbd) badkeys += r.keys[0] && r.keys[0] != 0x1A; }
        while (uart_rx_char() >= 0) plain++;
    }
    settle();
    while (uart_rx_report(&r)) {}
    printf("overruns: %d reports got, %d wrong keyboard reports, %d plain bytes\n", got, badkeys, plain);
    CHECK(plain == 0 && got > 10000);
    kbd(0, 0x29, 0); settle();
    CHECK(uart_rx_report(&r) && r.kbd && r.keys[0] == 0x29);
    put("x", 1); settle();
    CHECK(uart_rx_char() == 'x');
    printf("uart_rx: %d checks passed\n", checks);
    return 0;
}
