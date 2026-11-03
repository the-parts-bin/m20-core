// m20: a screenshot over the UART, for tools/m9bctl.py shot (the m9b ports
// each had their own copy): "\nM9BSHOT\n", the width and height (16-bit),
// 256 RGB565 palette entries, then the 8 bpp pixels, row by row. At
// 115200 baud a 320 x 240 screen takes about 7 s; the program stops
// meanwhile. A program calls it when it reads 0x1C from the UART.
// m20_screenshot16: an RGB565 screen: the width with bit 15 set, no
// palette, 2 bytes a pixel (little-endian; twice as long).
#include <stdint.h>
#include "m9b_map.h"

#define UART_DATA   (*(volatile uint32_t *)M9B_UART)
#define UART_STATUS (*(volatile uint32_t *)(M9B_UART + 0x4u))

static void put(uint32_t c) {
    while (UART_STATUS & 1u) {
    }
    UART_DATA = c & 0xFFu;
}

void m20_screenshot(uint32_t w, uint32_t h, const uint16_t *pal565,
                    const uint8_t *pixels, uint32_t stride) {
    for (const char *t = "\nM9BSHOT\n"; *t; t++) put((uint8_t)*t);
    put(w);
    put(w >> 8);
    put(h);
    put(h >> 8);
    for (uint32_t i = 0; i < 256u; i++) {
        put(pal565[i]);
        put(pal565[i] >> 8);
    }
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t x = 0; x < w; x++) put(pixels[y * stride + x]);
}

void m20_screenshot16(uint32_t w, uint32_t h, const uint16_t *pixels, uint32_t stride) {
    for (const char *t = "\nM9BSHOT\n"; *t; t++) put((uint8_t)*t);
    put(w);
    put((w >> 8) | 0x80u);
    put(h);
    put(h >> 8);
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t x = 0; x < w; x++) {
            uint16_t c = pixels[y * stride + x];
            put(c);
            put(c >> 8);
        }
}
