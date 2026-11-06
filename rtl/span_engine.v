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
//      (32 lines of 64 bytes, direct-mapped); its block RAM read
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
// 31:30 pick a sub-command: 00 a span, 01 LIT_A {lshift[28:26],
// th_log2[25:22], tw_log2[21:18], toff[17:9], soff[8:0]}, 10 LIT_B {lit[27],
// lh[26:22], lw[21:17], the lightmap's 64-byte line[16:0]} (taken as
// register writes). LIT_B with lit set loads the lightmap (lw x lh bytes)
// into block RAM first.
//
// The frame buffer is RGB565: every texel goes through the palette (256 x
// RGB888 in block RAM, written through the direct registers 4: its index,
// 5: a colour, the index counting up), and a lit one is shaded by its
// brightness (span_core.h, sc_shade), in two more stages:
//   C  the palette's output; the brightness (128 = 1.0 when unlit or a
//      fullbright colour)
//   E  each channel times the brightness (DSP); saturated and packed into
//      RGB565, the pixel goes into the write buffers
//
// Addresses are SDRAM byte offsets (the CPU's address - 0x800000).
`include "span_core.v"

module span_engine (
  // CPU side (cpu_clk): commands, registers, status
  input  wire        cpu_clk,
  input  wire        cpu_rst,
  input  wire        cmd_we,        // push {cmd_reg, cmd_data}
  input  wire [3:0]  cmd_reg,
  input  wire [31:0] cmd_data,
  output wire        cmd_full,
  input  wire        reg_we,        // the direct registers
  input  wire [2:0]  reg_sel,       // 0 fb base, 1 fb stride, 2 zb base, 3 zb stride (pixels),
                                    // 4 palette index, 5 a palette colour (RGB888)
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
  output reg  [16:0] eng_addr,
  input  wire        eng_ack_toggle,
  output reg  [63:0] eng_rdata,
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
  reg [22:0] fb_base, zb_base;
  reg [9:0]  fb_stride, zb_stride;
  reg [7:0]  pal_wa;
  reg [23:0] pal [0:255];        // the palette, RGB888: block RAM
  wire pal_we = reg_we && reg_sel == 3'd5;
  always @(posedge cpu_clk) begin
    if (reg_we) case (reg_sel)
      3'd0: fb_base <= reg_data[22:0];
      3'd1: fb_stride <= reg_data[9:0];
      3'd2: zb_base <= reg_data[22:0];
      3'd3: zb_stride <= reg_data[9:0];
      3'd4: pal_wa <= reg_data[7:0];
      3'd5: begin pal[pal_wa] <= reg_data[23:0]; pal_wa <= pal_wa + 8'd1; end
      default: ;
    endcase
  end

  // -------------------------------------------------------------------
  // Command processing
  // -------------------------------------------------------------------
  reg [35:0] f_q;          // the FIFO's head, read one clock after rp moves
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
  reg        [3:0]  tw_log2, th_log2;
  reg        [8:0]  soff, toff;
  reg        [2:0]  lshift;
  reg        [4:0]  lw, lh;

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
    .lit(lit), .tw_log2(tw_log2), .th_log2(th_log2), .soff(soff), .toff(toff),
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
  reg  [22:0] next_fb, next_zb;
  reg  [22:0] cur_fb, cur_zb;
  reg         take_next;   // the next pixel is a span's first
  // A span can start while the last one's pixels flow: next_fb/next_zb
  // are held until a span's first pixel has taken them
  reg         next_full;
  wire        next_taken;
  wire [18:0] v_fb = span_v_in * fb_stride;   // (pixels; 2 bytes each, as z)
  wire [18:0] v_zb = span_v_in * zb_stride;
  wire [8:0]  span_v_in = f_q[18:10];
  wire [9:0]  span_u_in = f_q[9:0];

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
    end else begin
      if (next_taken) next_full <= 1'b0;
      // Keep the head read: one entry at a time
      if (!f_valid && !f_pend && !f_empty) begin
        f_q <= fifo[rp[8:0]];
        rp <= rp + 10'd1;
        f_pend <= 1'b1;
      end
      if (f_pend) begin
        f_pend <= 1'b0;
        f_valid <= 1'b1;
      end
      if (f_valid) begin
        if (f_q[35:32] == 4'd0 && f_q[31:30] != 2'd0) begin
          // LIT_A, LIT_B: register writes
          if (drained && !lm_start) begin
            if (f_q[31:30] == 2'd1) begin
              soff <= f_q[8:0]; toff <= f_q[17:9];
              tw_log2 <= f_q[21:18]; th_log2 <= f_q[25:22]; lshift <= f_q[28:26];
            end else begin
              lit <= f_q[27]; lh <= f_q[26:22]; lw <= f_q[21:17]; lm_base <= f_q[16:0];
              lm_start <= f_q[27];
            end
            f_valid <= 1'b0;
          end
        end else if (f_q[35:32] == 4'd0) begin
          // A span: {count[9:0], v[8:0], u[9:0]}
          if (span_ready && !span_valid && !lm_loading && !lm_start && !next_full) begin
            span_valid <= 1'b1;
            next_full <= 1'b1;
            span_u <= span_u_in;
            span_v <= span_v_in;
            span_count <= f_q[28:19];
            next_fb <= fb_base + {3'd0, v_fb, 1'b0} + {12'd0, span_u_in, 1'b0};
            next_zb <= zb_base + {3'd0, v_zb, 1'b0} + {12'd0, span_u_in, 1'b0};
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
  // Texel cache: 32 lines x 64 bytes; data in block RAM as 256 x 64
  // -------------------------------------------------------------------
  reg  [11:0] tag [0:31];      // LUT RAM: written at the refill's end
  reg  [31:0] tag_ok;
  reg  [63:0] tdata [0:255];
  reg  [63:0] tdata_q;

  // Stage T
  reg  [22:0] t_addr;
  reg  [15:0] t_z;
  reg  [22:0] t_fb, t_zb;
  reg  [8:0]  t_scale;
  reg         t_lit;
  wire [4:0]  t_idx = t_addr[10:6];
  wire        t_hit = tag_ok[t_idx] && tag[t_idx] == t_addr[22:11];
  // Stage D
  reg  [2:0]  d_byte;
  reg  [15:0] d_z;
  reg  [22:0] d_fb, d_zb;
  reg  [8:0]  d_scale;
  reg         d_lit;
  wire [7:0]  d_texel = tdata_q >> {d_byte, 3'b000};
  // Stage C
  reg  [15:0] c_z;
  reg  [22:0] c_fb, c_zb;
  reg  [8:0]  c_scale;      // the brightness to use
  reg  [23:0] pal_q;
  // Stage E
  reg  [15:0] e_z;
  reg  [22:0] e_fb, e_zb;
  reg  [16:0] e_r, e_g, e_b;  // channel x brightness
  function [4:0] sat5(input [16:0] p);   // (p >> 7) saturated, top 5 of 8 bits
    sat5 = p[16:15] != 2'd0 ? 5'h1F : p[14:10];
  endfunction
  function [5:0] sat6(input [16:0] p);
    sat6 = p[16:15] != 2'd0 ? 6'h3F : p[14:9];
  endfunction
  wire [15:0] e_pix = {sat5(e_r), sat6(e_g), sat5(e_b)};

  wire wc_ok;                                 // E's pixel can go into the write buffers
  wire stall = (t_valid && !t_hit) || (e_valid && !wc_ok);
  assign cp_ready = !stall;
  assign next_taken = !stall && cp_valid && take_next;

  always @(posedge cpu_clk) begin
    // (All held in a stall: each belongs to the pixel in its stage, and the
    // stage before holds a different pixel.)
    if (!stall) begin
      tdata_q <= tdata[{t_idx, t_addr[5:3]}];
      if (!pal_we) pal_q <= pal[d_texel];   // (written with the engine idle: UG285)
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
      e_z <= c_z;
      e_fb <= c_fb;
      e_zb <= c_zb;
      c_valid <= d_valid;
      c_z <= d_z;
      c_fb <= d_fb;
      c_zb <= d_zb;
      c_scale <= d_lit && d_texel < 8'd224 ? d_scale : 9'd128;
      d_valid <= t_valid;
      d_byte <= t_addr[2:0];
      d_z <= t_z;
      d_fb <= t_fb;
      d_zb <= t_zb;
      d_scale <= t_scale;
      d_lit <= t_lit;
      t_valid <= cp_valid;
      if (cp_valid) begin
        t_addr <= tex_base + {cp_tex[22:0]};
        t_z <= cp_z;
        t_scale <= cp_scale;
        t_lit <= lit;
        t_fb <= take_next ? next_fb : cur_fb;
        t_zb <= take_next ? next_zb : cur_zb;
        cur_fb <= (take_next ? next_fb : cur_fb) + 23'd2;
        cur_zb <= (take_next ? next_zb : cur_zb) + 23'd2;
        take_next <= cp_last;
      end
    end
  end

  // -------------------------------------------------------------------
  // Write buffers: wb[0..1] frame buffer, wb[2..3] z buffer; each a line
  // address, 64 bytes (8 beats of 64 bits, byte lanes) and a byte mask.
  // A buffer is free, active (taking pixels) or queued for write-back.
  // -------------------------------------------------------------------
  // The buffers' data in LUT RAM, by lane so that one pixel writes one
  // lane: 4 lanes of 16 x 16 ({buffer, beat}) each (a pixel and a z value
  // are both 2 bytes)
  reg  [16:0] wline [0:3];
  reg  [63:0] wmask [0:3];
  reg  [1:0]  wst [0:3];        // 0 free, 1 active, 2 queued
  localparam [1:0] W_FREE = 2'd0, W_ACTIVE = 2'd1, W_QUEUED = 2'd2;
  reg         fb_cur, zb_cur;   // the active (or next) buffer of each pair
  reg  [1:0]  m_buf;            // the buffer being written back (below)

  wire [16:0] e_fb_line = e_fb[22:6];
  wire [16:0] e_zb_line = e_zb[22:6];
  wire [1:0]  fbi = {1'b0, fb_cur};
  wire [1:0]  zbi = {1'b1, zb_cur};
  // The pixel can go in if its line is the active buffer's, or that buffer
  // can be queued and the other one is free.
  wire fb_here = wst[fbi] == W_ACTIVE && wline[fbi] == e_fb_line;
  wire zb_here = wst[zbi] == W_ACTIVE && wline[zbi] == e_zb_line;
  wire fb_free = wst[fbi] == W_FREE;
  wire zb_free = wst[zbi] == W_FREE;
  wire fb_swap = wst[fbi] == W_ACTIVE && !fb_here && wst[{1'b0, ~fb_cur}] == W_FREE;
  wire zb_swap = wst[zbi] == W_ACTIVE && !zb_here && wst[{1'b1, ~zb_cur}] == W_FREE;
  assign wc_ok = (fb_here || fb_free || fb_swap) && (zb_here || zb_free || zb_swap);
  wire [1:0]  fb_to = fb_swap ? {1'b0, ~fb_cur} : fbi;   // where E's pixel goes
  wire [1:0]  zb_to = zb_swap ? {1'b1, ~zb_cur} : zbi;
  wire        e_go = e_valid && !stall;

  // Byte writes into the buffers: the frame buffer pixel, the z value
  wire [63:0] fb_q, zb_q;   // the beat being written back, both kinds
  genvar gl;
  generate
    for (gl = 0; gl < 4; gl = gl + 1) begin : fb_lane
      reg [15:0] mem [0:15];
      always @(posedge cpu_clk)
        if (e_go && e_fb[2:1] == gl) mem[{fb_to[0], e_fb[5:3]}] <= e_pix;
      assign fb_q[gl*16 +: 16] = mem[{m_buf[0], vr_addr[2:0]}];
    end
    for (gl = 0; gl < 4; gl = gl + 1) begin : zb_lane
      reg [15:0] mem [0:15];
      always @(posedge cpu_clk)
        if (e_go && e_zb[2:1] == gl) mem[{zb_to[0], e_zb[5:3]}] <= e_z;
      assign zb_q[gl*16 +: 16] = mem[{m_buf[0], vr_addr[2:0]}];
    end
  endgenerate

  // -------------------------------------------------------------------
  // SDRAM requests: one at a time; a refill first, else a queued buffer,
  // else (nothing else to do) the active buffers
  // -------------------------------------------------------------------
  reg        m_busy;          // a request is with the controller
  reg        m_refill;        // it's the texel refill
  reg        m_lm;            // it's a lightmap line
  reg  [16:0] refill_line;
  reg        ack_q;           // the controller's ack, through a flop
  always @(posedge cpu_clk) ack_q <= eng_ack_toggle;
  wire       ack_now = ack_q != m_ack_seen;
  reg        m_ack_seen;
  wire       idle_work = f_empty && !f_valid && !f_pend && core_idle && !span_valid &&
                         !cp_valid && !t_valid && !d_valid && !c_valid && !e_valid && !lm_loading;
  integer i;

  // The queued (or, when idle, active) buffer to write next
  reg  [2:0] wb_pick;   // {found, index}
  always @(*) begin
    wb_pick = 3'b000;
    for (i = 3; i >= 0; i = i - 1)
      if (wst[i] == W_QUEUED || (idle_work && wst[i] == W_ACTIVE)) wb_pick = {1'b1, i[1:0]};
  end

  always @(posedge cpu_clk) begin
    if (cpu_rst) begin
      m_busy <= 1'b0;
      m_ack_seen <= 1'b0;
      eng_req_toggle <= 1'b0;
      refilling <= 1'b0;
      m_lm <= 1'b0;
      lm_left <= 3'd0;
      tag_ok <= 32'd0;
      for (i = 0; i < 4; i = i + 1) wst[i] <= W_FREE;
      fb_cur <= 1'b0;
      zb_cur <= 1'b0;
    end else begin
      if (tex_new) tag_ok <= 32'd0;
      if (lm_start) begin
        lm_left <= (({5'd0, lw} * {5'd0, lh}) + 10'd63) >> 6;   // (<= 6 lines)
        lm_line <= lm_base;
        lm_idx <= 3'd0;
      end

      // E's pixel into the buffers (masks, line, state)
      if (e_go) begin
        if (fb_swap) begin
          wst[fbi] <= W_QUEUED;
          fb_cur <= ~fb_cur;
        end
        if (!fb_here) begin
          wst[fb_to] <= W_ACTIVE;
          wline[fb_to] <= e_fb_line;
          wmask[fb_to] <= 64'd3 << {e_fb[5:1], 1'b0};
        end else begin
          wmask[fb_to] <= wmask[fb_to] | (64'd3 << {e_fb[5:1], 1'b0});
        end
        if (zb_swap) begin
          wst[zbi] <= W_QUEUED;
          zb_cur <= ~zb_cur;
        end
        if (!zb_here) begin
          wst[zb_to] <= W_ACTIVE;
          wline[zb_to] <= e_zb_line;
          wmask[zb_to] <= 64'd3 << {e_zb[5:1], 1'b0};
        end else begin
          wmask[zb_to] <= wmask[zb_to] | (64'd3 << {e_zb[5:1], 1'b0});
        end
      end

      // A request done
      if (m_busy && ack_now) begin
        m_ack_seen <= ack_q;
        m_busy <= 1'b0;
        if (m_lm) begin
          m_lm <= 1'b0;
          lm_left <= lm_left - 3'd1;
          lm_line <= lm_line + 17'd1;
          lm_idx <= lm_idx + 3'd1;
        end else if (m_refill) begin
          tag[refill_line[4:0]] <= refill_line[16:5];
          tag_ok[refill_line[4:0]] <= 1'b1;
          refilling <= 1'b0;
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
          eng_addr <= lm_line;
          eng_req_toggle <= ~eng_req_toggle;
        end else if (t_valid && !t_hit && !refilling) begin
          refilling <= 1'b1;
          refill_line <= t_addr[22:6];
          m_busy <= 1'b1;
          m_refill <= 1'b1;
          eng_write <= 1'b0;
          eng_addr <= t_addr[22:6];
          eng_req_toggle <= ~eng_req_toggle;
        end else if (wb_pick[2] && !e_go) begin
          m_busy <= 1'b1;
          m_refill <= 1'b0;
          m_buf <= wb_pick[1:0];
          wst[wb_pick[1:0]] <= W_QUEUED;
          eng_write <= 1'b1;
          eng_addr <= wline[wb_pick[1:0]];
          eng_req_toggle <= ~eng_req_toggle;
        end
      end
    end
  end

  // The refill's data into the texel cache, and the write-back's data out
  // (registered, a clock after vr_addr, as sdram_ctrl expects)
  always @(posedge sys_clk) begin
    if (vr_write && x_eng && m_refill) tdata[{refill_line[4:0], vr_addr[2:0]}] <= vr_write_data;
    if (vr_write && x_eng && m_lm) lmram[{lm_idx, vr_addr[2:0]}] <= vr_write_data;
    eng_rdata <= m_buf[1] ? zb_q : fb_q;
    eng_rmask <= wmask[m_buf] >> {vr_addr[2:0], 3'b000};
  end

  // -------------------------------------------------------------------
  // Status and counters
  // -------------------------------------------------------------------
  wire bufs_idle = wst[0] == W_FREE && wst[1] == W_FREE && wst[2] == W_FREE && wst[3] == W_FREE;
  wire sys_busy = !(idle_work && bufs_idle && !m_busy);
  assign busy = sys_busy || !f_empty;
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
endmodule
