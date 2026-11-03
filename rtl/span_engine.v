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
//   D  the texel's byte; the pixel and its 16-bit z go into write buffers
// A texel miss holds T until the line is in (a line read from SDRAM); a
// write buffer that can't take the pixel holds D. The write buffers: two
// 64-byte lines each for the frame buffer and the z buffer, with byte
// masks; when a pixel lands outside the current line, that line is
// written back (masked, through sdram_ctrl's engine port) and the other
// buffer takes over. When there's nothing left to do, partly filled lines
// are written back too, so idle means everything is in SDRAM.
//
// A new tex_base empties the texel cache (the surface cache is reused).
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
  input  wire [1:0]  reg_sel,       // 0 fb base, 1 fb stride, 2 zb base, 3 zb stride (pixels)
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
  always @(posedge cpu_clk) begin
    if (reg_we) case (reg_sel)
      2'd0: fb_base <= reg_data[22:0];
      2'd1: fb_stride <= reg_data[9:0];
      2'd2: zb_base <= reg_data[22:0];
      default: zb_stride <= reg_data[9:0];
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
  reg signed [31:0] s0, su, sv, t0, tu, tv, z0, zu, zv, sadj, tadj, smax, tmax;

  // span_core
  reg         span_valid;
  reg  [8:0]  span_u, span_count;
  reg  [7:0]  span_v;
  wire        span_ready;
  wire        cp_valid, cp_last;
  wire        cp_ready;
  wire [23:0] cp_tex;
  wire [15:0] cp_z;
  span_core core (
    .clk(cpu_clk), .rst(cpu_rst),
    .tex_w(tex_w), .s0(s0), .su(su), .sv(sv), .t0(t0), .tu(tu), .tv(tv),
    .z0(z0), .zu(zu), .zv(zv), .es(es), .et(et), .sadj(sadj), .tadj(tadj),
    .smax(smax), .tmax(tmax),
    .span_valid(span_valid), .span_u(span_u), .span_v(span_v), .span_count(span_count),
    .span_ready(span_ready),
    .pix_valid(cp_valid), .pix_ready(cp_ready), .pix_tex(cp_tex), .pix_z(cp_z),
    .pix_last(cp_last)
  );

  // The pixels in flight (stages T, D) and the refill state, for the
  // "drained" test before a register write
  reg  t_valid, d_valid;
  reg  refilling;
  wire drained = span_ready && !span_valid && !cp_valid && !t_valid && !d_valid && !refilling;

  // The next span's buffer addresses, taken by its first pixel
  reg  [22:0] next_fb, next_zb;
  reg  [22:0] cur_fb, cur_zb;
  reg         take_next;   // the next pixel is a span's first
  wire [17:0] v_fb = span_v_in * fb_stride;
  wire [17:0] v_zb = span_v_in * zb_stride;
  wire [7:0]  span_v_in = f_q[16:9];
  wire [8:0]  span_u_in = f_q[8:0];

  reg  tex_new;            // tex_base changed: empty the texel cache

  always @(posedge cpu_clk) begin
    span_valid <= 1'b0;
    tex_new <= 1'b0;
    if (cpu_rst) begin
      rp <= 10'd0;
      f_valid <= 1'b0;
      f_pend <= 1'b0;
    end else begin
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
        if (f_q[35:32] == 4'd0) begin
          // A span: {count[8:0], v[7:0], u[8:0]}
          if (span_ready && !span_valid) begin
            span_valid <= 1'b1;
            span_u <= span_u_in;
            span_v <= span_v_in;
            span_count <= f_q[25:17];
            next_fb <= fb_base + {5'd0, v_fb} + {14'd0, span_u_in};
            next_zb <= zb_base + {4'd0, v_zb, 1'b0} + {13'd0, span_u_in, 1'b0};
            f_valid <= 1'b0;
          end
        end else if (drained) begin
          case (f_q[35:32])
            4'd1: begin tex_base <= f_q[22:0]; tex_new <= 1'b1; end
            4'd2: begin tex_w <= f_q[11:0]; es <= f_q[17:12]; et <= f_q[23:18]; end
            4'd3: s0 <= f_q[31:0];
            4'd4: su <= f_q[31:0];
            4'd5: sv <= f_q[31:0];
            4'd6: t0 <= f_q[31:0];
            4'd7: tu <= f_q[31:0];
            4'd8: tv <= f_q[31:0];
            4'd9: z0 <= f_q[31:0];
            4'd10: zu <= f_q[31:0];
            4'd11: zv <= f_q[31:0];
            4'd12: sadj <= f_q[31:0];
            4'd13: tadj <= f_q[31:0];
            4'd14: smax <= f_q[31:0];
            default: tmax <= f_q[31:0];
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
  wire [4:0]  t_idx = t_addr[10:6];
  wire        t_hit = tag_ok[t_idx] && tag[t_idx] == t_addr[22:11];
  // Stage D
  reg  [2:0]  d_byte;
  reg  [15:0] d_z;
  reg  [22:0] d_fb, d_zb;
  wire [7:0]  d_texel = tdata_q >> {d_byte, 3'b000};

  wire wc_ok;                                 // D's pixel can go into the write buffers
  wire stall = (t_valid && !t_hit) || (d_valid && !wc_ok);
  assign cp_ready = !stall;

  always @(posedge cpu_clk) begin
    if (!stall) tdata_q <= tdata[{t_idx, t_addr[5:3]}];
  end

  always @(posedge cpu_clk) begin
    if (cpu_rst) begin
      t_valid <= 1'b0;
      d_valid <= 1'b0;
      take_next <= 1'b1;
    end else if (!stall) begin
      d_valid <= t_valid;
      d_byte <= t_addr[2:0];
      d_z <= t_z;
      d_fb <= t_fb;
      d_zb <= t_zb;
      t_valid <= cp_valid;
      if (cp_valid) begin
        t_addr <= tex_base + {cp_tex[22:0]};
        t_z <= cp_z;
        t_fb <= take_next ? next_fb : cur_fb;
        t_zb <= take_next ? next_zb : cur_zb;
        cur_fb <= (take_next ? next_fb : cur_fb) + 23'd1;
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
  // The buffers' data in LUT RAM, by byte lane so that one pixel writes
  // one lane: the frame buffer's in 8 lanes of 16 x 8 ({buffer, beat}),
  // the z buffer's in 4 lanes of 16 x 16 (a z value is 2 bytes in one lane)
  reg  [16:0] wline [0:3];
  reg  [63:0] wmask [0:3];
  reg  [1:0]  wst [0:3];        // 0 free, 1 active, 2 queued
  localparam [1:0] W_FREE = 2'd0, W_ACTIVE = 2'd1, W_QUEUED = 2'd2;
  reg         fb_cur, zb_cur;   // the active (or next) buffer of each pair
  reg  [1:0]  m_buf;            // the buffer being written back (below)

  wire [16:0] d_fb_line = d_fb[22:6];
  wire [16:0] d_zb_line = d_zb[22:6];
  wire [1:0]  fbi = {1'b0, fb_cur};
  wire [1:0]  zbi = {1'b1, zb_cur};
  // The pixel can go in if its line is the active buffer's, or that buffer
  // can be queued and the other one is free.
  wire fb_here = wst[fbi] == W_ACTIVE && wline[fbi] == d_fb_line;
  wire zb_here = wst[zbi] == W_ACTIVE && wline[zbi] == d_zb_line;
  wire fb_free = wst[fbi] == W_FREE;
  wire zb_free = wst[zbi] == W_FREE;
  wire fb_swap = wst[fbi] == W_ACTIVE && !fb_here && wst[{1'b0, ~fb_cur}] == W_FREE;
  wire zb_swap = wst[zbi] == W_ACTIVE && !zb_here && wst[{1'b1, ~zb_cur}] == W_FREE;
  assign wc_ok = (fb_here || fb_free || fb_swap) && (zb_here || zb_free || zb_swap);
  wire [1:0]  fb_to = fb_swap ? {1'b0, ~fb_cur} : fbi;   // where D's pixel goes
  wire [1:0]  zb_to = zb_swap ? {1'b1, ~zb_cur} : zbi;
  wire        d_go = d_valid && !stall;

  // Byte writes into the buffers: the frame buffer pixel, the z value
  wire [63:0] fb_q, zb_q;   // the beat being written back, both kinds
  genvar gl;
  generate
    for (gl = 0; gl < 8; gl = gl + 1) begin : fb_lane
      reg [7:0] mem [0:15];
      always @(posedge cpu_clk)
        if (d_go && d_fb[2:0] == gl) mem[{fb_to[0], d_fb[5:3]}] <= d_texel;
      assign fb_q[gl*8 +: 8] = mem[{m_buf[0], vr_addr[2:0]}];
    end
    for (gl = 0; gl < 4; gl = gl + 1) begin : zb_lane
      reg [15:0] mem [0:15];
      always @(posedge cpu_clk)
        if (d_go && d_zb[2:1] == gl) mem[{zb_to[0], d_zb[5:3]}] <= d_z;
      assign zb_q[gl*16 +: 16] = mem[{m_buf[0], vr_addr[2:0]}];
    end
  endgenerate

  // -------------------------------------------------------------------
  // SDRAM requests: one at a time; a refill first, else a queued buffer,
  // else (nothing else to do) the active buffers
  // -------------------------------------------------------------------
  reg        m_busy;          // a request is with the controller
  reg        m_refill;        // it's the texel refill
  reg  [16:0] refill_line;
  reg        ack_q;           // the controller's ack, through a flop
  always @(posedge cpu_clk) ack_q <= eng_ack_toggle;
  wire       ack_now = ack_q != m_ack_seen;
  reg        m_ack_seen;
  wire       idle_work = f_empty && !f_valid && !f_pend && span_ready && !span_valid &&
                         !cp_valid && !t_valid && !d_valid;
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
      tag_ok <= 32'd0;
      for (i = 0; i < 4; i = i + 1) wst[i] <= W_FREE;
      fb_cur <= 1'b0;
      zb_cur <= 1'b0;
    end else begin
      if (tex_new) tag_ok <= 32'd0;

      // D's pixel into the buffers (masks, line, state)
      if (d_go) begin
        if (fb_swap) begin
          wst[fbi] <= W_QUEUED;
          fb_cur <= ~fb_cur;
        end
        if (!fb_here) begin
          wst[fb_to] <= W_ACTIVE;
          wline[fb_to] <= d_fb_line;
          wmask[fb_to] <= 64'd1 << d_fb[5:0];
        end else begin
          wmask[fb_to] <= wmask[fb_to] | (64'd1 << d_fb[5:0]);
        end
        if (zb_swap) begin
          wst[zbi] <= W_QUEUED;
          zb_cur <= ~zb_cur;
        end
        if (!zb_here) begin
          wst[zb_to] <= W_ACTIVE;
          wline[zb_to] <= d_zb_line;
          wmask[zb_to] <= 64'd3 << {d_zb[5:1], 1'b0};
        end else begin
          wmask[zb_to] <= wmask[zb_to] | (64'd3 << {d_zb[5:1], 1'b0});
        end
      end

      // A request done
      if (m_busy && ack_now) begin
        m_ack_seen <= ack_q;
        m_busy <= 1'b0;
        if (m_refill) begin
          tag[refill_line[4:0]] <= refill_line[16:5];
          tag_ok[refill_line[4:0]] <= 1'b1;
          refilling <= 1'b0;
        end else begin
          wst[m_buf] <= W_FREE;
        end
      end else if (!m_busy) begin
        // A new one
        if (t_valid && !t_hit && !refilling) begin
          refilling <= 1'b1;
          refill_line <= t_addr[22:6];
          m_busy <= 1'b1;
          m_refill <= 1'b1;
          eng_write <= 1'b0;
          eng_addr <= t_addr[22:6];
          eng_req_toggle <= ~eng_req_toggle;
        end else if (wb_pick[2] && !d_go) begin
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
      if (d_go) stat_pixels <= stat_pixels + 32'd1;
      if (!m_busy && t_valid && !t_hit && !refilling) stat_misses <= stat_misses + 32'd1;
      if (sys_busy) stat_busy <= stat_busy + 32'd1;
    end
  end
endmodule
