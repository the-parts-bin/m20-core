# m20 core: a VexiiRiscv SoC for the Tang Nano 20K

A RISC-V system on the Tang Nano 20K (Gowin GW2AR-LV18QN88C8/I7) with
cached access to the chip's embedded 8 MB SDRAM, 1280×720 HDMI video and
audio driven by DMA, and a span engine that draws perspective-textured
spans for the games. It is the m9b SoC (Tang Nano 9K) moved to the bigger
chip; the names in the software (`m9b_map.h`, `M9B_PSRAM_BASE`, `m9b.ld`,
`\x1bM9BRESET`) are kept from there, so the ports build for both.

- **CPU:** VexiiRiscv, RV32IMF + Zba + Zicbom + Zicbop + Zicboz, radix-4
  divider, at 60 MHz (half the SDRAM controller's clock). Its L1 caches
  use 64-byte lines on 64-bit Wishbone buses:
  - instruction L1: 8 KB, direct-mapped
  - data L1: 16 KB, 2-way set-associative, write-back (stores write whole
    words, see Notes)
- **Boot ROM:** 4 KB of block RAM at `0x000000`. It finds the SDRAM's read
  capture point, then copies the firmware from the SPI flash into SDRAM and runs
  it (Boot). Its last 256 bytes describe the bitstream (Build information).
- **SDRAM:** the GW2AR-18's embedded 64 Mbit SDRAM (2M × 32), cached at
  `0x800000`. The same controller DMAs video lines, audio samples and the
  span engine's texels and pixels.
- **Video:** 1280×720 at 60 Hz over HDMI, built line by line from a
  per-line table: each line is 16 bpp RGB565, 8 bpp paletted, or blank,
  at 1× or doubled horizontally, with a per-line scroll offset.
- **Span engine:** Quake's span drawing in hardware (perspective-correct
  texturing, z, lighting from a lightmap, RGB565 output), fed through a
  command FIFO (Span engine). Used by Quake, Tomb Raider (TRX), Descent
  and System Shock.
- **Audio:** 48 kHz 16-bit stereo in the HDMI data islands, played from
  two 1 KB halves that the CPU refills on interrupt.
- **Interrupts:** vertical blank, and one per audio half finished, and
  USB reports.
- **SPI:** one master for the on-board 8 MB SPI flash (W25Q64, holding the
  bitstream, the firmware and a disk image) and the microSD slot.
- **USB host:** two low-speed ports, each for a keyboard, mouse or gamepad
  (nand2mario's `usb_hid_host`, with fixes, one engine for both ports).
- **Serial loader:** `tools/run.py` uploads a program into SDRAM through
  the board's BL616 USB bridge and runs it, then acts as a terminal.

## Sources

The SoC's own parts were written for the m9b and moved here: the bridge,
the video and audio engine, the SPI master, the UART, the boot firmware,
the SD driver, the runtime and the tools. New on the m20: the SDRAM
controller, the boot ROM, the span engine and the flash disk. It also
uses, or was built from:

| Part | Upstream | Version | Here |
|---|---|---|---|
| CPU | [SpinalHDL/VexiiRiscv](https://github.com/SpinalHDL/VexiiRiscv) (Charles Papon) | upstream `9f70315` plus our options, from the fork [the-parts-bin/m9b-VexiiRiscv](https://github.com/the-parts-bin/m9b-VexiiRiscv), generated at `9e67a48` on branch `m20` (later commits add only the unused `--fpu-relaxed-int` and generator scripts) | `rtl/VexiiRiscv.v`, generated (`rtl/VexiiRiscv.options`, Notes) |
| HDMI encoder | [hdl-util/hdmi](https://github.com/hdl-util/hdmi) (Sameer Puri) | | `rtl/hdmi/` |
| USB host | [nand2mario/usb_hid_host](https://github.com/nand2mario/usb_hid_host) (based on hi631's work) | `678b013` | `rtl/usb_hid_host*` |
| FAT filesystem | [FatFs](https://elm-chan.org/fsw/ff/) (ChaN) | R0.16 | `firmware/fatfs/` |
| Boot screen font | Pixel Operator (Jayvee Enaguas) | | `firmware/clock.h`, `firmware/m9b_map.h`, `firmware/m20_build_info.h` | the CPU clock and the dividers made from it, the memory map, the build information block (shared with the programs and the boot ROM) |
| `firmware/fonts/` |
| Programs' linker script | [picolibc](https://github.com/picolibc/picolibc)'s `picolibcpp.ld` | 1.8.10 | `runtime/m9b.ld` |
| Music renderer | [Wohlstand/libADLMIDI](https://github.com/Wohlstand/libADLMIDI) | `ef98fab` (fetched by `tools/midirender/build.sh`) | `tools/midirender/` |
| PLLs, block RAM wrappers | Gowin's IP generator | | `rtl/gowin_*/` |

The m9b's history (the earlier CPUs, the HyperRAM controller, its timing
steps) is in that repository; this one starts at `a9bc610`, the m9b SoC
on the Tang Nano 20K.

## Files

| File | Contents |
|---|---|
| `rtl/top.v` | clocks, resets, HDMI and audio packing |
| `rtl/soc.v` | CPU, memory buses, I/O registers, clock-domain crossings (the register map is in its header comment) |
| `rtl/sdram_ctrl.v` | SDRAM controller: cache-line transfers, DMA blocks, the span engine's port |
| `rtl/psram_bridge.v` | 64-byte line buffers between the CPU's L1s and the controller (named after the m9b's PSRAM) |
| `rtl/video_engine.v` | scanout (line table, the pixel modes), audio playback, DMA requests, IRQ events |
| `rtl/span_engine.v`, `rtl/span_core.v` | the span engine: command FIFO, texel cache, write buffers, palette and lighting stages (`span_engine.v`); the per-span arithmetic (`span_core.v`) |
| `rtl/span_recip_rom.v`, `rtl/gen_span_rom.py` | the span engine's reciprocal table |
| `rtl/bootrom.v`, `rtl/gen_bootrom.py` | the boot ROM's contents, generated from `bootrom/` |
| `rtl/vram.v`, `rtl/gen_vram_init.py` | video RAM (palette, line table) and its initial contents |
| `rtl/spi.v` | SPI master (mode 0, 8 or 32 bits per transfer, programmable clock) |
| `rtl/uart.v` | UART: programmable bit period, 16-byte receive FIFO, reset string |
| `rtl/usb_port.v` | one USB port's registers, clock crossing and reset (two instances in `soc.v`; the host core serves both) |
| `rtl/usb_hid_host*.v`, `.hex`, `rtl/gen_usb_rom.py` | nand2mario's USB HID host (Apache 2.0, `usb_hid_host.LICENSE`), with the changes listed under USB host |
| `rtl/hdmi/` | HDMI 1.4 encoder (Sameer Puri's core, MIT or Apache 2.0, `LICENSE-*`) |
| `rtl/VexiiRiscv.v`, `rtl/VexiiRiscv.options` | the CPU, generated (MIT, `VexiiRiscv.LICENSE`), and how |
| `rtl/gowin_*/` | Gowin primitives' wrappers: the two PLLs and the dual-port block RAM |
| `rtl/top.sdc`, `top.cst` | timing constraints and pins |
| `bootrom/` | the boot ROM's program (SDRAM check, firmware copy), and `gen_build_info.py`, the build information at its end (Build information) |
| `build.sh`, `build.tcl`, `m20.gprj` | the build (Building): boot ROM, firmware, synthesis and place and route; `impl/build_id.tcl`, written by the boot ROM's Makefile, sets the user code |
| `firmware/` | `hello.c` (boot tests, benchmarks, start-up chime), `boot.c` (boot screen and SD program browser), `loader.c` (serial loader), `uart_rx.c` (received bytes; the keyboard and mouse over the serial port), `sd.c`, `flashdisk.c`, `diskio.c` + FatFs, `span_core.h` (the span engine's reference model), `span_emu.c` (the engine emulated, for PC builds), `m20_image.h` + `mkimage.py` (the firmware image in the flash) |
| `firmware/fonts/` | Pixel Operator regular and bold (CC0 1.0): the boot screen's font |
| `runtime/` | what the programs link with: `syscalls.c` (picolibc's system calls: console on the UART, files on the SD card or flash disk through FatFs), `trap_entry.S` and `trap.c` (interrupts, misaligned loads/stores emulated, the PC-sampling profiler, trap reports), `string.c` (`memcpy`/`memmove`/`memset` with `cbo.zero`), `shot.c` (screenshots over the UART), `m9b.ld` (the memory map) |
| `tools/run.py` | host side of the serial loader, and a terminal |
| `tools/sdput/` | writes files to the SD card through the board (SD card) |
| `tools/sdimg/` | makes an SD card image (exFAT, 128 KB clusters) with the firmware's FatFs |
| `tools/mkdisk/` | makes the flash disk image and writes it into the SPI flash |
| `tools/m9bctl.py` | drives a running program over the UART: screenshots, keys, profiles |
| `tools/trapdump.py` | reads a trap dump (`TRAP.BIN` from the SD card) with the program's ELF |
| `tools/tdrun.py` | a Quake timedemo run in one process that never stops reading the UART |
| `tools/prof.py` | maps a profile build's PC samples to functions: `prof.py ELF LOG` |
| `tools/soak/` | SDRAM soak test (instruction and data refills, write-backs) with the video running |
| `tools/vexii_safe_ram.py` | rewrites a generated `VexiiRiscv.v` so no block RAM is read and written at the same address (Notes) |
| `tools/bl616flash.py` | reads or writes the BL616's flash through its ROM bootloader |
| `tools/usbdiag/` | USB diagnostics, run through the loader |
| `tools/midirender/` | renders MIDI-type music with libADLMIDI's OPL3 emulation for the ports' music |
| `tools/gw_sh.sh` | runs the Gowin IDE's Tcl shell |
| `tests/sdram_dumb/`, `tests/bsram_be/` | stand-alone designs: the SDRAM with one clock, and the block RAM byte-enable test |
| `sim/` | simulations (Simulation) |

## Clocks

| Clock | Frequency | Source | Used by |
|---|---|---|---|
| `ext_clk` | 27 MHz | oscillator | `pll_main`'s reference, heartbeat LED |
| `system_clk` | 120 MHz | `pll_main` (27 × 40 / 9) | SDRAM controller and the SDRAM's clock pin, the bridge's controller side, the span engine's write-back path |
| `cpu_clk` | 60 MHz | `system_clk` / 2 (CLKDIV) | **CPU**, I/O, the span engine, the bridge's CPU side |
| `usb_clk` | 12 MHz | `system_clk` / 10 (counter) | USB HID host |
| `hdmi_ref` | 74.25 MHz | the MS5351, pin 10 | `pll_hdmi`'s reference |
| `hdmi_bit_clk` | 371.25 MHz | `pll_hdmi` (74.25 × 5) | TMDS serializers (OSER10, DDR) |
| `pixel_clk` | 74.25 MHz | `hdmi_bit_clk` / 5 (CLKDIV) | HDMI encoder, video engine, audio |

The CPU and the SDRAM controller are synchronous (one clock group in
`top.sdc`; paths between them get one 120 MHz period), so the bridge's
line request and ack cross with one flop each. The pixel clock comes from
the other PLL, so everything between it and `pll_main`'s clocks goes
through synchronizers (toggles for events, two flops for levels, the
dual-clock video RAM and line buffers).

**Time base.** `CLOCK_CNT`, the UART's bit period and the SPI divider all
count CPU cycles (60 MHz). Software takes the numbers from
`firmware/clock.h` (`CLOCK_HZ`, `CLOCK_PER_MS`, `UART_DIV_FOR()`,
`SPI_DIV_FOR()`), and `tools/run.py` computes its dividers from the same
clock. A program built for another clock rate prints garbage and can
boot-loop: that's not a hardware fault.

**Timing.** The current layout, v9_S_44_1 (`top.sdc` constrains `clk_sys`
to 27 × 44 / 9 = 132 MHz, `place_option` 1, `route_option` 2,
`build.tcl`): `clk_cpu` 64.7 MHz against 60, `clk_sys` 154.0 against 120,
`clk_pix` 104.2 against 74.25, `clk_usb` 110.3. Logic 87% (17866/20736;
CLS 94%), registers 56%, BSRAM 40/46, DSP 13/24. Fmax swings by several
MHz between near-identical builds: check the timing summary after every
build, and never keep a build with negative slack.

**60 MHz and layouts.** Whether a 60/120 MHz build runs right depends on
its layout more than on its timing report: layouts that met timing have
drawn wrong frames in the frame-hash timedemo, or trapped (Notes), and
failing layouts have reported up to 69 MHz. So an RTL change needs a
layout search: a few overconstraint variants of `clk_sys` in `top.sdc`
and `place_option`s, then for each one that meets timing, on both boards:
the hash timedemo twice, Tomb Raider drawn by the CPU alone, and a new
game in Descent and in System Shock; then a moving soak. v9_S_44_1
passed all of that and a 20-minute soak (Quake attract, Tomb Raider
title demos); 2 of the 17 layouts of this design that met timing did.

### HDMI clock

720p needs 371.25 MHz for the serializers. From the 27 MHz oscillator that
is 27 × 55 / 4, a comparison frequency of 6.75 MHz, and the jitter was
enough for one monitor to show streaks and lose sync. So the reference is
74.25 MHz from the board's MS5351 clock generator, on pin 10. Its output 0
is off by default. Set it once per board, in the BL616's console (on the
serial port, Ctrl+X, Ctrl+C, Enter; `choose uart` to leave):

    pll_clk O0=74250K -s

`-s` keeps it over power cycles. Without it there's no picture. The TMDS
outputs drive 12 mA.

## Memory map

Addresses are 24 bits (the CPU is generated with `--physical-width 24`:
any access at or above 16 MB traps). Software takes the map from
`firmware/m9b_map.h` (all the ports build with `-I core/firmware`), apart
from the span engine's registers, which each port defines (Quake's
`port/span_hw.h`, the other ports' `m20_hw.h`).

| Address | Device |
|---|---|
| `0x000000`–`0x000FFF` | boot ROM (4 KB, cached, read-only; aliased up to `0x01FFFF`); reset vector 0; the build information at `0x000F00` (Build information) |
| `0x800000`–`0xFFFFFF` | SDRAM (8 MB, cached): programs load from `0x800000` (up to 7 MB); the firmware runs at `0xF00000`, its boot screen framebuffer is at `0xF80000` and its data and stack at `0xFE0000`–`0xFFFFFF`, all free once a program runs |
| `0x410000` | UART DATA: write sends a byte; read returns `{tx_busy, rx_valid, rx_data[7:0]}` and takes the byte from the receive FIFO |
| `0x410004` | UART STATUS: bit 0 tx busy, bit 1 rx valid, bit 2 rx overrun (write 1 to clear) |
| `0x410008` | UART DIV: bit period in CPU cycles (reset 521 = 115200 baud at 60 MHz; 65 = 921600, 20 = 3 M) |
| `0x420000`–`0x4217FF` | video RAM (palette and line table from `0x800`; 32-bit word writes only) |
| `0x430000` | VIDEO_CTRL: bit 0 video enable |
| `0x430004` | IRQ_PENDING: bit 0 vblank, bit 1 audio half A done, bit 2 half B done, bit 3 USB report (write 1 to clear) |
| `0x430008` | IRQ_ENABLE (same bits) |
| `0x43000C` | AUDIO_CTRL: bit 0 audio enable |
| `0x430010` | AUDIO_PTR_A: SDRAM byte offset (256-byte aligned) of 1 KB of samples; a write DMAs it into half A |
| `0x430014` | AUDIO_PTR_B: the same for half B |
| `0x430018` | VIDEO_HWIN: bits 10:0 first column, 26:16 end column of the window (reset 0, 1280) |
| `0x440000`–`0x44000C` | x_cnt, y_cnt, frame_cnt (pixel clock, read unsynchronized), CLOCK_CNT (CPU cycles) |
| `0x450000` | SPI_DATA: write sends a byte (starts a transfer); read returns the last byte received |
| `0x450004` | SPI_CTRL: bit 0 flash CS, bit 1 SD CS (1 = selected), bit 4 drive the flash pins, bit 8 busy (read-only) |
| `0x450008` | SPI_DIV: SCLK = 60 MHz / (2 × (div + 1)); 0 gives 30 MHz, the reset value 400 kHz |
| `0x45000C` | SPI_STREAM: a read waits for the current transfer, returns its 32 bits (first byte in bits 7:0) and starts a 32-bit transfer with MOSI high; a write starts one |
| `0x45001C` | SPI_LAST: the same read, without starting another transfer |
| `0x460000`–`0x460014` | USB port 0: STATUS, KEYS, KEYS2, MOUSE, DEBUG, MOUSE_POS (USB host) |
| `0x460020`–`0x460034` | USB port 1, the same |
| `0x470000`–`0x470010` | PERF: L1 bus counters (only in builds with `PERF_COUNTERS`) |
| `0x480000` | SDRAM_CFG: bits 5:4 extra read capture delay (reset 1), bit 6 capture on the falling edge, bits 18:16 the read IODELAYs' setting, bits 9 and 10 the phase alignment (the boot ROM sweeps the capture: Read capture); write bit 8 re-runs the SDRAM's init sequence; read bit 16 init done |
| `0x490000`–`0x49003C` | SPAN_CMD: a write to `0x490000 + 4r` pushes register r's value into the span engine's FIFO (r = 0: a span); it waits while the FIFO is full |
| `0x490040`–`0x49004C` | SPAN_FB_BASE, SPAN_FB_STRIDE, SPAN_ZB_BASE, SPAN_ZB_STRIDE (SDRAM byte offsets; the stride in pixels; the z buffer has the frame's stride, ZB_BASE − FB_BASE a multiple of 2 KB, and ZB_STRIDE only says whether there's z: 0 none written) |
| `0x490050` | SPAN_STATUS: bit 31 busy (queued, drawing or not yet written), bits 9:0 FIFO entries used |
| `0x490054`–`0x49005C` | SPAN_PIXELS, SPAN_MISSES, SPAN_CYCLES: counters (pixels drawn, texel cache misses, CPU cycles busy; always built; with `SPAN_STATS_NEVER` defined for `rtl/span_engine.v` they're left out and read 0) |
| `0x490060`, `0x490064` | SPAN_PAL_INDEX, SPAN_PAL_DATA: the engine's palettes, RGB888, two banks (index 0..511, bank 1 from 256; a write to DATA sets one entry and counts the index up) |
| `0x490068` | SPAN_ZTEST: bit 0 the depth test, bit 1 texel 0 not drawn (with the test). Only power-up clears it, not a reset (the button, the reset string): the firmware's loader writes 0 before starting each program, and a program that relies on it should write it |

The I/O region (`0x400000`–`0x7FFFFF`) is uncached and goes through the
CPU's cacheless data bus. The single interrupt goes to the machine
external interrupt input (`mie` bit 11).

SDRAM offsets given to the video engine, the audio and the span engine are
byte offsets from `0x800000`. Anything written through the data cache must
be written back (`cbo.clean`, or `cbo.flush`) before DMA reads it, and a
buffer DMA writes must not have stale lines in the cache.

## Video

**Video RAM.** Byte addresses from `0x420000`:

| Range | Contents |
|---|---|
| `0x0000`–`0x07FF` | unused (the m9b's text-mode font was here); writes are dropped |
| `0x0800`–`0x09FF` | palette: 256 × RGB565, entry *i* at `0x800 + 2i` |
| `0x0A00`–`0x153F` | line table: one 32-bit entry per line, 720 |

**Line table entry** (from bit 0 up):

| Bits | Field |
|---|---|
| `[14:0]` | SDRAM source, in 256-byte blocks |
| `[21:15]` | scroll offset into the first block, in 2-byte units |
| `[23:22]` | mode: 0 blank, 1 16 bpp RGB565, 2 8 bpp paletted, 3 reserved (blank) |
| `[27:24]` | reserved |
| `[28]` | 2× horizontally: each source pixel makes two, from column VIDEO_HWIN start; columns outside the window are black |
| `[31:29]` | reserved |

A line fetches at most 7 blocks (1792 bytes, one of them for a scroll
offset that straddles a block): up to 1536 bytes of pixels, 768 pixels at
16 bpp. So the usual screens are 640 × 360 at 16 bpp, 2× (Quake,
TRX, Descent), or 8 bpp lines doubled; a 320-wide screen is doubled
once more by the program's copy, and rows are repeated by pointing several
lines at the same row.

**Line fetch.** At the start of line L's horizontal blanking the engine
reads line L + 2's entry and DMAs its data into one of two line buffers in
`hr_ram`. The CPU can change table entries at any time; a change takes
effect two lines later. The vblank interrupt, at the start of line 720, is
the natural point to rewrite the table for the next frame.

## Span engine

`rtl/span_engine.v` draws Quake's textured spans (D_DrawSpans8 +
D_DrawZSpans) into a frame buffer and z buffer in SDRAM. `firmware/span_core.h`
is the reference: the C model the RTL is checked against bit for bit
(`sim/run_span.sh`), and which the ports use on the PC. `firmware/span_emu.c`
is the whole engine on top of it, for the programs' PC builds: the register
writes the board would make (`span_emu_write`, `span_emu_read`) are decoded
and drawn there and then, the same pixels and depths as the RTL (checked
on TRX frames and random traces, `sim/spantrace/emu.c`). It has no timing
and no texel or CPU caches (a missing cache clean doesn't show); the z
cache is modelled. It warns about spans of 0 pixels, depth tests against a
stale z cache line, and z buffers the engine can't address (below).

- **Commands** go through a 512-entry FIFO (SPAN_CMD): a surface's
  registers (texture base, s/z, t/z and 1/z planes with their exponents,
  extents), then its spans `{count, v, u}`, each up to 1024 pixels. A
  register write waits until the pixels in flight are done.
- **Lit spans:** sub-commands LIT_A and LIT_B (bits 31:30 of a span
  command) select a texture that wraps at power-of-two sizes and a
  lightmap of up to 31 × 31 samples, loaded into block RAM; each pixel is
  the palette's colour times the bilinear light (128 = 1.0, up to 2.0),
  RGB565. Texels 224..255 are left unlit (Quake's fullbright colours).
  LIT_A's bit 29 takes the texture as 8 × 8 tiles of 64 bytes (a row of
  tiles after another; sizes of at least 8), so that a texel cache line
  holds a square of texels whichever way the span crosses the texture.
  LIT_B's bit 28 picks the palette bank (TRX: the faces under water).
  LIT_A's tw_log2 15 takes a texture of any width instead, its rows
  `tex_w` apart (register 2) and s not wrapped: Quake's model skins as
  they are (padding them to power-of-two rows cost 0.7 MB, which pushed
  models out of Quake's cache).
- **Edges:** sub-command EDGE (11) has the engine make a face's rows
  itself: a header `{L[29], R[28], clip[27], y0[17:9], y1[8:0]}`, then the
  words it flags (the window `{right[25:16], left[9:0]}`; the left edge's
  x and step; the right edge's: 16.16, signed). Rows y0 .. y1 − 1 become
  spans from min(xl, xr) >> 16 to max(xl, xr) >> 16, clamped to the window
  (`sc_edge_row` in `span_core.h`); an edge that isn't sent again goes on
  from where it got to. TR1: half the FIFO words, and no per-row work on
  the CPU.
- **Per pixel** after `span_core`: the texel from an 8 KB direct-mapped
  texel cache (128 lines of 64 bytes, the index hashed with the tag's low
  bits), the palette, the shading (DSP), and two 64-byte write buffers
  each for the frame and z buffers, written back through the SDRAM
  controller's engine port with byte masks. The z buffer has the frame's
  stride: a pixel's depth sits SPAN_ZB_BASE − SPAN_FB_BASE past it, which
  must be a multiple of 2 KB (the z cache's size; inside the engine z goes
  by its pixel's frame address). Without the depth test z is written only
  when SPAN_ZB_STRIDE isn't 0 (its value is otherwise unused).
- **The depth test** (SPAN_ZTEST): a pixel is drawn, and its depth
  written, only if it's at least as near as the z buffer there (the top
  half of 1/z: bigger is nearer). The z buffer then goes through a z cache
  (32 lines of 64 bytes) instead of the write buffers; while a span is
  drawn, the next span's z lines are fetched (the next command in the
  FIFO). Writing SPAN_FB_BASE or SPAN_ZB_BASE empties the z cache: the CPU
  clears the buffer before each frame, and z written around the cache
  (without the test, or by the CPU) needs one of those writes before the
  next depth-tested span.
- **Busy** covers everything queued, drawing or not yet written back: when
  it drops, all pixels are in SDRAM.

The texel cache suits Quake's surface cache and 64-wide textures (Descent:
under 1% misses); textures read across their rows miss much more (Tomb
Raider's 256-wide pages, which TRX stores as 8 × 8 tiles for it, and
Shock's 128 × 128 floors: 10-40%, measured with OpenLara and Shock).

## Audio

Samples are 32-bit words: left in bits 15:0, right in bits 31:16. Each half
holds 256 samples, 5.33 ms of sound. The engine plays half A, then half B,
and so on; when it moves on from a half it raises that half's interrupt.
To refill the half, the CPU writes the samples to SDRAM, cleans them from
the cache, and writes that half's pointer register, which DMAs the data in.
With AUDIO_CTRL off the engine sends silence.

## Boot

1. **The boot ROM** (`bootrom/`, 2.3 KB of the 3.75 KB before the build
   information) finds the SDRAM's read
   capture point: for each capture cycle and edge (SDRAM_CFG) and every
   fourth of the IODELAYs' 128 steps, it writes a 7 KB pattern, flushes it
   from the data cache, reads it back, and keeps the middle of the longest
   passing run, printing the map on the UART (SDRAM controller, Read
   capture). Its stack sits in cache sets the pattern never touches, so it
   works while the capture is wrong. Why a scan, when the CAS latency is
   set in the mode register (2): the data's round trip, from the FPGA's
   clock pin to the SDRAM (access time up to 6 ns at CL 2) and back to the
   input flop, is close to the 8.33 ns cycle and isn't timed (the SDRAM is
   inside the package), so where it can be caught isn't known in advance.
2. It reads the firmware image's header at `0x100000` in the SPI flash
   (`firmware/m20_image.h`: magic, size, load address, entry, checksum),
   copies the code into SDRAM (`0xF00000`), checks the sum, writes it back
   from the cache and jumps.
3. **The firmware** runs its tests (store widths through the L1, the SD
   card, a cached SDRAM test, code in SDRAM, a benchmark, the interrupts,
   the SPI flash), plays the start-up chime and shows the boot screen: a
   browser of the SD card's (or the flash disk's) `.BIN` programs, and the
   serial loader's prompt.

**The SPI flash** (W25Q64, 8 MB, on the FPGA's MSPI pins 59-62):

| Offset | Contents |
|---|---|
| `0x000000` | the FPGA's bitstream (907,418 bytes, uncompressed), boot ROM included; its 32-bit user code (our builds: the build information id; Gowin's default, older builds: the bitstream's checksum) at `0xDD880`, after command `0x0A` at `0xDD87C`: the boot screen's FPGA row (`firmware/hello.c`) |
| `0x100000` | the firmware image (up to 512 KB) |
| `0x200000` | a FAT disk image (up to 6 MB), read like the SD card when no card answers (`firmware/flashdisk.c`; written by `tools/mkdisk/mkdisk.sh`) |

The flash pins are the configuration pins (`use_mspi_as_gpio`): set
SPI_CTRL bit 4 while using the flash and clear SPI_CTRL when done, so the
pins float. Keep bit 4 set between commands, or CS# rises too slowly on
the pull-ups alone and the flash misses the end of a command.

## SD card

The microSD slot is on pins 81 (CS#/DAT3), 82 (MOSI/CMD), 83 (SCLK), 84
(MISO/DAT0), sharing the SPI master with the flash (SPI_CTRL bit 1 is its
CS). The driver (`firmware/sd.c`) initializes in SPI mode at 400 kHz
(CMD0, CMD8, ACMD41 with CS released between tries, CMD58), then switches
to 15 MHz and, with CMD6, to High Speed at 30 MHz. Test cards: 59.6 GB SDXC, exFAT,
128 KB clusters.

**Reading:** `sd_read()` always uses CMD18 and leaves it running, so a
following read of the next sector carries on and the access latency is
paid once per sequential run; a read elsewhere, a write or `sd_stop()`
ends it with CMD12. **Call `sd_stop()` before using the SPI for anything
else** (the flash) and before starting another program. Data blocks come
in through SPI_STREAM. A 412 KB program reads in about 145 ms (2.9 MB/s).

**Filesystem:** FatFs R0.16 (`firmware/fatfs/`), exFAT, long file names,
read-only unless built with `-DFF_FS_READONLY=0` (the runtime and
`tools/sdput` are: the games write their saves and settings).

**Writing files without taking the card out** (`tools/sdput/`):
`sdput.py` loads `sdput.bin` through the serial loader and talks to it at
921600 baud. The board writes each file with a writable FatFs build,
creating missing directories, reads it back and sends its checksum.

- `sdput.py sync DIR` brings the card up to date with DIR, a card's file
  tree on the PC (`../sdcard/out/card`): as rsync does, by size and time
  (the files sdput writes get the PC file's time); a file of the same size
  with another time is checksummed on the board and only sent if it
  differs. Nothing on the card is deleted.
- On a card shared with the PC XT system (a DOS partition and the m20's
  exFAT one) only the m20's is used: each run prints its sectors, and a
  FAT12/16 volume is refused.
- `sdput.py put LOCAL REMOTE [...]`, `ls [DIR]`, `rm REMOTE [...]`,
  `rawtest` (a write test on the card's last sector, restored after).
- `sdput.py get REMOTE LOCAL [--offset N] [--length N]` copies a file to
  the PC, in 16 KB pieces, each checked and asked for again if it fails
  (the BL616 bridge drops bytes from long streams to the PC; 3000000 baud
  doesn't work in that direction at all). About 78 KB/s.
- `sdput.py alloc [REMOTE [BYTES]]` makes the trap dump file (below).

**Trap dumps.** After a fatal trap's report (`runtime/trap.c`), the
registers (integer and float, mcause/mepc/mtval, the instruction, mstatus,
the clock) and all 8 MB of SDRAM go to `TRAP.BIN` on the card, about 8 s.
The handler writes raw sectors only: `sdput.py alloc` makes the file once,
contiguous, with marks in its first and last sectors, and on a trap the
card is initialised afresh (the trap may have come mid-transfer), FatFs is
asked read-only, on its own mount, where the file starts, and the marks are
checked before anything is written. The header goes last, marked complete
("M20TRAP1"). A trap during the dump, a program on the flash disk, or a
missing or unmarked file: only the report, as before. Then:

    sdput.py get TRAP.BIN trap.bin
    trapdump.py trap.bin ../quake/build-pgo/quake.elf [--mem ADDR LEN] [--image ADDR W H OUT.png]

prints the trap and registers with functions and lines, a backtrace
guessed from return addresses on the stack, and the code and read-only
data in the dumped RAM against the ELF (a word that differs there means
the memory or a fetch was damaged, not the program). A hang without a trap
(the CPU stopped on a memory access) writes nothing.

**Protocol** (`sdput.c`): the loader's frames, each a full 2 KB block.
File data goes in windows of 64 blocks (128 KB): the host sends them back
to back, the board acknowledges each, the host resends what wasn't, then
COMMIT writes the window to the card (with the last block's length) while
the host waits: the UART has a 16-byte FIFO and no interrupt, so the board
can't receive while it writes. **A last window of 5 to 63 blocks is padded
to 64 frames** (COMMIT still writes only the real ones): such windows
wedged the BL616 bridge at their last frame, every time, until a replug.
About 80 KB/s.

## Serial loader

`tools/run.py prog.bin` uploads a program into SDRAM and runs it, then
turns into a terminal (board output to stdout, keys to the board, Ctrl-]
quits). Options: `--listen N` (print the output for N seconds instead),
`--baud` (the transfer rate, default the fastest that works: 3 Mbaud),
`--port`, `--no-reset`, `--addr` (default `0x800000`; the loader takes
programs from `0x800000` up to `0xF00000`).

**Reset.** It first sends `\x1bM9BRESET`. `rtl/uart.v` matches that string
on every received byte, independently of the CPU, and resets the whole
system like the reset button, as long as the UART is at 115200 baud.

**Protocol** (`firmware/loader.h`): the firmware matches `\x1bM9BLOAD` and
a divider byte, answers `READY` and switches rate; frames of up to 2048
bytes with a Fletcher-style checksum follow, answered `K` or `N`; after
the last block the board stops interrupts, audio, video and any SD read,
clears SPAN_ZTEST (which no reset clears), cleans the loaded range from
the cache, runs `fence.i` and jumps (`loader_start`, also used by the boot
screen's browser).

**The BL616** (the board's USB bridge; it emulates an FT2232: interface 0
JTAG, interface 1 the UART on pins 69/70):

- Keep reading the UART until the board is quiet. When a program prints
  and nothing reads the port, the BL616 hangs (UART and JTAG) until the
  board is replugged; end a session with the reset string while still
  reading (`tools/tdrun.py` and `m9bctl.py` do). A run at the wrong baud
  rate defeats the reset, with the same result.
- Only one process may use the port: a leftover reader garbles the
  transfer.
- Two boards report the same USB serial number, so `/dev/serial/by-id`
  can't tell them apart: pin each tool to a port by its USB path
  (`/dev/serial/by-path/`, and `openFPGALoader --busdev-num`).
- Two boards and a monitor on one USB hub dropped the hub when HDMI
  started; give each board its own port.

## Keyboard and mouse over the serial port

A keyboard and mouse on the computer work like USB ones in the boot screen
and the games, over the board's serial port (115200 baud), with the
protocol of the PC XT system for this board: its `tools/remote/remote.py`
shows the board's picture from an HDMI capture device and sends the
window's keys and mouse (`remote.py --size 1280x720` for the m20).

| Bytes | |
|---|---|
| `F5 'K'` + 6 | a USB boot keyboard report: modifiers, 0, up to four keys (HID usages) |
| `F5 'M'` + 3 | a USB boot mouse report: buttons, dx, dy |
| `F5 F5` | one plain `F5` |

All other bytes are the terminal's, as before (keys, `\x1c` screenshots,
the loader's and reset strings). A report's own bytes are never doubled.
The sender repeats the keyboard's report while keys are held: 1.5 s after
the last one they come up.

`firmware/uart_rx.c` decodes it, for the firmware and for each game that
links it. The UART has a 16-byte FIFO and no interrupt, so `runtime/trap.c`
empties it at every audio interrupt (5.3 ms) and vertical blank. The sender
must keep to 16 bytes in that time (`remote.py` sends motion every 8 ms at
most). After an overrun everything up to the next report or a pause is
dropped, so a damaged report isn't taken for typed keys. While a game
loads, before its sound starts, only 16 bytes are kept.

## USB host

Two ports served by one copy of nand2mario's `usb_hid_host` (low speed,
1.5 Mbit/s: HID keyboards, mice and gamepads in boot protocol) on the
12 MHz clock. It enumerates each port's device and then keeps it alive and
polls it, switching between the ports once per millisecond frame.

**Wiring** (LVCMOS33, internal pull-downs): port 0 on pins 41 (D−) and 42
(D+), port 1 on pins 54 (D−) and 56 (D+), the SSPI configuration pins
(`use_sspi_as_gpio`). Fit 15 kΩ resistors from D− and D+ to ground on each
socket, as the USB spec asks of a host: without them a USB/PS-2 combo
keyboard sometimes comes up in PS/2 mode and never answers. Even USB-only
devices attached at power-on didn't come up without them (both lines read
high while the FPGA configures); plugged in later they worked. A low-speed
device pulls D− up, so the pulled-up pin tells which wire is D−
(USB_DEBUG, `tools/usbdiag/usbstate`).

**Registers** (`rtl/usb_port.v`, per port): STATUS (bits 1:0 device type:
0 none, 1 keyboard, 2 mouse, 3 gamepad; bit 2 the core's watchdog; bits
15:8 report count; write bit 0 holds the core in reset), KEYS (report
bytes 4, 3, 2, 0), KEYS2 (byte 5), MOUSE (bytes 2, 1, 0), DEBUG
(connected, host driving, D−, D+, microcode pc), MOUSE_POS (16-bit running
sums of the mouse's motion). Each report sets IRQ bit 3.

**Changes to the upstream core** (`rtl/usb_hid_host.v`, marked `m9b`):

- **Watchdog:** only a reply that has begun counts (a device that never
  answered hung the core for good); it is cleared by the core's reset and
  releases the bus when it fires. On the m20 it also clears the port's
  connected flag, so a device that stops answering without a disconnect
  (no SE0) is enumerated again rather than polled forever (`sim/run_usb.sh`,
  `forget`). It doesn't help at power-on (Wiring).
- **Raw report bytes:** bytes 0-5 of the last report are kept as they
  came, whatever the device, and software decodes them.
- **Smaller:** the 1 ms frame timer is outside, the watchdog counts frames,
  the microcode pc is 10 bits.
- **One engine for both ports:** at each WAIT for the next frame, the
  engine swaps its few live registers with the other port's saved copy; a
  transaction timeout (about 170 µs) sends a port whose device doesn't
  answer back to the start of its program. Tested with `sim/run_usb.sh`
  and on the board.

**Diagnostics** (`tools/usbdiag/`, `make`, then `tools/run.py
tools/usbdiag/build/<name>.bin --listen 10`): `usbstate` (line levels and
the microcode's time per port), `usbbus` (every bus change for 600 ms),
`usbreport` (each report).

## SDRAM controller

`rtl/sdram_ctrl.v`, for the embedded 2M × 32 SDRAM (4 banks × 2048 rows ×
256 columns), on `system_clk`:

- **One clock:** `system_clk` drives the controller and the SDRAM's clock
  pin, with no phase shift; commands and write data leave on its rising
  edge. The pin's routing delays the SDRAM's clock a little, which gives
  writes their margin (`tests/sdram_dumb` showed this works up to 162 MHz).
- **Read capture:** each DQ pin goes through an IODELAY (about 18 ps a
  step, 0..127) into an IDDR, both in its I/O cell, so the read data can
  be sampled on either edge, 0..3 cycles after the earliest, and moved by
  up to about 2.3 ns (SDRAM_CFG). The boot ROM sweeps all of it and keeps
  the middle of the longest passing run, printing the map:
  ```
  sdram: +1.0 ####abb.........................
  sdram: +1.5 ################################
  sdram: +2.0 ................a###############
  sdram: read +1.5, delay 40 (window 128 steps)
  ```
  (at 120 MHz, an 8.33 ns cycle; at 108 MHz on 2026-11-14 the window was
  about 8.4 of the cycle's 9.26 ns).
  The rising edge alone (+1.0, the only one of the four cycles that
  passed) left about 1 ns on the early side, which a warm board lost now
  and then: single bits of fetched instructions read as 0, illegal
  instruction traps.
- **Transfers:** ACTIVE, then 8-word bursts back to back, the last with
  auto-precharge, so no row is left open and a refresh fits between any
  two transfers. Cache lines are 2 bursts, DMA blocks 8.
- **Priorities:** refresh, then cache lines (the CPU is stalled on them),
  then the span engine and DMA blocks, one block at a time so that lines
  get in between.
- The span engine's request toggle goes through a flop before the
  controller uses it, as the bridge's does (Notes).

## Building

Requires a `riscv64-unknown-elf-gcc` toolchain (Ubuntu's
`gcc-riscv64-unknown-elf`, with `picolibc-riscv64-unknown-elf` for the
programs), Python 3, `openFPGALoader`, and the Gowin IDE (Gowin EDA
V1.9.11.03 Education). The scripts find the IDE through `GOWIN_HOME`, the
directory holding `bin/gw_sh` (default `~/gowin/IDE`), and run it through
`tools/gw_sh.sh`. The simulations need Icarus Verilog and take Gowin's
primitives from `$GOWIN_HOME/simlib/`.

```
./build.sh            # boot ROM, firmware, bitstream, then write the flash
./build.sh --build    # build only
./build.sh --flash    # write the existing bitstream and firmware
./build.sh --fw       # rebuild the firmware and write only it (no synthesis)
./build.sh --sram     # load the bitstream into the FPGA only (lost at power-off)
```

Everything goes into the SPI flash over JTAG: the bitstream at 0 (with the
boot ROM inside it) and the firmware image at `0x100000`. The bitstream
doesn't depend on the firmware, so a firmware change needs no synthesis.
With two boards plugged in, pin openFPGALoader to one with `--busdev-num`.

### Build information

Every build writes 256 bytes into the end of the boot ROM, at `0x000F00`
(`bootrom/gen_build_info.py`, run by `bootrom/Makefile`; the layout in
`firmware/m20_build_info.h`): a magic number (`M20I`), a 32-bit id, the
build time, the CPU, SDRAM and pixel clocks, feature bits (FPU, USB host,
span counters), a hash of `rtl/VexiiRiscv.options`, and strings: what it
is, the layout's name and settings, and core's `git describe --dirty`.

- **The id** is a hash of the design's inputs (RTL, pins, constraints,
  build options, the boot ROM's code) and the block's other fields, not the
  build time: the same sources and layout give the same id. It's also the
  bitstream's user code (`impl/build_id.tcl`, sourced by `build.tcl`), so
  the copy in the flash carries it too. The boot screen's FPGA row shows
  the running layout and id, and whether the flash holds the same one; the
  log prints the whole block. A clock that disagrees with
  `firmware/clock.h` shows the row as a warning (the generator also refuses to
  build one).
- **Naming the layout:** `LAYOUT=v9_S_44_1 ./build.sh --build`; without
  it, the name is made from the settings (`44_1_2`: `clk_sys`'s
  multiplier in `top.sdc`, the place and route options). `CORE_REV`
  stands in for `git describe` in copies of core without git.
- **No layout cost:** the boot ROM's contents don't take part in place and
  route. A build with different ROM data placed and routed identically
  (every Fmax, the timing paths, the cell count), so this block, or a
  boot ROM change, needs no new layout search.
- **Limits:** the boot ROM's code must end before `0xF00`
  (`bootrom/link.ld` stops the link otherwise), and it is rebuilt when
  `firmware/clock.h` changes (its timings and messages use `CLOCK_HZ`).

**Before flashing a new design:** the SoC simulation passes
(`sim/run_soc.sh`, also with `FW=fw_span`), timing is met with no negative
slack, and a live game runs for at least 10 minutes on the board (a moving
one: Quake's attract loop, not a timedemo alone). Test every bitstream on
the board: faults here have depended on the layout (Notes).

**Linking:** the firmware (`firmware/link.ld`) runs from `0xF00000` with
its data and stack at `0xFE0000`. Programs link with `runtime/m9b.ld`:
the image from `0x800000`, where the loader puts it and jumps, then
`.data`, `.bss`, the heap, and the stack at the top
(`--defsym=__stack_size=...`). Once a program runs, all of SDRAM is its
own.

## Simulation

- `sim/run_soc.sh`: the whole SoC (`tb_soc.v`) with the boot ROM's
  simulation build, the firmware image in an SPI flash model and an SDRAM
  model: boot, SDRAM through the caches, code in SDRAM, a frame checked
  pixel by pixel, interrupts, byte stores, the SPI flash. `FW=fw_span`
  runs the span engine's test (`IVFLAGS=-DTIMEOUT_NS=120000000`),
  `FW=fw_fpu`/`fw_fpu2` the FPU checks, `fw_ww` partial stores against
  write-backs; `+fst` dumps a waveform; `-DRAM_PROBE` (`sim/ram_probe.v`)
  counts block RAM reads of an address being written.
- `sim/run_span.sh`: `span_core.v` against `firmware/span_core.h` on random
  surfaces and spans.
- `sim/run_trace.sh`: `span_engine.v` (Verilator) on a command trace that
  a program's PC build recorded (TRX: `M20_TRACE=frames`): the cycles it
  takes and where they go (pixels, texel and z misses, write buffers, the
  sequencer), the SDRAM requests by kind, and the frame it drew, to
  compare engine versions bit for bit.
  `sim/spantrace/emu.c` plays the same trace through `firmware/span_emu.c`
  (`gcc -O2 -Ifirmware sim/spantrace/emu.c firmware/span_emu.c`) and
  writes the frame the same way, to compare the emulator with the RTL;
  `sim/spantrace/synth.c` makes random traces for that (unlit surfaces,
  plain spans and texel-0 skipping, which games' traces may not have).
- `sim/run_sd.sh`: the SD driver against an SD card model (SPI mode, High
  Speed, streamed reads, recovery), with board-like pin delays.
- `sim/run_uart_rx.sh`: `firmware/uart_rx.c` on the PC against a model of the
  UART's FIFO: the protocol, its allowed rate, overruns.
- `sim/run_usb.sh`: the USB host core, both ports, against two low-speed
  device models (keyboard + mouse, dead devices, unplug/replug).
- `sim/run_video.sh`: stale (it still names the m9b's HyperRAM files).

## Notes

- **Block RAM: no read and write of the same address.** UG285 forbids it,
  but SpinalHDL's memories assume read-first and VexiiRiscv relies on it
  (a halt doesn't stop a RAM read, so every instruction cache miss reads
  the word its refill is writing). On the GW2AR-18 that damaged bits,
  depending on the layout: traps, wrong `fsqrt` results, instruction words
  a bit off, none of it in simulation. `tools/vexii_safe_ram.py` puts each
  block RAM write through a one-entry pending register (a read of that
  address takes the register), so the ports never meet and the logic sees
  the same thing cycle for cycle. Rerun it after regenerating the CPU, and
  check new block RAMs with `ram_probe`.
- **The span engine's SDRAM request** reached the controller in the same
  clock as its address, unsynchronized; some layouts then wrote to the
  wrong line at 54 MHz and passed at half clock. One flop fixed it.
- **Word writes:** the data L1 writes whole words (`--lsu-l1-word-writes`,
  an option of the fork, made for the GW1NR-9's faulty byte enables). On
  this chip a younger access in the same cycle took the other bytes from a
  read-during-write collision on the RAM, which isn't the old data here;
  the fork's bypass now carries the whole merged word. (Without word writes
  it is stable too, at 6 more BSRAMs.)
- **VexiiRiscv** is resynced to upstream: the older base crashed in a live
  game within minutes (traps at impossible places next to FP
  instructions), passing every simulation. `rtl/VexiiRiscv.options` has
  the generator command and what was tried and not used
  (`--fpu-ignore-subnormal`, performance counters). The fork also has
  `--fpu-relaxed-int` (FP compare, class and `fmv.x.w` writing integers a
  stage later: 1.3 MHz more reported Fmax, 0.3-0.8% slower) and
  `--blackbox-byte-enables`, neither used.
- **Intermittent faults:** a clean run proves little. Compare binaries
  with `cmp` before trusting an A/B, count several runs, use Quake's
  frame-hash timedemo rather than "it ran", and suspect software too:
  timing changes alter which frames get drawn, and a rare geometry bug in
  Quake looked like a video hang.
- **Gowin synthesis quirks:** no forward references to signals or
  `localparam`s; no expressions on primitive ports; functions may only use
  their arguments; an array with byte enables gets one BSRAM per lane.

## Changes to the third-party parts

- **VexiiRiscv:** generated with our options, some added in the fork
  (`--lsu-l1-wishbone-unbuffered`, `--with-rvZicboz`, `--btb-target-width`,
  `--lsu-l1-word-writes` with its bypass fix), then passed through
  `tools/vexii_safe_ram.py` (Notes).
- **HDMI core** (`rtl/hdmi/`): the serializer is Gowin's OSER10 with its
  pixel clock phase-aligned through a CLKDIV, and the TMDS channel encoder
  split into pipeline stages; 1280×720 at 60 Hz.
- **USB host** (`rtl/usb_hid_host.v`, marked `m9b`): see USB host.
- **FatFs:** only its configuration, `firmware/fatfs/ffconf.h`.
- **picolibc's linker script** (`runtime/m9b.ld`): one memory region, the
  8 MB of SDRAM from `0x800000`.

## License

Apache License 2.0 (`LICENSE`), apart from the third-party parts:

| Part | License |
|---|---|
| `rtl/VexiiRiscv.v` | MIT (`rtl/VexiiRiscv.LICENSE`) |
| `rtl/hdmi/` | MIT or Apache 2.0 (`rtl/hdmi/LICENSE-*`) |
| `rtl/usb_hid_host*` | Apache 2.0 (`rtl/usb_hid_host.LICENSE`) |
| `firmware/fatfs/` | FatFs license, BSD-style (`firmware/fatfs/LICENSE.txt`) |
| `firmware/fonts/` | CC0 1.0 (`PixelOperator-LICENSE.txt`) |
| `runtime/m9b.ld` | picolibc's linker script, BSD 3-clause (in the file), changed |
