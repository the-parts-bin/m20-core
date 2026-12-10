// Trap handler (entered through trap_entry.S): emulates misaligned loads
// and stores, which the CPU doesn't do in hardware (picolibc's string
// functions and Doom's WAD structure accesses assume they work); anything
// else is reported and stops the program.
#include <stdint.h>
#include <stdio.h>
#include "m9b_map.h"

uint32_t misaligned_traps;   // count, for the frame-rate report

// PC-sampling profiler: the vertical-blank interrupt (60 Hz) records where
// the program was, in 16-byte buckets over the code (see prof_report()).
#define IRQ_PENDING (*(volatile uint32_t*)(M9B_CTRL + 0x4u))
#define PROF_BASE   M9B_PSRAM_BASE   // where the image starts (m9b.ld)
#ifndef PROF_SIZE
#define PROF_SIZE   0x00080000u   // the code's size, at most (-DPROF_SIZE=... for bigger programs)
#endif
uint16_t prof_hist[PROF_SIZE / 16u];
uint32_t prof_samples, prof_outside;

#ifdef M9B_PROFILE
// Where the program was at the last vertical blank (pc, ra), for a stall
// report (a program's vblank_flip may print them when it shows nothing).
uint32_t m9b_irq_pc, m9b_irq_ra;

// Where the emulated misaligned accesses are (the PC sampler can't see
// them: interrupts are off in here): counts by PC, 64 places at most (a
// new one replaces the least counted). prof_report lists them ("misal").
#define MIS_N 64u
static uint32_t mis_pc[MIS_N], mis_count[MIS_N];

static void note_misaligned(uint32_t pc) {
    uint32_t least = 0;
    for (uint32_t i = 0; i < MIS_N; i++) {
        if (mis_pc[i] == pc) { mis_count[i]++; return; }
        if (mis_count[i] < mis_count[least]) least = i;
    }
    mis_pc[least] = pc;
    mis_count[least] = 1;
}
#endif

#ifdef M9B_PROFILE
// One PC sample (at each vertical blank; -DPROF_ON_AUDIO: at each audio
// half instead, 187.5 per second and not tied to the display's timing,
// which a game's frame loop can be).
static void prof_sample(uint32_t epc, const uint32_t *regs) {
#ifdef PROF_MEMCPY_CALLERS   // =memcpy's size: a sample in memcpy counts at its caller (a leaf: ra holds it)
    { extern char memcpy[]; if (epc - (uint32_t)(uintptr_t)memcpy < (PROF_MEMCPY_CALLERS)) epc = regs[1] - 4u; }
#endif
#ifdef PROF_MEMSET_CALLERS   // =memset's size: the same for memset
    { extern char memset[]; if (epc - (uint32_t)(uintptr_t)memset < (PROF_MEMSET_CALLERS)) epc = regs[1] - 4u; }
#endif
    uint32_t off = epc - PROF_BASE;
    if (off < PROF_SIZE) { if (prof_hist[off / 16u] != 0xFFFFu) prof_hist[off / 16u]++; }
    else prof_outside++;
    prof_samples++;
}
#endif

#ifdef __riscv_flen
// m20 (F extension): the FPU is off at reset (mstatus.FS = 0: every float
// instruction traps as illegal) and picolibc's start-up code leaves it so.
// This turns it on (FS = dirty) and clears fcsr before main.
__attribute__((constructor)) static void fpu_enable(void) {
    asm volatile("csrs mstatus, %0\n\tcsrwi fcsr, 0" :: "r"(3u << 13));
}

// Misaligned flw / fsw are emulated too; the float
// register is picked by number with a switch (it can't be indexed).
#define FR32(m) m(0) m(1) m(2) m(3) m(4) m(5) m(6) m(7) m(8) m(9) m(10) m(11) \
    m(12) m(13) m(14) m(15) m(16) m(17) m(18) m(19) m(20) m(21) m(22) m(23) \
    m(24) m(25) m(26) m(27) m(28) m(29) m(30) m(31)
#define SET_F(n) case n: asm volatile("fmv.w.x f" #n ", %0" :: "r"(v)); break;
#define GET_F(n) case n: asm volatile("fmv.x.w %0, f" #n : "=r"(v)); break;
static void set_freg(uint32_t r, uint32_t v) {
    switch (r) { FR32(SET_F) }
}
static uint32_t get_freg(uint32_t r) {
    uint32_t v = 0;
    switch (r) { FR32(GET_F) }
    return v;
}
#endif

uint32_t *m9b_irq_regs;     // the interrupted registers, for a program's vblank_flip

// Trap dump: after a fatal trap's report, the registers and all 8 MB of
// SDRAM go to TRAP.BIN on the SD card, for tools/trapdump.py. The file is
// made beforehand, contiguous, by tools/sdput/sdput.py alloc, so that this
// only writes raw sectors (sd_write): FatFs is only asked, read-only, where
// the file starts, on a mount of its own (the program's may be what broke).
// Its first and last sectors carry marks (M20TRAP0 / M20TRAPE) that are
// checked before anything is written, so a wrong position writes nothing.
// Layout, 512-byte sectors: 0 the header (struct below; "M20TRAP1" once a
// dump is complete, written last), 1..16384 SDRAM 0x800000..0xFFFFFF, 16385
// the end mark.
#include <string.h>
#include "ff.h"
#include "sd.h"
#include "clock.h"

#define DUMP_NAME     "TRAP.BIN"
#define DUMP_RAM_BASE M9B_PSRAM_BASE
#define DUMP_RAM_SIZE 0x800000u
#define DUMP_SECTORS  (2u + DUMP_RAM_SIZE / 512u)
#define DUMP_CLOCK    (*(volatile uint32_t *)(M9B_TIMING + 0xCu))   // CLOCK_HZ

struct trap_dump_header {      // 512 bytes, little-endian words
    char     magic[8];         // "M20TRAP1"
    uint32_t header_size;      // 512
    uint32_t ram_base, ram_size;
    uint32_t mcause, mepc, mtval, insn, mstatus;
    uint32_t clock, clock_hz;  // CLOCK_CNT at the trap, its rate
    uint32_t fcsr;
    uint32_t x[32];            // x[2]: the trapping sp
    uint32_t f[32];            // float registers' bits (0 without F)
    uint32_t reserved[19];
    char     note[128];        // trap.c's build time
};
_Static_assert(sizeof(struct trap_dump_header) == 512, "trap dump header");

static union { struct trap_dump_header h; uint8_t b[512]; } dump_sec;
static FATFS dump_fs;
static FIL dump_fil;
static int dump_started;
extern int disk_from_flash(void);

static void trap_dump(uint32_t cause, uint32_t epc, uint32_t addr, uint32_t insn,
                      const uint32_t *regs, const uint32_t *fregs, uint32_t fcsr) {
    if (dump_started) {   // a trap while dumping: give up
        printf("trap dump: trapped again while dumping\n");
        return;
    }
    dump_started = 1;
    uint32_t t_trap = DUMP_CLOCK, mstatus;
    asm volatile("csrr %0, mstatus" : "=r"(mstatus));
    if (disk_from_flash()) { printf("trap dump: no SD card in use\n"); return; }
    // The card from scratch: the trap may have come mid-transfer
    sd_info_t info;
    if (sd_init(&info) != 0) { printf("trap dump: the SD card doesn't answer\n"); return; }
    if (f_mount(&dump_fs, "", 1) != FR_OK) { printf("trap dump: can't mount the card\n"); return; }
    if (f_open(&dump_fil, DUMP_NAME, FA_READ) != FR_OK) {
        printf("trap dump: no " DUMP_NAME " on the card (tools/sdput/sdput.py alloc)\n");
        return;
    }
    if (f_size(&dump_fil) != (FSIZE_t)DUMP_SECTORS * 512u || dump_fil.obj.sclust < 2u) {
        printf("trap dump: " DUMP_NAME " has the wrong size\n");
        return;
    }
    uint32_t lba = (uint32_t)dump_fs.database + (uint32_t)dump_fs.csize * (dump_fil.obj.sclust - 2u);
    f_close(&dump_fil);
    if (sd_read(lba + DUMP_SECTORS - 1u, dump_sec.b, 1) || memcmp(dump_sec.b, "M20TRAPE", 8) ||
        sd_read(lba, dump_sec.b, 1) || memcmp(dump_sec.b, "M20TRAP", 7)) {
        printf("trap dump: " DUMP_NAME "'s marks are missing (not contiguous?): nothing written\n");
        return;
    }
    printf("trap dump: writing SDRAM to " DUMP_NAME "...\n");
    uint32_t t0 = DUMP_CLOCK;
    // Marked incomplete first, the header last
    memcpy(dump_sec.h.magic, "M20TRAP0", 8);
    if (sd_write(lba, dump_sec.b, 1)) { printf("trap dump: write failed\n"); return; }
    for (uint32_t off = 0; off < DUMP_RAM_SIZE; off += 64u * 512u)
        if (sd_write(lba + 1u + off / 512u, (const uint8_t *)(uintptr_t)(DUMP_RAM_BASE + off), 64)) {
            printf("trap dump: write failed at %08lx\n", (unsigned long)(DUMP_RAM_BASE + off));
            return;
        }
    memset(dump_sec.b, 0, sizeof dump_sec.b);
    struct trap_dump_header *h = &dump_sec.h;
    memcpy(h->magic, "M20TRAP1", 8);
    h->header_size = 512;
    h->ram_base = DUMP_RAM_BASE;
    h->ram_size = DUMP_RAM_SIZE;
    h->mcause = cause;
    h->mepc = epc;
    h->mtval = addr;
    h->insn = insn;
    h->mstatus = mstatus;
    h->clock = t_trap;
    h->clock_hz = CLOCK_HZ;
    h->fcsr = fcsr;
    for (int i = 1; i < 32; i++) h->x[i] = regs[i];
    for (int i = 0; i < 32; i++) h->f[i] = fregs[i];
    strcpy(h->note, "trap.c built " __DATE__ " " __TIME__);
    if (sd_write(lba, dump_sec.b, 1)) { printf("trap dump: header write failed\n"); return; }
    printf("trap dump: done, %lu ms (tools/trapdump.py)\n",
           (unsigned long)((DUMP_CLOCK - t0) / CLOCK_PER_MS));
}

void trap_handler(uint32_t *regs) {
    uint32_t cause, epc, addr;
    m9b_irq_regs = regs;
    asm volatile("csrr %0, mcause" : "=r"(cause));
    asm volatile("csrr %0, mepc" : "=r"(epc));
    if (cause & 0x80000000u) {                      // interrupt: vblank, audio halves
        uint32_t pending = IRQ_PENDING;
        IRQ_PENDING = pending;
        // The UART's 16 received bytes at most, before the mixing (only in
        // the programs that link firmware/uart_rx.c)
        extern void uart_rx_irq(void) __attribute__((weak));
        if (uart_rx_irq) uart_rx_irq();
        extern void sound_irq(uint32_t pending);   // sound_m9b.c
        sound_irq(pending);
#if defined(M9B_PROFILE) && defined(PROF_ON_AUDIO)
        if (pending & 6u) prof_sample(epc, regs);
#endif
        if (!(pending & 1u)) return;
        extern void vblank_flip(void);   // doomgeneric_m9b.c
#ifdef M9B_PROFILE
        m9b_irq_pc = epc;
        m9b_irq_ra = regs[1];
#endif
        vblank_flip();
#if defined(M9B_PROFILE) && !defined(PROF_ON_AUDIO)
        prof_sample(epc, regs);
#endif
        return;
    }
    asm volatile("csrr %0, mtval" : "=r"(addr));
    uint32_t insn = *(volatile uint32_t *)epc;   // no compressed instructions (rv32im)
    uint32_t op = insn & 0x7Fu, f3 = (insn >> 12) & 7u;
    uint32_t rd = (insn >> 7) & 31u, rs2 = (insn >> 20) & 31u;
    volatile uint8_t *p = (volatile uint8_t *)(uintptr_t)addr;

    if (cause == 4u && op == 0x03u && (f3 == 1u || f3 == 2u || f3 == 5u)) {        // lh, lw, lhu
        uint32_t v = p[0] | (uint32_t)p[1] << 8;
        if (f3 == 2u) v |= (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
        else if (f3 == 1u) v = (uint32_t)(int32_t)(int16_t)v;
        if (rd) regs[rd] = v;
    } else if (cause == 6u && op == 0x23u && (f3 == 1u || f3 == 2u)) {             // sh, sw
        uint32_t v = regs[rs2];
        p[0] = (uint8_t)v;
        p[1] = (uint8_t)(v >> 8);
        if (f3 == 2u) {
            p[2] = (uint8_t)(v >> 16);
            p[3] = (uint8_t)(v >> 24);
        }
#ifdef __riscv_flen
    } else if (cause == 4u && op == 0x07u && f3 == 2u) {                           // flw
        set_freg(rd, p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24);
    } else if (cause == 6u && op == 0x27u && f3 == 2u) {                           // fsw
        uint32_t v = get_freg(rs2);
        p[0] = (uint8_t)v;
        p[1] = (uint8_t)(v >> 8);
        p[2] = (uint8_t)(v >> 16);
        p[3] = (uint8_t)(v >> 24);
#endif
    } else {
        // (the float registers first, before anything here can use them)
        static uint32_t fregs[32];
        uint32_t fcsr = 0;
#ifdef __riscv_flen
        for (uint32_t i = 0; i < 32u; i++) fregs[i] = get_freg(i);
        asm volatile("csrr %0, fcsr" : "=r"(fcsr));
#endif
        printf("\n*** trap: mcause %08lx mepc %08lx mtval %08lx insn %08lx ra %08lx sp %08lx\n",
               (unsigned long)cause, (unsigned long)epc, (unsigned long)addr, (unsigned long)insn,
               (unsigned long)regs[1], (unsigned long)((uintptr_t)regs + 128u));
        for (int i = 1; i < 32; i++)
            printf("x%-2d %08lx%s", i, (unsigned long)regs[i], i % 8 == 7 ? "\n" : "  ");
        printf("\n");
        uint32_t s0 = regs[8] & ~3u;        // (s0: often the structure being worked on)
        if (s0 >= 0x800040u && s0 < 0xFFFF80u)
            for (int i = -16; i < 32; i++)
                printf("%08lx%s", (unsigned long)((volatile uint32_t *)(uintptr_t)s0)[i], (i & 7) == 7 ? "\n" : " ");
#ifndef M20_NO_TRAP_DUMP   // (test builds that may trap: after a dump the card can need a replug)
        trap_dump(cause, epc, addr, insn, regs, fregs, fcsr);
#endif
        for (;;) {
        }
    }
    misaligned_traps++;
#ifdef M9B_PROFILE
    note_misaligned(epc);
#endif
    asm volatile("csrw mepc, %0" :: "r"(epc + 4u));
}

// Prints the PROF_TOP busiest buckets ("prof <address> <samples>"), or
// with PROF_TOP 0 every bucket with samples, in address order (one pass:
// a whole profile, for tools/prof.py to map to functions), and clears the
// histogram.
#ifndef PROF_TOP
#define PROF_TOP 40
#endif
void prof_report(void) {
    printf("prof begin %lu samples (%lu outside the code)\n",
           (unsigned long)prof_samples, (unsigned long)prof_outside);
    if (PROF_TOP == 0)
        for (uint32_t i = 0; i < PROF_SIZE / 16u; i++)
            if (prof_hist[i])
                printf("prof %08lx %lu\n", (unsigned long)(PROF_BASE + i * 16u), (unsigned long)prof_hist[i]);
    for (int k = 0; k < PROF_TOP; k++) {
        uint32_t best = 0, bi = 0;
        for (uint32_t i = 0; i < PROF_SIZE / 16u; i++)
            if (prof_hist[i] > best) { best = prof_hist[i]; bi = i; }
        if (!best) break;
        printf("prof %08lx %lu\n", (unsigned long)(PROF_BASE + bi * 16u), (unsigned long)best);
        prof_hist[bi] = 0;
    }
    for (uint32_t i = 0; i < PROF_SIZE / 16u; i++) prof_hist[i] = 0;
#ifdef M9B_PROFILE
    for (uint32_t i = 0; i < MIS_N; i++)
        if (mis_count[i]) printf("misal %08lx %lu\n", (unsigned long)mis_pc[i], (unsigned long)mis_count[i]);
    for (uint32_t i = 0; i < MIS_N; i++) mis_pc[i] = mis_count[i] = 0;
#endif
    printf("prof end\n");
    prof_samples = prof_outside = 0;
}
