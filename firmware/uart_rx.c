// The UART's receiver: see uart_rx.h. Integers only: it runs in the trap
// handler, which doesn't save the FP registers.
#include "uart_rx.h"
#include "clock.h"
#include "m9b_map.h"

#define RX_VALID   (1u << 8)
#define RX_OVERRUN (1u << 2)
#define FIFO       16u

#ifdef __riscv
#define UART_DATA    (*(volatile uint32_t *)M9B_UART)
#define UART_STATUS  (*(volatile uint32_t *)(M9B_UART + 0x4u))
#define CLOCK_CNT    (*(volatile uint32_t *)(M9B_TIMING + 0xCu))
static uint32_t rx_data(void) { return UART_DATA; }
static uint32_t rx_overrun(void) {
    if (!(UART_STATUS & RX_OVERRUN)) return 0;
    UART_STATUS = RX_OVERRUN;
    return 1;
}
static uint32_t irq_off(void) {
    uint32_t m;
    asm volatile("csrrci %0, mstatus, 8" : "=r"(m) :: "memory");
    return m & 8u;
}
static void irq_restore(uint32_t m) {
    asm volatile("csrs mstatus, %0" :: "r"(m) : "memory");
}
#else   // the games' host test harnesses
uint32_t m20_host_uart_rx(void);    // the data register
uint32_t m20_host_clock(void);
#define CLOCK_CNT    m20_host_clock()
static uint32_t rx_data(void) { return m20_host_uart_rx(); }
#ifdef UART_RX_TEST                 // sim/uart_rx
uint32_t m20_host_uart_overrun(void);
static uint32_t rx_overrun(void) { return m20_host_uart_overrun(); }
#else
static uint32_t rx_overrun(void) { return 0; }
#endif
static uint32_t irq_off(void) { return 0; }
static void irq_restore(uint32_t m) { (void)m; }
#endif

#define ESC        0xF5u
#define KEYS_MS    1500u   // the keys come up this long after the last report
#define PAUSE_MS   20u     // a pause: no report goes on after it

// Plain bytes and reports (w, r: counts)
#define CHARS 256u
#define REPORTS 64u
static uint8_t chars[CHARS];
static volatile uint32_t chars_w, chars_r;
static uart_report_t reports[REPORTS];
static volatile uint32_t reports_w, reports_r;

// The parser: PLAIN, after an F5h, in a report; SKIP and SKIP_ESC the first
// two after an overrun, dropping all but a report
enum { PLAIN, ESCAPE, REPORT, SKIP, SKIP_ESC };
static uint32_t state, n, want, last_byte;
static uint8_t buf[6];

static uint8_t mods, keys[4], buttons;   // as last reported
static uint32_t keys_time;
static uint32_t last_moved;              // the newest report is motion only: more can be added

static uart_report_t *new_report(uint32_t now) {
    // Full: the oldest goes (a report is the whole state: only motion is lost)
    if (reports_w - reports_r == REPORTS) reports_r++;
    uart_report_t *r = &reports[reports_w % REPORTS];
    *r = (uart_report_t){0};
    r->time = now;
    return r;
}

static void keyboard(uint32_t m, const uint8_t *k, uint32_t now) {
    keys_time = now;
    if (k[0] == 1u) return;   // (too many keys: ErrorRollOver)
    if (m == mods && k[0] == keys[0] && k[1] == keys[1] && k[2] == keys[2] && k[3] == keys[3]) return;
    uart_report_t *r = new_report(now);
    r->kbd = 1;
    r->mods = mods = (uint8_t)m;
    for (uint32_t i = 0; i < 4u; i++) r->keys[i] = keys[i] = k[i];
    last_moved = 0;
    reports_w++;
}

static int16_t add16(int32_t a, int32_t b) {
    a += b;
    return (int16_t)(a > 32767 ? 32767 : a < -32768 ? -32768 : a);
}

static void mouse(uint32_t b, int32_t dx, int32_t dy, uint32_t now) {
    uint32_t moved = b == buttons;
    if (moved && last_moved && reports_w != reports_r) {
        uart_report_t *r = &reports[(reports_w - 1u) % REPORTS];
        r->dx = add16(r->dx, dx);
        r->dy = add16(r->dy, dy);
        return;
    }
    uart_report_t *r = new_report(now);
    r->buttons = buttons = (uint8_t)b;
    r->dx = (int16_t)dx;
    r->dy = (int16_t)dy;
    last_moved = moved;
    reports_w++;
}

static void byte(uint32_t c) {
    switch (state) {
    case PLAIN:
        if (c == ESC) { state = ESCAPE; return; }
        break;
    case ESCAPE:
    case SKIP_ESC:
        if (c == 'K' || c == 'M') {
            want = c == 'K' ? 6u : 3u;
            n = 0;
            state = REPORT;
            return;
        }
        if (state == SKIP_ESC) {
            if (c != ESC) state = SKIP;
            return;
        }
        state = PLAIN;
        if (c != ESC) return;
        break;
    case REPORT:
        buf[n++] = (uint8_t)c;
        if (n < want) return;
        state = PLAIN;
        if (want == 6u) keyboard(buf[0], &buf[2], CLOCK_CNT);
        else mouse(buf[0] & 7u, (int8_t)buf[1], (int8_t)buf[2], CLOCK_CNT);
        return;
    default:   // SKIP
        if (c == ESC) state = SKIP_ESC;
        return;
    }
    if (chars_w - chars_r < CHARS) {
        chars[chars_w % CHARS] = (uint8_t)c;
        chars_w++;
    }
}

void uart_rx_irq(void) {
    uint32_t got = 0;
    for (;;) {
        // The overrun flag means bytes were lost after the 16 in the FIFO
        // then, the next 16 read
        uint32_t i = 0;
        for (; i < FIFO; i++) {
            uint32_t d = rx_data();
            if (!(d & RX_VALID)) break;
            byte(d & 0xFFu);
        }
        got += i;
        if (i < FIFO) break;
        if (rx_overrun()) state = SKIP;
    }
    // (The clock is only read when something depends on it: the harnesses'
    // clocks count reads)
    if (state != PLAIN) {
        uint32_t now = CLOCK_CNT;
        if (got) last_byte = now;
        else if (now - last_byte > PAUSE_MS * CLOCK_PER_MS) state = PLAIN;
    }
    if (mods || keys[0] || keys[1] || keys[2] || keys[3]) {
        static const uint8_t none[4];
        uint32_t now = CLOCK_CNT;
        if (now - keys_time > KEYS_MS * CLOCK_PER_MS) keyboard(0, none, now);
    }
}

void uart_rx_poll(void) {
    uint32_t m = irq_off();
    uart_rx_irq();
    irq_restore(m);
}

int uart_rx_char(void) {
    if (chars_r == chars_w) return -1;
    int c = chars[chars_r % CHARS];
    chars_r++;
    return c;
}

int uart_rx_report(uart_report_t *r) {
    uint32_t m = irq_off();
    int got = reports_r != reports_w;
    if (got) *r = reports[reports_r++ % REPORTS];
    irq_restore(m);
    return got;
}
