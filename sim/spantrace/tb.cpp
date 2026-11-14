// span_engine on a host trace (TRX s_hwr_span.h, M20_TRACE): cycle counts
// and where they go. SDRAM: a line responder, LAT sys clocks from the
// request to the first beat, a 64-bit beat every 2 sys clocks.
#include "Vspan_engine.h"
#include "Vspan_engine___024root.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <vector>
#include <string>

static uint8_t mem[8 << 20];
static uint8_t touched[1 << 17];
static uint64_t nreq[4][2], zfirst;   // fb, z, tex, lm x read, write

#define R(x) (top->rootp->span_engine__DOT__##x)

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "tb TRACE [LAT] [FBOUT]\n"); return 1; }
    int LAT = argc > 2 ? atoi(argv[2]) : 14;
    FILE *f = fopen(argv[1], "rb");
    std::vector<uint32_t> tr;
    { uint32_t w; while (fread(&w, 4, 1, f) == 1) tr.push_back(w); }
    fclose(f);
    Verilated::commandArgs(argc, argv);
    Vspan_engine *top = new Vspan_engine;
    // Memory records first (all of them: the lightmaps' ring slots are
    // written once per frame)
    std::vector<uint32_t> cmd;   // {kind, reg, val}
    for (size_t i = 0; i < tr.size();) {
        uint32_t t = tr[i];
        if (t == 2) { memcpy(mem + tr[i + 1], &tr[i + 2], 64); i += 18; continue; }
        cmd.push_back(t); cmd.push_back(tr[i + 1]); cmd.push_back(tr[i + 2]);
        i += 3;
    }
    top->cpu_rst = 1; top->cmd_we = 0; top->reg_we = 0;
    top->vr_write = 0; top->x_eng = 0; top->eng_ack_toggle = 0;
    // one cpu clock = two sys clocks (in phase)
    uint64_t cyc = 0;
    // SDRAM state (sys clock)
    int s_state = 0, s_cnt = 0, s_beat = 0; uint8_t req_s = 0, ack = 0;
    uint32_t s_line = 0; bool s_wr = false;
    auto sys_tick = [&](bool cpu_edge) {
        // drive inputs for this sys edge from the model
        top->sys_clk = 1;
        if (cpu_edge) top->cpu_clk = 1;
        top->eval();
        // model, after the edge
        uint8_t rq = top->eng_req_toggle;
        top->vr_write = 0;
        switch (s_state) {
        case 0:
            if (req_s != ack) { s_state = 1; s_cnt = LAT; s_line = top->eng_addr; s_wr = top->eng_write; s_beat = 0;
                uint32_t a = s_line * 64; int r = a < 0x80000 ? 0 : a < 0x100000 ? 1 : a < 0x500000 ? 2 : 3; nreq[r][s_wr]++;
                if (r == 1 && !s_wr && !touched[s_line]) zfirst++;
                touched[s_line] = 1; }
            break;
        case 1:
            if (--s_cnt <= 0) { s_state = 2; s_cnt = 0; top->x_eng = 1; top->vr_addr = 0; }
            break;
        case 2:
            if (!s_wr) {
                if ((s_cnt & 1) == 1) {
                    top->vr_write = 1; top->vr_addr = s_beat;
                    memcpy(&top->vr_write_data, mem + s_line * 64 + s_beat * 8, 8);
                    if (++s_beat == 8) s_state = 3;
                }
            } else {
                // vr_addr = beat b (s_cnt 2b); its data registered at the
                // next edge, taken at s_cnt 2b + 1
                int b = s_cnt / 2;
                if ((s_cnt & 1) == 0) top->vr_addr = b;
                else {
                    uint64_t d = top->eng_rdata; uint8_t m = top->eng_rmask;
                    for (int k = 0; k < 8; k++) if (m >> k & 1) mem[s_line * 64 + b * 8 + k] = d >> (8 * k);
                    if (b == 7) { s_state = 3; s_cnt++; break; }
                }
            }
            s_cnt++;
            break;
        case 3:
            top->x_eng = 0; ack ^= 1; top->eng_ack_toggle = ack; s_state = 4; s_cnt = 2;
            break;
        case 4:
            if (--s_cnt <= 0) s_state = 0;
            break;
        }
        req_s = rq;
        top->sys_clk = 0;
        if (cpu_edge) top->cpu_clk = 0;
        top->eval();
    };
    // write side: vr_addr starts at beat 0 when the transfer starts
    auto cpu_tick = [&]() { sys_tick(true); sys_tick(false); cyc++; };
    for (int i = 0; i < 4; i++) cpu_tick();
    top->cpu_rst = 0;
    cpu_tick();

    // categories
    enum { C_PIX, C_TEX, C_Z, C_WB, C_SEQ, C_DRAIN, C_LM, C_IDLE, C_WAIT, C_N };
    const char *cn[] = { "pixel", "texel miss", "z miss", "write buf", "sequencer", "drain", "lightmap", "idle", "cpu wait" };
    uint64_t cat[C_N] = { 0 };
    uint64_t t_reg_wait = 0;
    size_t ci = 0;
    uint64_t zmc = 0, zfc = 0, zwc = 0, wbc = 0, mbc = 0;
    uint64_t t_start = cyc;
    while (ci < cmd.size() || top->busy) {
        top->cmd_we = 0; top->reg_we = 0;
        bool waiting = false;
        if (ci < cmd.size()) {
            uint32_t k = cmd[ci], r = cmd[ci + 1], v = cmd[ci + 2];
            if (k == 0) {
                if (!top->cmd_full) { top->cmd_we = 1; top->cmd_reg = r; top->cmd_data = v; ci += 3; }
            } else if (k == 1) {
                if (!top->busy) { top->reg_we = 1; top->reg_sel = (((r + 16) >> 1) & 4) | ((r + 16) & 3); top->reg_data = v; ci += 3; }
                else waiting = true;
            } else {
                if (!top->busy) ci += 3; else waiting = true;
            }
        }
        // classify this cycle (before the edge)
        int c;
        bool pix = R(cp_valid) && R(cp_ready);
        bool hold = R(t_valid) && !R(stall) && !(R(cp_ready));
        if (pix) c = C_PIX;
        else if (R(stall)) c = C_WB;
        else if (R(t_valid) && !R(t_hit)) c = C_TEX;
        else if (R(t_valid) && R(ztest) && !R(z_hit)) c = C_Z;
        else if (R(lm_loading) || R(lm_start)) c = C_LM;
        else if (!R(core_idle) || R(span_valid)) c = C_SEQ;
        else if (R(f_valid) && !R(fk_span) && !R(drained)) c = C_DRAIN;
        else if (waiting) c = C_WAIT;
        else c = C_IDLE;
        (void)hold;
        if (R(t_valid) && R(ztest) && !R(z_hit)) zmc++;
        if (R(m_zfill) && R(m_busy)) zfc++;
        if (R(m_zwb) && R(m_busy)) zwc++;
        if (R(m_busy) && !R(m_zfill) && !R(m_zwb) && !R(m_lm) && !R(m_refill)) wbc++;
        if (R(m_busy)) mbc++;
        cat[c]++;
        cpu_tick();
        if (cyc - t_start > 20000000) { fprintf(stderr, "timeout\n"); break; }
    }
    uint64_t tot = cyc - t_start;
    printf("%s LAT %d: %llu cycles (%.2f ms at 54 MHz), pixels %u, misses %u\n", argv[1], LAT,
           (unsigned long long)tot, tot / 54e3, R(stat_pixels) ? top->stat_pixels : 0, top->stat_misses);
    for (int i = 0; i < C_N; i++) printf("  %-11s %9llu %5.1f%%\n", cn[i], (unsigned long long)cat[i], 100.0 * cat[i] / tot);
    printf("  z not hit %llu, z fill busy %llu, z wb busy %llu, fb wb busy %llu, sdram busy %llu\n", (unsigned long long)zmc, (unsigned long long)zfc, (unsigned long long)zwc, (unsigned long long)wbc, (unsigned long long)mbc);
    printf("  requests: fb w %llu, z r %llu (first %llu) w %llu, tex r %llu, lm r %llu\n", (unsigned long long)nreq[0][1], (unsigned long long)nreq[1][0], (unsigned long long)zfirst, (unsigned long long)nreq[1][1], (unsigned long long)nreq[2][0], (unsigned long long)nreq[3][0]);
    if (argc > 3) {
        FILE *o = fopen(argv[3], "wb");
        fprintf(o, "P6\n640 360\n255\n");
        for (int i = 0; i < 640 * 360; i++) {
            uint16_t p = mem[i * 2] | mem[i * 2 + 1] << 8;
            uint8_t rgb[3] = { (uint8_t)((p >> 11) << 3), (uint8_t)(((p >> 5) & 63) << 2), (uint8_t)((p & 31) << 3) };
            fwrite(rgb, 1, 3, o);
        }
        fclose(o);
        std::string zn = std::string(argv[3]) + ".z";
        FILE *z = fopen(zn.c_str(), "wb");
        fwrite(mem + 0x80000, 1, 640 * 360 * 2, z);
        fclose(z);
    }
    delete top;
    return 0;
}
