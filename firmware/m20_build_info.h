// The build information block: 256 bytes at the end of the boot ROM
// (M20_BUILD_INFO), written at build time by bootrom/gen_build_info.py and
// placed by rtl/gen_bootrom.py. It describes the bitstream that is running,
// whatever loaded it (flash or JTAG). Its id is also the bitstream's user
// code (set_option -user_code), which the flash keeps in the bitstream's
// header: the same id in both means the running bitstream is the flashed one.
//
// The ROM's contents don't change the layout (place and route came out
// identical with different ROM data), so the block costs no layout search.
// A ROM without a block (older bitstreams) reads as zeros there: check magic.
#ifndef M20_BUILD_INFO_H
#define M20_BUILD_INFO_H

#include <stdint.h>

#define M20_BUILD_INFO        0x000F00u    // in the boot ROM (from 0)
#define M20_BUILD_INFO_MAGIC  0x4932304Du  // "M20I"

// features
#define M20_FEAT_FPU          (1u << 0)    // the CPU has the F extension
#define M20_FEAT_USB          (1u << 1)    // the USB host (soc.v's M20_USB)
#define M20_FEAT_SPAN_STATS   (1u << 2)    // the span engine's counters

struct m20_build_info {
    uint32_t magic;        // M20_BUILD_INFO_MAGIC
    uint16_t version;      // 1
    uint16_t size;         // bytes used (sizeof this struct)
    uint32_t id;           // a hash of the design's inputs and this block; = the user code
    uint32_t time;         // build time, Unix seconds (not part of id)
    uint32_t cpu_hz;       // clk_cpu (pll_main / 2), = firmware/clock.h's CLOCK_HZ
    uint32_t sys_hz;       // clk_sys (pll_main): the SDRAM controller
    uint32_t pix_hz;       // the pixel clock (the MS5351's 74.25 MHz)
    uint32_t features;     // M20_FEAT_*
    uint32_t cpu_opts;     // first 32 bits of SHA-256 of rtl/VexiiRiscv.options
    uint32_t reserved;
    char name[32];         // what this is
    char layout[24];       // the layout's name ($LAYOUT, or made from pnr's numbers)
    char pnr[32];          // the layout's settings: clk_sys constraint, place/route options
    char rev[32];          // core's `git describe --always --dirty` ($CORE_REV without git)
};

#endif
