// The span engine (rtl/span_engine.v) emulated in C, for the programs' host
// builds: the register writes the board would make go to span_emu_write,
// and the engine's work is done there and then (so it's never busy), with
// span_core.h's arithmetic. What it draws is the RTL's, bit for bit
// (checked on command traces against sim/run_trace.sh: sim/spantrace/emu.c).
//
// The engine sees SDRAM as byte offsets (the CPU's address - 0x800000, 23
// bits); span_emu_init gets the host's memory for offset 0. A host build
// that keeps the board's SDRAM_OFF(p) = p - 0x800000 puts everything the
// engine reads or writes (frame, depth, textures, lightmaps) in an 8 MB
// window at 0x800000 (span_emu_init((void *)0x800000)).
//
// Not modelled: timing, the FIFO, the CPU's cache and the texel cache. On
// the board the engine reads SDRAM, not the CPU's cache, and a lit
// surface's texels stay in its texel cache across tex_base writes: here it
// reads memory as it is when the command is written, so a missing cache
// clean doesn't show.
//
// The z buffer as the engine addresses it: the frame's stride, each
// pixel's depth zb_base - fb_base past it (by 64-byte lines), written
// without the depth test only when the z stride isn't 0.
//
// The z cache is modelled (span_emu.c): only a frame or z base write empties
// it, so a z buffer written around it (depth writes with the test off, the
// CPU clearing it) leaves stale lines, as on the board.
//
// Checks (each reported once on stderr, and counted in span_emu_stats):
// spans of 0 pixels, depth tests against a stale z cache line, and z
// buffers the engine can't address as a program may mean: z base - frame
// base not a multiple of 2 KB, or a z stride other than 0 and the frame's
// (which the engine doesn't use).
#ifndef SPAN_EMU_H
#define SPAN_EMU_H

#include <stdint.h>

typedef struct {
    uint32_t spans;        // span commands and edge-walk rows drawn
    uint32_t pixels;       // pixels drawn (the frame written)
    uint32_t pixels_in;    // pixels processed (with those the tests dropped)
    uint32_t edges;        // EDGE commands
    uint32_t lightmaps;    // lightmap loads (LIT_B with lit set)
    uint32_t zero_spans;   // spans of 0 pixels (the engine's count wraps)
    uint32_t z_layout;     // spans drawn with a z buffer the engine can't address
    uint32_t z_stale;      // depth tests against a stale z cache line
} span_emu_stats_t;

extern span_emu_stats_t span_emu_stats;

void span_emu_init(void *sdram);                 // also resets the engine
void span_emu_write(uint32_t reg, uint32_t v);   // SPAN_HW[reg] = v
uint32_t span_emu_read(uint32_t reg);            // SPAN_HW[reg]

#endif
