// The UART's received bytes: a keyboard and a mouse on the computer at the
// other end (the PC XT system's protocol, whose tools/remote/remote.py
// drives both systems), and everything else (a terminal's keys, commands).
//
//   F5h 'K' and six bytes    a USB boot keyboard report: modifiers, 0, four keys
//   F5h 'M' and three bytes  a USB boot mouse report: buttons, dx, dy
//   F5h F5h                  one plain F5h
//   F5h, any other byte      both dropped
//
// A report's bytes are sent as they are (no doubled F5h in them). The
// computer repeats the keyboard's report while keys are held; 1.5 s after
// its last one they all come up.
//
// The hardware keeps only 16 bytes (1.4 ms at 115200 baud) and has no
// receive interrupt, so runtime/trap.c calls uart_rx_irq() at each of its
// interrupts (audio: every 5.3 ms), in the programs that link uart_rx.c.
// The computer should send no more than 16 bytes in that time. After an
// overrun the bytes up to the next report, or a pause, are dropped.
#ifndef UART_RX_H
#define UART_RX_H

#include <stdint.h>

typedef struct {
    uint8_t kbd;         // a keyboard's, else a mouse's
    uint8_t mods;        // keyboard: the modifiers (HID bits), the keys (HID usages)
    uint8_t keys[4];
    uint8_t buttons;     // mouse: bit 0 left, 1 right, 2 middle
    int16_t dx, dy;      // its motion, before the buttons changed
    uint32_t time;       // CLOCK_CNT when it was received
} uart_report_t;

void uart_rx_poll(void);                 // takes what the hardware has; before the two below
int uart_rx_char(void);                  // the next plain byte, or -1
int uart_rx_report(uart_report_t *r);    // the next report (1), or none (0)
void uart_rx_irq(void);                  // uart_rx_poll() from an interrupt

#endif
