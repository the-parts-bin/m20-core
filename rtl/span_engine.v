// The span engine: draws Quake's textured spans (D_DrawSpans8 +
// D_DrawZSpans) into the frame and z buffers in SDRAM, from a surface's
// registers and its spans (firmware/span_core.h has the arithmetic,
// span_core.v does it).
//
// Commands: the CPU writes {register, value} pairs into a 512-entry FIFO
// (the write waits while it is full), and the engine takes them in order: a register write waits until the pixels in
// flight are done (so a new surface's registers can't overtake the last
// one's spans), and a span is handed to span_core. The frame and z
// buffers' bases and strides are plain registers, set while idle.
//
// Per pixel, after span_core:
//   T  texel address = tex_base + offset; the texel cache's tag compared
//      (128 lines of 64 bytes, direct-mapped, the index the address's bits
//      12:6 xor 19:13); its block RAM read
//   D  the texel's byte; the palette read
// A texel miss holds T until the line is in (a line read from SDRAM); a
// write buffer that can't take the pixel holds everything. The write buffers: two
// 64-byte lines each for the frame buffer and the z buffer, with byte
// masks; when a pixel lands outside the current line, that line is
// written back (masked, through sdram_ctrl's engine port) and the other
// buffer takes over. When there's nothing left to do, partly filled lines
// are written back too, so idle means everything is in SDRAM.
//
// A new tex_base empties the texel cache (the surface cache is reused),
// unless the surface is lit.
//
// Lit spans (span_core.h, sc_span_lit): the span command's data bits
// 31:30 pick a sub-command: 00 a span, 01 LIT_A {tiled[29], lshift[28:26],
// th_log2[25:22], tw_log2[21:18], toff[17:9], soff[8:0]}, 10 LIT_B
// {palette bank[28], lit[27], lh[26:22], lw[21:17], the lightmap's 64-byte
// line[16:0]} (taken as register writes), 11 EDGE (the edge walk, below).
// LIT_B with lit set loads the lightmap (lw x lh bytes) into block RAM
// first.
//
// The edge walk: EDGE's rows become spans in the engine (a face's rows
// without a command each). It takes the words its header flags, then
// makes the rows y0 .. y1 - 1 one at a time into the FIFO's head (which
// waits for them), as span_core.h's sc_edge_row; an edge not sent again
// goes on from where it got to.
//
// The frame buffer is RGB565: every texel goes through the palette (two
// banks of 256 x RGB888 in block RAM, written through the direct registers
// 4: the index, 0..511, bank 1 from 256; 5: a colour, the index counting
// up; LIT_B picks the bank), and a lit one is shaded by its
// brightness (span_core.h, sc_shade), in two more stages:
//   C  the palette's output; the brightness (128 = 1.0 when unlit or a
//      fullbright colour)
//   E  each channel times the brightness (DSP); saturated and packed into
//      RGB565, the pixel goes into the write buffers
//
// The depth test (direct register 6, bit 0; bit 1 skips texel 0): each
// pixel is drawn, and its depth written, only if its depth (the top half of
// 1/z: bigger is nearer) is at least the z buffer's there (and, with bit 1,
// its texel isn't 0). The z buffer then goes through a cache of 32 lines of
// 64 bytes (direct-mapped; 4 dual-port block RAMs, one per 16-bit lane)
// instead of the z write buffers: port A (sys_clk) takes a line's refill,
// gives a dirty line's write-back and takes the pixels' depths, never two at
// once and never reading what it writes; port B (cpu_clk) reads the depth at
// stage T, except in the lane being written (where the compare forwards the
// value). The compare at D takes the depth of the youngest older pixel that
// writes the same place (C, E, or the two that wrote while it was read),
// else the cache's. A miss at T holds T (the stages after it go on with a
// bubble); a line is replaced once those stages hold no pixel (no older
// pixel can still write the old line), its dirty victim written back first.
// Dirty lines are written back when there's nothing else to do (busy until
// then); writing the z base empties the cache (the CPU clears the buffer
// before each frame). Without the test the z write buffers work as before.
//
// The z prefetch: while a span is drawn, the lines of the next one (the
// FIFO's head) are brought in, when the SDRAM port has nothing more urgent
// (a lightmap, a texel miss, a z miss at T). A victim no pixel in T..zw has
// hit (none of them can still write it) stops being hit at once; dirty, it's
// written back first (as E's depth isn't being written: port A reads it
// out, and E waits meanwhile), then the line is read in. Its beats come every
// other sys_clk edge, so a pixel's depth (held for both edges of its
// cpu_clk cycle) still gets written on one of them.
//
// Addresses are SDRAM byte offsets (the CPU's address - 0x800000).
`include "span_core.v"

// ZB, TB: the z and texel caches' lines, log2; PF 0: no z prefetch
module span_engine #(parameter ZB = 5, parameter TB = 7, parameter PF = 1) (
  // CPU side (cpu_clk): commands, registers, status
  input  wire        cpu_clk,
  input  wire        cpu_rst,
  input  wire        cmd_we,        // push {cmd_reg, cmd_data}
  input  wire [3:0]  cmd_reg,
  input  wire [31:0] cmd_data,
  output wire        cmd_full,
  input  wire        reg_we,        // the direct registers
  input  wire [2:0]  reg_sel,       // 0 fb base, 1 fb stride, 2 zb base, 3 zb stride (pixels),
                                    // 4 palette index, 5 a palette colour (RGB888),
                                    // 6 the depth test (bit 0) and texel 0 skipped (bit 1)
  input  wire [31:0] reg_data,
  output wire        busy,          // anything queued, in flight or unwritten
  output wire [9:0]  fifo_used,
  output reg  [31:0] stat_pixels,   // pixels drawn
  output reg  [31:0] stat_misses,   // texel cache misses
  output reg  [31:0] stat_busy,     // cpu_clk cycles busy

  // SDRAM side: sdram_ctrl's engine port. The engine runs on cpu_clk; only
  // the texel cache's write port and the write-back data register are on
  // system_clk (twice cpu_clk, in phase: the paths between are timed).
  input  wire        sys_clk,
  output reg         eng_req_toggle,
  output reg         eng_write,
  output wire [16:0] eng_addr,
  input  wire        eng_ack_toggle,
  output wire [63:0] eng_rdata,
  output reg  [7:0]  eng_rmask,
  input  wire        vr_write,      // a read's data (while x_eng)
  input  wire        x_eng,
  input  wire [9:0]  vr_addr,
  input  wire [63:0] vr_write_data
);
  // -------------------------------------------------------------------
  // Command FIFO
  // -------------------------------------------------------------------
  reg [35:0] fifo [0:511];
  reg [9:0]  wp = 10'd0, rp = 10'd0;
  assign fifo_used = wp - rp;
  assign cmd_full = fifo_used[9];
  always @(posedge cpu_clk) begin
    if (cpu_rst) wp <= 10'd0;
    else if (cmd_we && !cmd_full) begin
      fifo[wp[8:0]] <= {cmd_reg, cmd_data};
      wp <= wp + 10'd1;
    end
  end

  // Direct registers (steady while used)
  // One stride for both buffers, and one address stream: a pixel's z sits
  // zoff bytes past it (zb_base - fb_base, a multiple of 2 KB, the z
  // cache's size). Inside the engine z goes by its pixel's frame address
  // (the z cache's tags, the z write buffers' lines); zoff is added to a z
  // line as it goes to the SDRAM. So either base written empties the z
  // cache (both are only written while idle: no dirty line). A z stride
  // of 0: no z written.
  reg [22:0] fb_base, zb_base;
  reg [9:0]  fb_stride;
  reg        z_on = 1'b0;
  reg [16:0] zoff_line;
  reg [8:0]  pal_wa;
  reg [23:0] pal [0:511];        // the palettes (2 banks), RGB888: block RAM
  wire pal_we = reg_we && reg_sel == 3'd5;
  reg        ztest = 1'b0, zskip0 = 1'b0;
  reg        zinv;               // a base written: empty the z cache
  always @(posedge cpu_clk) begin
    zinv <= reg_we && (reg_sel == 3'd2 || reg_sel == 3'd0);
    zoff_line <= zb_base[22:6] - fb_base[22:6];
    if (reg_we) case (reg_sel)
      3'd0: fb_base <= reg_data[22:0];
      3'd1: fb_stride <= reg_data[9:0];
      3'd2: zb_base <= reg_data[22:0];
      3'd3: z_on <= reg_data[9:0] != 10'd0;   // (else the same as fb_stride)
      3'd4: pal_wa <= reg_data[8:0];
      3'd5: begin pal[pal_wa] <= reg_data[23:0]; pal_wa <= pal_wa + 9'd1; end
      3'd6: begin ztest <= reg_data[0]; zskip0 <= reg_data[1]; end
      default: ;
    endcase
  end

  // -------------------------------------------------------------------
  // Command processing
  // -------------------------------------------------------------------
  // The head: the FIFO's entry, read one clock after rp moves, or a row
  // the edge walk made. The FIFO's block RAM is read into a register of
  // its own, only when an entry is taken from it (never at the address the
  // CPU may be writing: UG285; a register with two sources let the tools
  // read it every clock, and an empty FIFO's writes were damaged).
  reg [35:0] fifo_q;
  reg [35:0] g_q;          // a row of the edge walk, as a span command
  reg        f_from_fifo;  // the head is fifo_q's
  wire [35:0] f_q = f_from_fifo ? fifo_q : g_q;
  reg        f_valid;      // f_q holds an entry not yet taken
  reg        f_pend;       // a read in flight
  wire       f_empty = rp == wp;

  // Surface registers
  reg        [22:0] tex_base;
  reg        [11:0] tex_w;
  reg        [5:0]  es, et;
  // Registers 3..15 (s0 .. tmax) in a register file (LUT RAM: span_core
  // reads them one at a time, two ports), and zu, read every pixel, as a
  // register too
  reg  [31:0] srf [0:15];
  wire [3:0]  rf_a1, rf_a2;
  wire [31:0] rf_q1 = srf[rf_a1], rf_q2 = srf[rf_a2];
  reg  signed [31:0] zu;
  reg               lit;
  reg               tiled = 1'b0; // LIT_A: the texture in 8 x 8 tiles
  reg        [3:0]  tw_log2, th_log2;
  reg        [8:0]  soff, toff;
  reg        [2:0]  lshift;
  reg        [4:0]  lw, lh;
  reg               pal_bank = 1'b0;   // LIT_B: the palette used

  // The edge walk (EDGE: sub-command 11): its header {L[29], R[28],
  // clip[27], y0[17:9], y1[8:0]} and then the words it flags, in this
  // order: the clip window {clip_r[25:16], clip_l[9:0]}, the left edge's x
  // and step, the right edge's x and step (16.16, signed). The rows y0 ..
  // y1 - 1 are made into spans as span_core.h's sc_edge_row: from min(xl,
  // xr) >> 16 to max(xl, xr) >> 16 (exclusive), clamped to the window, none
  // if empty; then both x step on.
  reg  [4:0]  g_todo;            // the words still to come: clip, xl, dl, xr, dr
  reg  [8:0]  g_y, g_y1;
  reg         g_act;             // rows to make
  reg  signed [31:0] g_xl, g_dl, g_xr, g_dr;
  reg  [9:0]  g_clip_l, g_clip_r;
  // A row worked out (stage 1), waiting for the head
  reg         g1_full;
  reg  signed [15:0] g1_x0, g1_xe;
  reg  [8:0]  g1_y;
  wire        g_lt = g_xl <= g_xr;
  wire signed [15:0] g_a = g_lt ? g_xl[31:16] : g_xr[31:16];
  wire signed [15:0] g_b = g_lt ? g_xr[31:16] : g_xl[31:16];
  wire signed [15:0] g_cl = {6'd0, g_clip_l};
  wire signed [15:0] g_cr = {6'd0, g_clip_r} + 16'sd1;

  // The lightmap: 64 x 64 bits of block RAM (written by the loader on
  // sys_clk, below), read a byte at a time (registered: a clock late)
  reg  [63:0] lmram [0:63];
  wire [8:0]  lm_k;
  reg  [63:0] lm_word;
  reg  [2:0]  lm_byte;
  wire [7:0]  lm_q = lm_word >> {lm_byte, 3'b000};
  reg  [2:0]  lm_left;       // lightmap lines still to load
  reg  [16:0] lm_line;       // the next one
  reg  [16:0] lm_base;       // LIT_B's line
  reg  [2:0]  lm_idx;        // where it goes
  wire        lm_loading = lm_left != 3'd0;
  // (No read during a load: block RAM mustn't read the address it's writing,
  // UG285, and no span runs then.)
  always @(posedge cpu_clk) begin
    if (!lm_loading) lm_word <= lmram[lm_k[8:3]];
    lm_byte <= lm_k[2:0];
  end

  // span_core
  reg         span_valid;
  reg  [9:0]  span_u, span_count;
  reg  [8:0]  span_v;
  wire        span_ready, core_idle;
  wire        cp_valid, cp_last;
  wire        cp_ready;
  wire [23:0] cp_tex;
  wire [8:0]  cp_scale;
  wire [15:0] cp_z;
  span_core core (
    .clk(cpu_clk), .rst(cpu_rst),
    .tex_w(tex_w), .es(es), .et(et),
    .rf_a1(rf_a1), .rf_a2(rf_a2), .rf_q1(rf_q1), .rf_q2(rf_q2), .zu(zu),
    .lit(lit), .tiled(tiled), .tw_log2(tw_log2), .th_log2(th_log2), .soff(soff), .toff(toff),
    .lshift(lshift), .lw(lw), .lm_k(lm_k), .lm_q(lm_q),
    .span_valid(span_valid), .span_u(span_u), .span_v(span_v), .span_count(span_count),
    .span_ready(span_ready), .idle(core_idle),
    .pix_valid(cp_valid), .pix_ready(cp_ready), .pix_tex(cp_tex), .pix_scale(cp_scale), .pix_z(cp_z),
    .pix_last(cp_last)
  );

  // The pixels in flight (stages T, D) and the refill state, for the
  // "drained" test before a register write
  reg  t_valid, d_valid, c_valid, e_valid;
  reg  refilling;
  wire drained = core_idle && !span_valid && !cp_valid && !t_valid && !d_valid && !c_valid &&
                 !e_valid && !refilling && !lm_loading;

  // The next span's buffer addresses, taken by its first pixel
  reg  [22:0] next_fb;
  reg  [22:0] cur_fb;
  reg         take_next;   // the next pixel is a span's first
  // A span can start while the last one's pixels flow: next_fb is held until a span's first pixel has taken them
  reg         next_full;
  wire        next_taken;
  wire [8:0]  span_v_in = f_q[18:10];
  wire [9:0]  span_u_in = f_q[9:0];
  // Worked out from f_q a clock ahead (f_q is steady from the clock after
  // its read until it's taken, so these are ready when f_valid is): the
  // command's kind and a span's buffer addresses (fb/zb base and stride
  // are set while idle)
  reg         fk_lit, fk_span;     // LIT_A/LIT_B; a span
  reg         fk_edge, fk_data;    // an EDGE header; a word it flagged
  reg  [22:0] fq_fb, fq_fe;   // the span's first and last pixel
  wire [18:0] v_fb = span_v_in * fb_stride;   // (pixels; 2 bytes each, as z)
  wire [10:0] span_ue = {1'b0, span_u_in} + {1'b0, f_q[28:19]} - 11'd1;   // its last pixel
  always @(posedge cpu_clk) begin
    // (a flagged word is data, whatever its bits)
    fk_data <= g_todo != 5'd0;
    fk_lit  <= g_todo == 5'd0 && f_q[35:32] == 4'd0 && (f_q[31:30] == 2'd1 || f_q[31:30] == 2'd2);
    fk_span <= g_todo == 5'd0 && f_q[35:32] == 4'd0 && f_q[31:30] == 2'd0;
    fk_edge <= g_todo == 5'd0 && f_q[35:32] == 4'd0 && f_q[31:30] == 2'd3;
    fq_fb <= fb_base + {3'd0, v_fb, 1'b0} + {12'd0, span_u_in, 1'b0};
    fq_fe <= fb_base + {3'd0, v_fb, 1'b0} + {11'd0, span_ue, 1'b0};
  end

  // The FIFO's read: its entry into fifo_q, the clock rp moves on
  wire fifo_rd = !cpu_rst && !f_valid && !f_pend && !g1_full && !g_act && !f_empty;
  always @(posedge cpu_clk)
    if (fifo_rd) fifo_q <= fifo[rp[8:0]];

  reg  tex_new;            // tex_base changed: empty the texel cache
  reg  lm_start;           // LIT_B: load the lightmap

  always @(posedge cpu_clk) begin
    span_valid <= 1'b0;
    tex_new <= 1'b0;
    lm_start <= 1'b0;
    if (cpu_rst) begin
      rp <= 10'd0;
      f_valid <= 1'b0;
      f_pend <= 1'b0;
      next_full <= 1'b0;
      g_todo <= 5'd0;
      g_act <= 1'b0;
      g1_full <= 1'b0;
    end else begin
      if (next_taken) next_full <= 1'b0;
      // The edge walk's rows: one worked out (stage 1) as the last goes to
      // the head
      if (g_act && !g1_full) begin
        g1_x0 <= g_a < g_cl ? g_cl : g_a;
        g1_xe <= g_b > g_cr ? g_cr : g_b;
        g1_y <= g_y;
        g1_full <= 1'b1;
        g_xl <= g_xl + g_dl;
        g_xr <= g_xr + g_dr;
        g_y <= g_y + 9'd1;
        if (g_y + 9'd1 >= g_y1) g_act <= 1'b0;
      end
      // Keep the head read: one entry at a time, the edge walk's rows first
      // (the FIFO waits for them)
      if (!f_valid && !f_pend) begin
        if (g1_full) begin
          if (g1_x0 < g1_xe) begin   // a span {count, v, u}
            g_q <= {4'd0, 3'b000, g1_xe[9:0] - g1_x0[9:0], g1_y, g1_x0[9:0]};
            f_from_fifo <= 1'b0;
            f_pend <= 1'b1;
          end
          g1_full <= 1'b0;
        end else if (fifo_rd) begin   // (fifo_q takes it, below)
          f_from_fifo <= 1'b1;
          rp <= rp + 10'd1;
          f_pend <= 1'b1;
        end
      end
      if (f_pend) begin
        f_pend <= 1'b0;
        f_valid <= 1'b1;
      end
      if (f_valid) begin
        if (fk_data) begin
          // a word EDGE flagged
          if (g_todo[4]) begin
            g_clip_l <= f_q[9:0]; g_clip_r <= f_q[25:16];
            g_todo[4] <= 1'b0;
          end else if (g_todo[3]) begin g_xl <= f_q[31:0]; g_todo[3] <= 1'b0; end
          else if (g_todo[2]) begin g_dl <= f_q[31:0]; g_todo[2] <= 1'b0; end
          else if (g_todo[1]) begin g_xr <= f_q[31:0]; g_todo[1] <= 1'b0; end
          else begin g_dr <= f_q[31:0]; g_todo[0] <= 1'b0; end
          // (the last one: the rows start)
          if ((g_todo & (g_todo - 5'd1)) == 5'd0) g_act <= g_y < g_y1;
          f_valid <= 1'b0;
        end else if (fk_edge) begin
          // EDGE: once the last one's rows are all made
          if (!g_act && !g1_full) begin
            g_todo <= {f_q[27], f_q[29], f_q[29], f_q[28], f_q[28]};
            g_y <= f_q[17:9];
            g_y1 <= f_q[8:0];
            if (f_q[29:27] == 3'd0) g_act <= f_q[17:9] < f_q[8:0];
            f_valid <= 1'b0;
          end
        end else if (fk_lit) begin
          // LIT_A, LIT_B: register writes
          if (drained && !lm_start) begin
            if (f_q[31:30] == 2'd1) begin
              soff <= f_q[8:0]; toff <= f_q[17:9];
              tw_log2 <= f_q[21:18]; th_log2 <= f_q[25:22]; lshift <= f_q[28:26];
              tiled <= f_q[29];
            end else begin
              lit <= f_q[27]; lh <= f_q[26:22]; lw <= f_q[21:17]; lm_base <= f_q[16:0];
              pal_bank <= f_q[28];
              lm_start <= f_q[27];
            end
            f_valid <= 1'b0;
          end
        end else if (fk_span) begin
          // A span: {count[9:0], v[8:0], u[9:0]}
          if (span_ready && !span_valid && !lm_loading && !lm_start && !next_full) begin
            span_valid <= 1'b1;
            next_full <= 1'b1;
            span_u <= span_u_in;
            span_v <= span_v_in;
            span_count <= f_q[28:19];
            next_fb <= fq_fb;
            f_valid <= 1'b0;
          end
        end else if (drained && !lm_start) begin
          case (f_q[35:32])
            4'd1: begin tex_base <= f_q[22:0]; tex_new <= !lit; end
            4'd2: begin tex_w <= f_q[11:0]; es <= f_q[17:12]; et <= f_q[23:18]; end
            default: begin
              srf[f_q[35:32]] <= f_q[31:0];
              if (f_q[35:32] == 4'd10) zu <= f_q[31:0];
            end
          endcase
          f_valid <= 1'b0;
        end
      end
    end
  end

  // -------------------------------------------------------------------
  // Texel cache: TN (128) lines x 64 bytes; data in block RAM as 8*TN x 64
  // -------------------------------------------------------------------
  localparam TN = 1 << TB;
  // Each tag with the epoch it was filled in (LUT RAM, one write port:
  // the refill's end, or the sweep). A texture change moves the epoch on,
  // so every line misses; epochs run 1..15, 0 is "empty": at the wrap
  // from 15 to 1 the sweep writes 0 into every entry (128 clocks, no hits
  // or refills meanwhile), so no line from 15 changes ago hits again.
  reg  [20-TB:0] tag [0:TN-1];      // {epoch, tag}
  reg  [3:0]    cur_ep;
  reg           sw_req, sw_on;      // the sweep wanted, under way
  reg  [TB-1:0] sw_idx;
  wire          sw_busy = sw_req || sw_on;
  reg  [63:0] tdata [0:8*TN-1];
  reg  [63:0] tdata_q;

  // Stage T
  reg  [22:0] t_addr;
  reg  [15:0] t_z;
  reg  [22:0] t_fb;
  reg  [8:0]  t_scale;
  reg         t_lit;
  // (the line's index hashed with the tag's low bits: a 256-wide texture's
  // rows 8 apart don't all share a line; registered with t_addr, so the tag
  // check into the stall starts at a register)
  reg  [TB-1:0] t_idx;
  wire [22:0] t_addr_n = tex_base + {cp_tex[22:0]};
  wire        t_hit = !sw_busy && tag[t_idx] == {cur_ep, t_addr[22:TB+6]};
  // The z cache's tags (LUT RAM), valid and dirty lines; its hit at T
  localparam ZN = 1 << ZB;
  reg  [16-ZB:0] ztag [0:ZN-1];
  reg  [ZN-1:0] zvalid, zdirty;
  wire [ZB-1:0] t_zidx = t_fb[ZB+5:6];   // (z by its pixel's frame address)
  wire        z_hit = zvalid[t_zidx] && ztag[t_zidx] == t_fb[22:ZB+6];
  // Stage D
  reg  [2:0]  d_byte;
  reg  [15:0] d_z;
  reg         dfe_v, dfz_v;   // older pixels' depths written after D's was read
  reg  [15:0] dfe_z, dfz_z;
  reg  [22:0] d_fb;
  reg  [8:0]  d_scale;
  reg         d_lit;
  wire [7:0]  d_texel = tdata_q >> {d_byte, 3'b000};
  // Stage C
  reg         c_keep;       // the pixel is drawn (the depth test, texel 0)
  reg  [15:0] c_z;
  reg  [22:0] c_fb;
  reg  [8:0]  c_scale;      // the brightness to use
  reg  [23:0] pal_q;
  // Stage E
  reg         e_keep;
  reg  [15:0] e_z;
  reg  [22:0] e_fb;
  reg  [16:0] e_r, e_g, e_b;  // channel x brightness
  function [4:0] sat5(input [16:0] p);   // (p >> 7) saturated, top 5 of 8 bits
    sat5 = p[16:15] != 2'd0 ? 5'h1F : p[14:10];
  endfunction
  function [5:0] sat6(input [16:0] p);
    sat6 = p[16:15] != 2'd0 ? 6'h3F : p[14:9];
  endfunction
  wire [15:0] e_pix = {sat5(e_r), sat6(e_g), sat5(e_b)};

  reg         m_zfill, m_zwb; // the SDRAM request is a z line's refill or write-back
  reg  [ZB-1:0] zm_idx;         // its line
  wire wc_ok;                                 // E's pixel can go into the write buffers
  // stall: all held (the write buffers can't take E's pixel); hold_t: T
  // held (a texel or z miss), the stages after it go on with a bubble
  // (and E's depth can't be written while port A reads a dirty line out)
  wire stall = e_valid && (!wc_ok || (ztest && e_keep && m_zwb));
  wire hold_t = t_valid && (!t_hit || (ztest && !z_hit));
  assign cp_ready = !stall && !hold_t;
  assign next_taken = !stall && !hold_t && cp_valid && take_next;

  // The pixel depth being written (port A, the cycle after E): E's when it
  // was kept
  reg         zw_v;
  reg  [22:0] zw_addr;
  reg  [15:0] zw_z;
  // The z cache's data: 4 lanes of 256 x 16 (block RAM), {line, beat}
  wire [ZB+2:0] zb_raddr = t_fb[ZB+5:3];
  wire        t_move = !stall && !hold_t && t_valid;    // T's pixel goes to D
  wire [63:0] zq_b;           // port B: T's depths (all 4 lanes)
  wire [63:0] zq_a;           // port A: a write-back's beat
  // The depth D compares with: the youngest older writer, else the cache
  wire [15:0] d_zram = zq_b >> {d_fb[2:1], 4'd0};   // (a z's offset in its line is its pixel's)
  // (C's and E's addresses matched against D's as the pixels moved in:
  // fwc, fwe)
  reg         fwc, fwe;
  wire [15:0] d_zold = (c_valid && c_keep && fwc) ? c_z :
                       (e_valid && e_keep && fwe) ? e_z :
                       dfe_v ? dfe_z : dfz_v ? dfz_z : d_zram;
  wire        d_keep = (!ztest || d_z >= d_zold) && !(zskip0 && d_texel == 8'd0);

  always @(posedge cpu_clk) begin
    // (All held in a stall: each belongs to the pixel in its stage, and the
    // stage before holds a different pixel.)
    // (The texel line isn't read while T waits for it: the refill is writing
    // it, UG285; D gets a bubble then.)
    if (t_move) tdata_q <= tdata[{t_idx, t_addr[5:3]}];
    if (!stall) begin
      if (!pal_we) pal_q <= pal[{pal_bank, d_texel}];   // (written with the engine idle: UG285)
      e_r <= pal_q[23:16] * c_scale;
      e_g <= pal_q[15:8] * c_scale;
      e_b <= pal_q[7:0] * c_scale;
    end
  end

  always @(posedge cpu_clk) begin
    if (cpu_rst) begin
      t_valid <= 1'b0;
      d_valid <= 1'b0;
      c_valid <= 1'b0;
      e_valid <= 1'b0;
      take_next <= 1'b1;
    end else if (!stall) begin
      e_valid <= c_valid;
      e_keep <= c_keep;
      e_z <= c_z;
      e_fb <= c_fb;
      c_valid <= d_valid;
      c_keep <= d_keep;
      c_z <= d_z;
      c_fb <= d_fb;
      c_scale <= d_lit && d_texel < 8'd224 ? d_scale : 9'd128;
      d_valid <= t_move;
      d_byte <= t_addr[2:0];
      d_z <= t_z;
      d_fb <= t_fb;
      d_scale <= t_scale;
      d_lit <= t_lit;
      // (E's depth is written after this read; zw's is being written now:
      // that lane wasn't read)
      // (the same pixel, the same z: compared by frame address)
      fwc <= d_fb == t_fb;      // D's pixel goes to C, T's to D
      fwe <= c_fb == t_fb;      // C's goes to E
      dfe_v <= ztest && e_valid && e_keep && e_fb == t_fb;
      dfe_z <= e_z;
      dfz_v <= ztest && zw_v && zw_addr == t_fb;
      dfz_z <= zw_z;
      if (!hold_t) t_valid <= cp_valid;
      if (cp_valid && !hold_t) begin
        t_addr <= t_addr_n;
        t_idx <= t_addr_n[TB+5:6] ^ t_addr_n[2*TB+5:TB+6];
        t_z <= cp_z;
        t_scale <= cp_scale;
        t_lit <= lit;
        t_fb <= take_next ? next_fb : cur_fb;
        cur_fb <= (take_next ? next_fb : cur_fb) + 23'd2;
        take_next <= cp_last;
      end
    end
  end

  always @(posedge cpu_clk) begin
    zw_v <= ztest && e_go && e_keep;
    if (e_go) begin
      zw_addr <= e_fb;   // (frame address: its bits ZB+5:0 are the z's)
      zw_z <= e_z;
    end
  end

  // -------------------------------------------------------------------
  // Write buffers: wb[0..1] frame buffer, wb[2..3] z buffer; each a line
  // address, 64 bytes (8 beats of 64 bits, byte lanes) and a mask, a bit
  // per 2-byte pixel (pixels and z values are only ever written whole).
  // A buffer is free, active (taking pixels) or queued for write-back.
  // -------------------------------------------------------------------
  // The buffers' data in LUT RAM, by lane so that one pixel writes one
  // lane: 4 lanes of 16 x 16 ({buffer, beat}) each (a pixel and a z value
  // are both 2 bytes)
  reg  [16:0] wline [0:3];
  reg  [31:0] wmask [0:3];
  reg  [1:0]  wst [0:3];        // 0 free, 1 active, 2 queued
  localparam [1:0] W_FREE = 2'd0, W_ACTIVE = 2'd1, W_QUEUED = 2'd2;
  reg         fb_cur, zb_cur;   // the active (or next) buffer of each pair
  reg  [1:0]  m_buf;            // the buffer being written back (below)

  wire [16:0] e_fb_line = e_fb[22:6];
  wire [1:0]  fbi = {1'b0, fb_cur};
  wire [1:0]  zbi = {1'b1, zb_cur};
  // The pixel can go in if its line is the active buffer's, or that buffer
  // can be queued and the other one is free.
  wire fb_here = wst[fbi] == W_ACTIVE && wline[fbi] == e_fb_line;
  wire zb_here = wst[zbi] == W_ACTIVE && wline[zbi] == e_fb_line;   // (z lines by frame address)
  wire fb_free = wst[fbi] == W_FREE;
  wire zb_free = wst[zbi] == W_FREE;
  wire fb_swap = wst[fbi] == W_ACTIVE && !fb_here && wst[{1'b0, ~fb_cur}] == W_FREE;
  wire zb_swap = wst[zbi] == W_ACTIVE && !zb_here && wst[{1'b1, ~zb_cur}] == W_FREE;
  // (with the depth test the z buffer goes through the z cache, and a
  // pixel not drawn needs no write buffer; nor z, without z)
  assign wc_ok = (!e_keep || fb_here || fb_free || fb_swap) &&
                 (ztest || !z_on || zb_here || zb_free || zb_swap);
  wire [1:0]  fb_to = fb_swap ? {1'b0, ~fb_cur} : fbi;   // where E's pixel goes
  wire [1:0]  zb_to = zb_swap ? {1'b1, ~zb_cur} : zbi;
  wire        e_go = e_valid && !stall;
  wire        e_fbw = e_go && e_keep;    // its pixel into the frame's buffers
  wire        e_zbw = e_go && !ztest && z_on;    // its depth into the z write buffers

  // Byte writes into the buffers: the frame buffer pixel, the z value
  wire [63:0] fb_q, zb_q;   // the beat being written back, both kinds
  genvar gl;
  generate
    for (gl = 0; gl < 4; gl = gl + 1) begin : fb_lane
      reg [15:0] mem [0:15];
      always @(posedge cpu_clk)
        if (e_fbw && e_fb[2:1] == gl) mem[{fb_to[0], e_fb[5:3]}] <= e_pix;
      assign fb_q[gl*16 +: 16] = mem[{m_buf[0], vr_addr[2:0]}];
    end
    for (gl = 0; gl < 4; gl = gl + 1) begin : zb_lane
      reg [15:0] mem [0:15];
      always @(posedge cpu_clk)
        if (e_zbw && e_fb[2:1] == gl) mem[{zb_to[0], e_fb[5:3]}] <= e_z;
      assign zb_q[gl*16 +: 16] = mem[{m_buf[0], vr_addr[2:0]}];
    end
  endgenerate

  // The z cache's lanes. Port A (sys_clk): the refill's beats, else a
  // write-back's reads, else the pixel depth being written (zw: twice, in
  // the cpu_clk cycle; the same value); it doesn't read what it writes.
  // Port B (cpu_clk): the depths at T as T's pixel moves on, not in the
  // lane port A is writing (then D forwards zw's depth: dfz).
  wire        za_beat = m_zfill && vr_write && x_eng;
  wire [ZB+2:0] za_addr = (za_beat || m_zwb) ? {zm_idx, vr_addr[2:0]} : zw_addr[ZB+5:3];
  generate
    for (gl = 0; gl < 4; gl = gl + 1) begin : z_lane
      reg [15:0] zmem [0:8*ZN-1];
      reg [15:0] qa, qb;
      wire we_a = za_beat || (zw_v && !m_zwb && zw_addr[2:1] == gl);
      wire [15:0] wd_a = za_beat ? vr_write_data[gl*16 +: 16] : zw_z;
      always @(posedge sys_clk) begin
        if (we_a) zmem[za_addr] <= wd_a;
        else qa <= zmem[za_addr];
      end
      wire ce_b = t_move && ztest && !(zw_v && zw_addr[ZB+5:3] == zb_raddr && zw_addr[2:1] == gl);
      always @(posedge cpu_clk)
        if (ce_b) qb <= zmem[zb_raddr];
      assign zq_a[gl*16 +: 16] = qa;
      assign zq_b[gl*16 +: 16] = qb;
    end
  endgenerate

  // -------------------------------------------------------------------
  // SDRAM requests: one at a time; a refill first, else a queued buffer,
  // else (nothing else to do) the active buffers
  // -------------------------------------------------------------------
  reg        m_busy;          // a request is with the controller
  // Its line: a z line goes by its pixels' frame line inside the engine,
  // zoff_line on as it goes out (the controller takes eng_addr a few
  // clocks after the request's toggle)
  reg  [16:0] eng_line;
  reg        eng_z;
  assign eng_addr = eng_line + (eng_z ? zoff_line : 17'd0);
  reg        m_refill;        // it's the texel refill
  reg        m_lm;            // it's a lightmap line
  reg  [16:0] refill_line;
  wire [TB-1:0] refill_idx = refill_line[TB-1:0] ^ refill_line[2*TB-1:TB];   // (t_idx's hash)
  reg        ack_q;           // the controller's ack, through a flop
  always @(posedge cpu_clk) ack_q <= eng_ack_toggle;
  wire       ack_now = ack_q != m_ack_seen;
  reg        m_ack_seen;
  wire       idle_work = f_empty && !f_valid && !f_pend && !g_act && !g1_full && g_todo == 5'd0 &&
                         core_idle && !span_valid &&
                         !cp_valid && !t_valid && !d_valid && !c_valid && !e_valid && !lm_loading;
  integer i;

  // The queued (or, when idle, active) buffer to write next
  reg  [2:0] wb_pick;   // {found, index}
  always @(*) begin
    wb_pick = 3'b000;
    for (i = 3; i >= 0; i = i - 1)
      if (wst[i] == W_QUEUED || (idle_work && wst[i] == W_ACTIVE)) wb_pick = {1'b1, i[1:0]};
  end
  // T's z line, once no stage after it holds a pixel (none can still write
  // the line it replaces); and, with nothing else to do, a dirty line
  wire       z_need = t_valid && ztest && !z_hit && !d_valid && !c_valid && !e_valid && !zw_v;
  reg  [ZB:0] zd_pick;   // {found, index}
  always @(*) begin
    zd_pick = 0;
    for (i = ZN-1; i >= 0; i = i - 1)
      if (zdirty[i]) zd_pick = {1'b1, i[ZB-1:0]};
  end
  reg  [16-ZB:0] zm_tag;   // the refill's tag
  // z prefetch: the lines of the span at the FIFO's head
  reg  [16:0] pf_line, pf_last;
  reg         pf_loaded;           // the head's range taken
  wire        pf_act = PF != 0 && ztest && pf_line <= pf_last;
  wire [ZB-1:0] pf_idx = pf_line[ZB-1:0];
  wire        pf_hit = zvalid[pf_idx] && ztag[pf_idx] == pf_line[16:ZB];
  // (not a line a pixel in T..zw has hit and may still write)
  wire        pf_busy = (t_valid && t_zidx == pf_idx) || (d_valid && d_fb[ZB+5:6] == pf_idx) ||
                        (c_valid && c_fb[ZB+5:6] == pf_idx) || (e_valid && e_fb[ZB+5:6] == pf_idx) ||
                        (zw_v && zw_addr[ZB+5:6] == pf_idx);
  // (a dirty victim's write-back takes port A: not as E's depth goes to zw)
  wire        pf_wb = zvalid[pf_idx] && zdirty[pf_idx];
  wire        pf_go = pf_act && !pf_hit && !pf_busy && !zw_v && !idle_work &&
                      !(pf_wb && e_valid && e_keep);

  always @(posedge cpu_clk) begin
    if (cpu_rst) begin
      m_busy <= 1'b0;
      m_ack_seen <= 1'b0;
      eng_req_toggle <= 1'b0;
      refilling <= 1'b0;
      m_lm <= 1'b0;
      lm_left <= 3'd0;
      cur_ep <= 4'd1;
      sw_req <= 1'b1;   // (the tag RAM starts with anything in it)
      sw_on <= 1'b0;
      zvalid <= 0;
      zdirty <= 0;
      pf_line <= 17'd1;
      pf_last <= 17'd0;
      pf_loaded <= 1'b0;
      m_zfill <= 1'b0;
      m_zwb <= 1'b0;
      for (i = 0; i < 4; i = i + 1) wst[i] <= W_FREE;
      fb_cur <= 1'b0;
      zb_cur <= 1'b0;
    end else begin
      if (tex_new) begin
        cur_ep <= cur_ep == 4'd15 ? 4'd1 : cur_ep + 4'd1;
        if (cur_ep == 4'd15) sw_req <= 1'b1;
      end
      // (a refill under way ends first: the write port is shared)
      if (sw_on) begin
        sw_idx <= sw_idx + 1'b1;
        if (&sw_idx) sw_on <= 1'b0;
      end else if (sw_req && !refilling && !(tex_new && cur_ep == 4'd15)) begin
        sw_req <= 1'b0;
        sw_on <= 1'b1;
        sw_idx <= 0;
      end
      if (zinv) begin
        zvalid <= 0;
        zdirty <= 0;
        pf_line <= 17'd1;
        pf_last <= 17'd0;
      end
      if (zw_v) zdirty[zw_addr[ZB+5:6]] <= 1'b1;
      // the prefetch's range: the head's span once the last range is done
      if (!f_valid) pf_loaded <= 1'b0;
      else if (fk_span && !pf_loaded && !pf_act) begin
        pf_line <= fq_fb[22:6];
        pf_last <= fq_fe[22:6];
        pf_loaded <= 1'b1;
      end
      if (pf_act && pf_hit) pf_line <= pf_line + 17'd1;
      if (lm_start) begin
        lm_left <= (({5'd0, lw} * {5'd0, lh}) + 10'd63) >> 6;   // (<= 6 lines)
        lm_line <= lm_base;
        lm_idx <= 3'd0;
      end

      // E's pixel into the buffers (masks, line, state): the frame's when
      // it's drawn, the z write buffers' without the depth test
      if (e_fbw) begin
        if (fb_swap) begin
          wst[fbi] <= W_QUEUED;
          fb_cur <= ~fb_cur;
        end
        if (!fb_here) begin
          wst[fb_to] <= W_ACTIVE;
          wline[fb_to] <= e_fb_line;
          wmask[fb_to] <= 32'd1 << e_fb[5:1];
        end else begin
          wmask[fb_to] <= wmask[fb_to] | (32'd1 << e_fb[5:1]);
        end
      end
      if (e_zbw) begin
        if (zb_swap) begin
          wst[zbi] <= W_QUEUED;
          zb_cur <= ~zb_cur;
        end
        if (!zb_here) begin
          wst[zb_to] <= W_ACTIVE;
          wline[zb_to] <= e_fb_line;
          wmask[zb_to] <= 32'd1 << e_fb[5:1];
        end else begin
          wmask[zb_to] <= wmask[zb_to] | (32'd1 << e_fb[5:1]);
        end
      end

      // A request done
      if (m_busy && ack_now) begin
        m_ack_seen <= ack_q;
        m_busy <= 1'b0;
        if (m_zfill) begin
          m_zfill <= 1'b0;
          ztag[zm_idx] <= zm_tag;
          zvalid[zm_idx] <= 1'b1;
          zdirty[zm_idx] <= 1'b0;
        end else if (m_zwb) begin
          m_zwb <= 1'b0;
          zdirty[zm_idx] <= 1'b0;
        end else if (m_lm) begin
          m_lm <= 1'b0;
          lm_left <= lm_left - 3'd1;
          lm_line <= lm_line + 17'd1;
          lm_idx <= lm_idx + 3'd1;
        end else if (m_refill) begin
          refilling <= 1'b0;   // (its tag written below)
        end else begin
          wst[m_buf] <= W_FREE;
        end
      end else if (!m_busy && !lm_start) begin
        // A new one
        if (lm_loading) begin
          m_busy <= 1'b1;
          m_lm <= 1'b1;
          m_refill <= 1'b0;
          eng_write <= 1'b0;
          eng_line <= lm_line; eng_z <= 1'b0;
          eng_req_toggle <= ~eng_req_toggle;
        end else if (t_valid && !t_hit && !refilling && !sw_busy) begin
          refilling <= 1'b1;
          refill_line <= t_addr[22:6];
          m_busy <= 1'b1;
          m_refill <= 1'b1;
          eng_write <= 1'b0;
          eng_line <= t_addr[22:6]; eng_z <= 1'b0;
          eng_req_toggle <= ~eng_req_toggle;
        end else if (z_need) begin
          // T's z line: its dirty victim written back first
          m_busy <= 1'b1;
          m_refill <= 1'b0;
          zm_idx <= t_zidx;
          if (zvalid[t_zidx] && zdirty[t_zidx]) begin
            m_zwb <= 1'b1;
            eng_write <= 1'b1;
            eng_line <= {ztag[t_zidx], t_zidx}; eng_z <= 1'b1;
          end else begin
            m_zfill <= 1'b1;
            zm_tag <= t_fb[22:ZB+6];
            eng_write <= 1'b0;
            eng_line <= t_fb[22:6]; eng_z <= 1'b1;
          end
          eng_req_toggle <= ~eng_req_toggle;
        end else if (pf_go) begin
          // a prefetch: the line's dirty victim written back first; the
          // victim no longer hit from here
          m_busy <= 1'b1;
          m_refill <= 1'b0;
          zm_idx <= pf_idx;
          zvalid[pf_idx] <= 1'b0;
          if (zvalid[pf_idx] && zdirty[pf_idx]) begin
            m_zwb <= 1'b1;
            eng_write <= 1'b1;
            eng_line <= {ztag[pf_idx], pf_idx}; eng_z <= 1'b1;
          end else begin
            m_zfill <= 1'b1;
            zm_tag <= pf_line[16:ZB];
            eng_write <= 1'b0;
            eng_line <= pf_line; eng_z <= 1'b1;
          end
          eng_req_toggle <= ~eng_req_toggle;
        end else if (idle_work && zd_pick[ZB] && !zw_v) begin
          // a dirty line, with nothing else to do
          m_busy <= 1'b1;
          m_refill <= 1'b0;
          m_zwb <= 1'b1;
          zm_idx <= zd_pick[ZB-1:0];
          eng_write <= 1'b1;
          eng_line <= {ztag[zd_pick[ZB-1:0]], zd_pick[ZB-1:0]}; eng_z <= 1'b1;
          eng_req_toggle <= ~eng_req_toggle;
        end else if (wb_pick[2] && !e_go) begin
          m_busy <= 1'b1;
          m_refill <= 1'b0;
          m_buf <= wb_pick[1:0];
          wst[wb_pick[1:0]] <= W_QUEUED;
          eng_write <= 1'b1;
          eng_line <= wline[wb_pick[1:0]]; eng_z <= wb_pick[1];   // (wb[2..3]: z)
          eng_req_toggle <= ~eng_req_toggle;
        end
      end
    end
  end

  // The tag RAM's write port: the refill's end (its line, this epoch) or
  // the sweep (empty)
  wire          refill_done = !cpu_rst && m_busy && ack_now && !m_zfill && !m_zwb && !m_lm && m_refill;
  always @(posedge cpu_clk)
    if (sw_on || refill_done)
      tag[sw_on ? sw_idx : refill_idx] <= sw_on ? {(21-TB){1'b0}} : {cur_ep, refill_line[16:TB]};

  // The refill's data into the texel cache, and the write-back's data out
  // (registered, a clock after vr_addr, as sdram_ctrl expects)
  reg  [63:0] wb_rdata;
  wire [3:0]  wb_pmask = wmask[m_buf] >> {vr_addr[2:0], 2'b00};   // the beat's 4 pixels
  always @(posedge sys_clk) begin
    if (vr_write && x_eng && m_refill) tdata[{refill_idx, vr_addr[2:0]}] <= vr_write_data;
    if (vr_write && x_eng && m_lm) lmram[{lm_idx, vr_addr[2:0]}] <= vr_write_data;
    wb_rdata <= m_buf[1] ? zb_q : fb_q;
    eng_rmask <= m_zwb ? 8'hFF : {{2{wb_pmask[3]}}, {2{wb_pmask[2]}}, {2{wb_pmask[1]}}, {2{wb_pmask[0]}}};
  end
  // (a z line's beat comes from the cache's port A, registered there)
  assign eng_rdata = m_zwb ? zq_a : wb_rdata;

  // -------------------------------------------------------------------
  // Status and counters
  // -------------------------------------------------------------------
  wire bufs_idle = wst[0] == W_FREE && wst[1] == W_FREE && wst[2] == W_FREE && wst[3] == W_FREE &&
                   zdirty == 0 && !zw_v;
  wire sys_busy = !(idle_work && bufs_idle && !m_busy);
  assign busy = sys_busy || !f_empty;
  // (the counters are always built; define SPAN_STATS_NEVER to leave
  // them out, and they read 0)
`ifndef SPAN_STATS_NEVER
  always @(posedge cpu_clk) begin
    if (cpu_rst) begin
      stat_pixels <= 32'd0;
      stat_misses <= 32'd0;
      stat_busy <= 32'd0;
    end else begin
      if (e_go) stat_pixels <= stat_pixels + 32'd1;
      if (!m_busy && t_valid && !t_hit && !refilling) stat_misses <= stat_misses + 32'd1;
      if (sys_busy) stat_busy <= stat_busy + 32'd1;
    end
  end
`else
  always @(posedge cpu_clk) begin
    stat_pixels <= 32'd0;
    stat_misses <= 32'd0;
    stat_busy <= 32'd0;
  end
`endif
endmodule
