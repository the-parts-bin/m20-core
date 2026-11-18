// The span engine's arithmetic: Quake's D_DrawSpans8 + D_DrawZSpans for
// one span of a textured surface, in integers, exactly as the reference
// in firmware/span_core.h (checked against its vectors: sim/run_span.sh).
//
// span_core takes a span (u, v, count) with the surface's registers held
// steady, and puts out one pixel per clock (while pix_ready): the texel's
// offset in the surface cache and the pixel's 16-bit z. In between it
// works out s/z, t/z and 1/z at the span's start and every 16 pixels
// (multiply-adds, two clocks each) and s, t from them (span_persp).
//
// span_persp, s (or t) = v / izi in 16.16, plus adj, clamped to [lo, hi]
// (sc_persp), is pipelined: one a clock, the result 8 clocks later; izi,
// and s's and t's v, adj and hi, have to stay steady while one is in
// flight (the table is read every clock; each operand is picked at the
// stage that uses it: span_core holds them for its s and t).
//   1  izi clamped to >= 1
//   2  its leading zeros
//   3  normalized (top bit set): table index (10 bits) and fraction (8);
//      the shift, sh = 1 + e - lz
//   4  the table: T, D
//   5  r = T - D * frac / 256  (~ 2^48 / izi, 18 bits)
//   6  p = v * r (50 bits)
//   7  p shifted by sh (right, or left up to 15, else saturated), into 34
//      bits, saturated at +-2^33: adj, lo and hi are 32-bit, so anything
//      beyond clamps as +-2^33 does (sc_persp saturates the same way)
//   8  + adj (35 bits), clamped
`include "span_recip_rom.v"

module span_persp (
  input  wire               clk,
  input  wire               go,
  input  wire               go_t,    // this one is t (else s)
  input  wire signed [31:0] izi,
  input  wire        [5:0]  e,
  // s's and t's operands, steady while either is in flight (span_core
  // holds them): each is picked at the stage that uses it, by the s/t flag
  // that travels along
  input  wire signed [31:0] v_s, v_t,
  input  wire signed [31:0] adj_s, adj_t,
  input  wire signed [31:0] hi_s, hi_t,
  input  wire               lo16,    // lo: 16, else 0 (span_core.h)
  output reg                done,
  output reg  signed [31:0] result
);
  reg        [7:0]  g;    // valid, per stage
  reg        [7:0]  gt;   // t, per stage

  // 1
  reg signed [31:0] iz1;
  reg        [5:0]  e1;
  // 2
  reg        [31:0] iz2;
  reg        [4:0]  lz2;
  reg        [5:0]  e2;
  // 3
  reg        [7:0]  frac3;
  reg signed [7:0]  sh3;
  wire       [31:0] m2 = iz2 << lz2;
  // 4
  wire       [25:0] rom_q;
  reg        [7:0]  frac4;
  reg signed [7:0]  sh4;
  // 5
  reg        [17:0] r5;
  reg signed [7:0]  sh5;
  // 6
  reg signed [49:0] p6;   // (|v * r| < 2^49)
  reg signed [7:0]  sh6;
  // 7
  reg signed [33:0] q7;

  span_recip_rom rom (.clk(clk), .addr(m2[30:21]), .q(rom_q));

  function [4:0] clz32(input [31:0] x);
    integer k;
    begin
      clz32 = 5'd31;
      for (k = 0; k < 32; k = k + 1)
        if (x[k]) clz32 = 5'd31 - k[4:0];
    end
  endfunction

  wire [17:0] rom_t = rom_q[25:8];
  wire [7:0]  rom_d = rom_q[7:0];
  wire [15:0] dfrac = rom_d * frac4;
  // the operands, by the flag of the stage that uses them
  wire signed [31:0] v5  = gt[4] ? v_t : v_s;
  wire signed [31:0] a7  = gt[6] ? adj_t : adj_s;
  wire signed [31:0] h7  = gt[6] ? hi_t : hi_s;
  localparam signed [33:0] Q_MAX = 34'sh1FFFFFFFF, Q_MIN = -34'sh200000000;
  // right, sh 0..62: fits 34 bits if its bits 49:33 are all the sign
  wire signed [49:0] p6_shr = p6 >>> sh6[5:0];
  wire        shr_fit = &p6_shr[49:33] || !(|p6_shr[49:33]);
  // left by k = -sh, 1..15: fits if p's bits 49:33-k are all the sign
  // (a mask over p's bits 49:18 against the sign, no shifter); else
  // saturated by p's sign
  wire        [3:0]  k6 = 4'd0 - sh6[3:0];
  wire signed [49:0] p6_shl = p6 <<< k6;
  wire        [31:0] p6_dif = p6[49:18] ^ {32{p6[49]}};
  wire        [31:0] k6_mask = 32'hFFFFFFFF << (5'd15 - {1'b0, k6});
  wire        shl_fit = !(|(p6_dif & k6_mask));
  wire signed [34:0] s7 = q7 + $signed({{3{a7[31]}}, a7});

  always @(posedge clk) begin
    g <= {g[6:0], go};
    gt <= {gt[6:0], go_t};
    // 1
    iz1 <= izi < 32'sd1 ? 32'sd1 : izi;
    e1 <= e;
    // 2
    iz2 <= iz1;
    lz2 <= clz32(iz1);
    e2 <= e1;
    // 3 (the table is addressed by m2 meanwhile)
    frac3 <= m2[20:13];
    sh3 <= $signed({2'b00, e2}) + 8'sd1 - $signed({3'b000, lz2});
    // 4 (the table's output arrives)
    frac4 <= frac3;
    sh4 <= sh3;
    // 5
    r5 <= rom_t - {10'd0, dfrac[15:8]};
    sh5 <= sh4;
    // 6
    p6 <= $signed(v5) * $signed({1'b0, r5});
    sh6 <= sh5;
    // 7
    if (sh6 >= 8'sd63)       q7 <= 34'sd0;
    else if (sh6 >= 8'sd0)   q7 <= shr_fit ? p6_shr[33:0] : (p6_shr[49] ? Q_MIN : Q_MAX);
    else if (sh6 > -8'sd16)  q7 <= shl_fit ? p6_shl[33:0] : (p6[49] ? Q_MIN : Q_MAX);
    else                     q7 <= p6 < 0 ? -34'sd2147483648 : 34'sd2147483647;
    // 8
    // ($signed: a concatenation is unsigned, and would make these
    // comparisons unsigned)
    if (s7 > $signed({{3{h7[31]}}, h7}))   result <= h7;
    else if (s7 < (lo16 ? 35'sd16 : 35'sd0)) result <= lo16 ? 32'sd16 : 32'sd0;
    else                                    result <= s7[31:0];
    done <= g[6];
  end
endmodule


module span_core (
  input  wire               clk,
  input  wire               rst,

  // The surface (steady while a span is drawn)
  input  wire        [11:0] tex_w,
  input  wire        [5:0]  es, et,
  // The rest in the engine's register file (16 x 32 LUT RAM, two read
  // ports, combinational), by command register number: 3 s0, 4 su, 5 sv,
  // 6 t0, 7 tu, 8 tv, 9 z0, 10 zu, 11 zv, 12 sadj, 13 tadj, 14 smax,
  // 15 tmax. The sequencer reads them one at a time; port 1 the
  // gradients (for the multiplier) and the adjusts, port 2 the origins
  // (for the adder) and the limits. zu also comes as a register of its
  // own, for the pixels.
  output reg         [3:0]  rf_a1, rf_a2,
  input  wire signed [31:0] rf_q1, rf_q2,
  input  wire signed [31:0] zu,
  // Lit spans (span_core.h, sc_span_lit): the texture itself, wrapping
  // (sizes 2^tw_log2 x 2^th_log2), lit from the surface's lightmap
  input  wire               lit,
  input  wire               tiled,        // the texture in 8 x 8 tiles of 64 bytes (each a row of tiles in turn)
  input  wire        [3:0]  tw_log2, th_log2,
  input  wire        [8:0]  soff, toff,
  input  wire        [2:0]  lshift,
  input  wire        [4:0]  lw,
  output reg         [8:0]  lm_k,         // a lightmap sample's index,
  input  wire        [7:0]  lm_q,         // and the sample, a clock later (registered read)

  // A span
  input  wire               span_valid,
  input  wire        [9:0]  span_u,
  input  wire        [8:0]  span_v,
  input  wire        [9:0]  span_count,   // >= 1
  output wire               span_ready,
  output wire               idle,         // no span here and no pixels to come

  // Its pixels, left to right
  output reg                pix_valid,
  input  wire               pix_ready,
  output reg         [23:0] pix_tex,      // offset in the surface cache (lit: the texture)
  output reg         [8:0]  pix_scale,    // lit: the brightness, 1..256 (128 = 1.0)
  output reg         [15:0] pix_z,
  output reg                pix_last
);
  localparam [3:0] S_IDLE = 4'd0, S_SETUP = 4'd1, S_P0 = 4'd2, S_SEG = 4'd3,
                   S_P1 = 4'd4, S_STEP = 4'd5, S_HAND = 4'd6, S_L = 4'd7;
  reg [3:0] state;
  reg [3:0] step;
  assign span_ready = state == S_IDLE;

  // Two parts: the sequencer (the states above) works out a segment's end
  // and steps, and hands it to the pixel stepper (px_*) as soon as that
  // can take it, then goes on with the next one while the pixels stream
  // out. A next span can start while the last one's pixels do.
  reg               px_act;      // pixels left to send
  reg        [4:0]  px_left;
  reg               px_final;    // the span's last segment
  reg signed [31:0] px_s, px_t, px_ss, px_ts, px_z;
  reg signed [17:0] px_l, px_ls;
  reg               seg_first;   // the next segment handed is the span's first
  assign idle = state == S_IDLE && !px_act;

  reg        [9:0]  u, v, cnt;
  reg        [4:0]  n;
  reg signed [31:0] sdz, tdz, izi, zpix;
  reg signed [31:0] s, t, s1, t1;
  // The light (8.8) at the segment's start and end, and its step
  reg signed [17:0] l, l1;
  reg               l_end;     // S_L computes l1 (from s1, t1), else l

  // Multiply-add: prod = mul_c * mul_b (low 32 bits), added in the next
  // clock.
  reg        [9:0]  mul_b;
  reg signed [31:0] mul_c;
  reg signed [31:0] prod;
  // One adder for every multiply-add: mac_a + prod, mac_a picked by the
  // sequencer (the origin at the span's start, else the value itself)
  reg        [2:0]  mac_sel;
  reg signed [31:0] mac_a;
  always @(*) begin
    case (mac_sel)
      3'd1: mac_a = sdz;
      3'd3: mac_a = tdz;
      3'd5: mac_a = izi;
      default: mac_a = rf_q2;   // 0 s0, 2 t0, 4 z0 (rf_a2, below)
    endcase
  end

  // The register file's addresses: what this clock's step reads
  always @(*) begin
    rf_a1 = 4'd4;
    rf_a2 = mac_sel == 3'd2 ? 4'd6 : mac_sel == 3'd4 ? 4'd9 : 4'd3;
    case (state)
      S_SETUP: case (step)
        4'd0: rf_a1 = 4'd5;    // sv
        4'd1: rf_a1 = 4'd4;    // su
        4'd2: rf_a1 = 4'd8;    // tv
        4'd3: rf_a1 = 4'd7;    // tu
        4'd4: rf_a1 = 4'd11;   // zv
        default: rf_a1 = 4'd10;   // zu
      endcase
      S_SEG: case (step)
        4'd1: rf_a1 = 4'd4;    // su
        4'd2: rf_a1 = 4'd7;    // tu
        default: rf_a1 = 4'd10;   // zu
      endcase
      S_P0, S_P1: begin
        rf_a1 = step == 4'd0 ? 4'd12 : 4'd13;   // sadj, tadj
        rf_a2 = step == 4'd0 ? 4'd14 : 4'd15;   // smax, tmax
      end
      default: ;
    endcase
  end
  wire signed [31:0] mac_sum = mac_a + prod;
  always @(posedge clk) prod <= mul_c * $signed({1'b0, mul_b});   // 32 x 11 bits

  // The perspective unit, and its results in order (s, then t)
  reg               p_go;
  reg               p_t;      // the one going in is t
  reg signed [31:0] p_adj_s, p_adj_t, p_hi_s, p_hi_t;   // steady while in flight
  reg               p_lo16;
  reg        [5:0]  p_e;
  wire              p_done;
  wire signed [31:0] p_res;
  reg               p_first;   // the next result is s
  reg        [1:0]  p_got;
  span_persp persp (.clk(clk), .go(p_go), .go_t(p_t), .izi(izi), .e(p_e),
                    .v_s(sdz), .v_t(tdz), .adj_s(p_adj_s), .adj_t(p_adj_t),
                    .hi_s(p_hi_s), .hi_t(p_hi_t), .lo16(p_lo16),
                    .done(p_done), .result(p_res));

  // 1/n for the last segment: 65536 / n
  reg [16:0] inv_n;
  always @(*) begin
    case (n - 5'd1)
      5'd1: inv_n = 17'd65536;  5'd2: inv_n = 17'd32768;  5'd3: inv_n = 17'd21845;
      5'd4: inv_n = 17'd16384;  5'd5: inv_n = 17'd13107;  5'd6: inv_n = 17'd10922;
      5'd7: inv_n = 17'd9362;   5'd8: inv_n = 17'd8192;   5'd9: inv_n = 17'd7281;
      5'd10: inv_n = 17'd6553;  5'd11: inv_n = 17'd5957;  5'd12: inv_n = 17'd5461;
      5'd13: inv_n = 17'd5041;  5'd14: inv_n = 17'd4681;  5'd15: inv_n = 17'd4369;
      default: inv_n = 17'd0;
    endcase
  end
  reg signed [31:0] ds, dt;
  reg signed [49:0] ps, pt;
  reg signed [17:0] dl;
  reg signed [35:0] pl;
  wire signed [17:0] pl_tz = pl[33:16] + {17'd0, pl[35] && pl[15:0] != 16'd0};

  // The light at (s, t) or (s1, t1): the lightmap's samples a b / c d
  // around it, bilinear (span_core.h, sc_light)
  wire signed [31:0] l_s = (l_end ? s1 : s) >>> lshift;
  wire signed [31:0] l_t = (l_end ? t1 : t) >>> lshift;
  reg        [4:0]  li, lj;
  reg        [7:0]  lfs, lft;
  reg        [7:0]  la, lb, lc, ld;
  // The blend, a step a clock: differences, products, sums. The 18 x 9
  // product in a DSP block, from registers; the rest in logic (with both
  // products in DSP blocks the design didn't route, 11 and 120 nets left
  // over; earlier, as multiply-adds with a pre-subtract, the global net
  // assignment failed; one 18 x 9 multiplier in logic shared by all three
  // products saved nothing)
  reg signed [8:0]  ldif /* synthesis syn_dspstyle = "logic" */;
  reg signed [17:0] lmul /* synthesis syn_dspstyle = "logic" */;
  reg signed [17:0] ltop, lbot, ltb;
  reg signed [26:0] lprod;
  wire signed [17:0] lres = ltop + lprod[25:8];   // (>> 8, floor)

  // A lit pixel's texel: (s, t) + the offsets, wrapped
  wire [15:0] lx_sum = px_s[31:16] + {7'd0, soff};
  wire [15:0] ly_sum = px_t[31:16] + {7'd0, toff};
  // tw_log2 15: any width, rows tex_w apart and s not wrapped (an alias
  // model's skin; never tiled)
  wire        l_stride = tw_log2 == 4'd15;
  wire        l_tiled = tiled && !l_stride;
  wire [15:0] lx = l_stride ? lx_sum : lx_sum & ~(16'hFFFF << tw_log2);
  wire [15:0] ly = ly_sum & ~(16'hFFFF << th_log2);
  // A texel's offset through the one multiply-add, unlit or lit: s + t x
  // tex_w; lit, x + y x the row (2^tw_log2 texels, or tex_w); tiled (sizes
  // >= 8), the tile row times 8 rows, plus the tile in it and the texel in
  // the tile (bits that don't overlap: no adder)
  wire [11:0] l_row = l_stride ? tex_w : 12'd1 << tw_log2;   // (lit widths up to 2048)
  wire [15:0] m_a = !lit ? px_t[31:16] : l_tiled ? {3'd0, ly[15:3]} : ly;
  wire [14:0] m_b = !lit ? {3'd0, tex_w} : l_tiled ? {l_row, 3'd0} : {3'd0, l_row};
  wire [23:0] m_c = !lit ? {8'd0, px_s[31:16]} :
                    l_tiled ? {5'd0, lx[15:3], ly[2:0], lx[2:0]} : {8'd0, lx};
  wire [17:0] l_inv = 18'd65536 - px_l;
  // (>> 16 rounded toward 0: floor, plus 1 when negative with bits below)
  wire signed [31:0] ps_tz = ps[47:16] + {31'd0, ps[49] && ps[15:0] != 16'd0};
  wire signed [31:0] pt_tz = pt[47:16] + {31'd0, pt[49] && pt[15:0] != 16'd0};

  wire [9:0] adv = cnt != 10'd0 ? 10'd16 : {5'd0, n} - 10'd1;
  wire pix_go = !pix_valid || pix_ready;

  always @(posedge clk) begin
    p_go <= 1'b0;
    if (pix_valid && pix_ready) pix_valid <= 1'b0;
    // The pixel stepper
    if (px_act && pix_go) begin
      pix_valid <= 1'b1;
      pix_tex <= m_c + {8'd0, m_a} * {9'd0, m_b};
      pix_scale <= px_l[17] ? 9'd256 : l_inv[16:8];   // (span_core.h, sc_scale)
      pix_z <= px_z[31:16];
      pix_last <= px_final && px_left == 5'd1;
      px_s <= px_s + px_ss;
      px_t <= px_t + px_ts;
      px_l <= px_l + px_ls;
      px_z <= px_z + zu;
      px_left <= px_left - 5'd1;
      if (px_left == 5'd1) px_act <= 1'b0;
    end
    if (rst) begin
      state <= S_IDLE;
      pix_valid <= 1'b0;
      px_act <= 1'b0;
    end else case (state)
      S_IDLE: if (span_valid) begin
        u <= span_u;
        v <= {1'b0, span_v};
        cnt <= span_count;
        step <= 3'd0;
        state <= S_SETUP;
      end

      S_SETUP: begin
        step <= step + 3'd1;
        case (step)
          // (mac_sel is set a clock ahead of the sum it picks for)
          3'd0: begin mul_c <= rf_q1; mul_b <= v; mac_sel <= 3'd0; end   // sv
          3'd1: begin mul_c <= rf_q1; mul_b <= u; end                    // su
          3'd2: begin sdz <= mac_sum; mul_c <= rf_q1; mul_b <= v; mac_sel <= 3'd1; end   // tv
          3'd3: begin sdz <= mac_sum; mul_c <= rf_q1; mul_b <= u; mac_sel <= 3'd2; end   // tu
          3'd4: begin tdz <= mac_sum; mul_c <= rf_q1; mul_b <= v; mac_sel <= 3'd3; end   // zv
          3'd5: begin tdz <= mac_sum; mul_c <= rf_q1; mul_b <= u; mac_sel <= 3'd4; end   // zu
          3'd6: begin izi <= mac_sum; mac_sel <= 3'd5; end
          default: begin
            izi <= mac_sum;
            zpix <= mac_sum;
            seg_first <= 1'b1;
            step <= 3'd0;
            state <= S_P0;
          end
        endcase
      end

      // s and t at the span's start (lo = 0), then at each segment's end
      // (lo = 8): two operands, two results.
      S_P0, S_P1: begin
        if (step == 3'd0) begin
          p_go <= 1'b1; p_t <= 1'b0; p_e <= es; p_adj_s <= rf_q1; p_hi_s <= rf_q2;   // sadj, smax
          p_lo16 <= state != S_P0;   // lo 0, else 16 (see span_core.h)
          p_first <= 1'b1;
          p_got <= 2'd0;
          step <= 3'd1;
        end else if (step == 3'd1) begin
          p_go <= 1'b1; p_t <= 1'b1; p_e <= et; p_adj_t <= rf_q1; p_hi_t <= rf_q2;   // tadj, tmax
          step <= 3'd2;
        end
        if (p_done) begin
          p_first <= 1'b0;
          p_got <= p_got + 2'd1;
          if (state == S_P0) begin
            if (p_first) s <= p_res; else t <= p_res;
          end else begin
            if (p_first) s1 <= p_res; else t1 <= p_res;
          end
          if (!p_first) begin
            step <= 3'd0;
            l_end <= state == S_P1;
            state <= lit ? S_L : state == S_P0 ? S_SEG : S_STEP;
          end
        end
      end

      // A segment: n pixels, then advance s/z, t/z, 1/z to its end
      S_SEG: begin
        step <= step + 3'd1;
        case (step)
          3'd0: begin
            n <= cnt >= 10'd16 ? 5'd16 : cnt[4:0];
            cnt <= cnt >= 10'd16 ? cnt - 10'd16 : 10'd0;
          end
          3'd1: begin mul_c <= rf_q1; mul_b <= adv; end                    // su
          3'd2: begin mul_c <= rf_q1; mul_b <= adv; mac_sel <= 3'd1; end   // tu
          3'd3: begin sdz <= mac_sum; mul_c <= rf_q1; mul_b <= adv; mac_sel <= 3'd3; end   // zu
          3'd4: begin tdz <= mac_sum; mac_sel <= 3'd5; end
          default: begin
            izi <= mac_sum;
            step <= 3'd0;
            state <= S_P1;
          end
        endcase
      end

      // The light at (s, t) (l_end 0) or (s1, t1): four samples read one
      // a clock (lm_q is lm_k's sample two clocks after lm_k is set), then
      // the blend
      S_L: begin
        step <= step + 4'd1;
        case (step)
          4'd0: begin
            li <= l_s[20:16]; lfs <= l_s[15:8];
            lj <= l_t[20:16]; lft <= l_t[15:8];
          end
          4'd1: lm_k <= lj * lw + {4'd0, li};           // a
          4'd2: lm_k <= lm_k + 9'd1;                     // b
          4'd3: begin la <= lm_q; lm_k <= lm_k + {4'd0, lw} - 9'd1; end   // c
          4'd4: begin lb <= lm_q; lm_k <= lm_k + 9'd1; end                 // d
          4'd5: begin lc <= lm_q; ldif <= $signed({1'b0, lb}) - $signed({1'b0, la}); end
          4'd6: begin ld <= lm_q; lmul <= ldif * $signed({1'b0, lfs}); end
          4'd7: begin ltop <= $signed({2'd0, la, 8'd0}) + lmul; ldif <= $signed({1'b0, ld}) - $signed({1'b0, lc}); end
          4'd8: lmul <= ldif * $signed({1'b0, lfs});
          4'd9: lbot <= $signed({2'd0, lc, 8'd0}) + lmul;
          4'd10: ltb <= lbot - ltop;
          4'd11: lprod <= ltb * $signed({1'b0, lft});
          default: begin
            if (l_end) l1 <= lres; else l <= lres;
            step <= 3'd0;
            state <= l_end ? S_STEP : S_SEG;
          end
        endcase
      end

      // The steps across the segment
      S_STEP: begin
        step <= step + 3'd1;
        case (step)
          3'd0: begin ds <= s1 - s; dt <= t1 - t; dl <= l1 - l; end
          3'd1: begin
            ps <= ds * $signed({1'b0, inv_n});
            pt <= dt * $signed({1'b0, inv_n});
            pl <= dl * $signed({1'b0, inv_n});
          end
          default: begin
            step <= 3'd0;
            state <= S_HAND;
          end
        endcase
      end

      // To the stepper, when it's free or sending its last pixel
      S_HAND: if (!px_act || (pix_go && px_left == 5'd1)) begin
        px_act <= 1'b1;
        px_left <= n;
        px_final <= cnt == 10'd0;
        px_s <= s;
        px_t <= t;
        px_l <= l;
        if (seg_first) px_z <= zpix;
        seg_first <= 1'b0;
        if (cnt != 10'd0) begin
          px_ss <= ds >>> 4;
          px_ts <= dt >>> 4;
          px_ls <= dl >>> 4;
        end else if (n > 5'd1) begin
          px_ss <= ps_tz;   // rounded toward 0
          px_ts <= pt_tz;
          px_ls <= pl_tz;
        end else begin
          px_ss <= 32'sd0;
          px_ts <= 32'sd0;
          px_ls <= 18'sd0;
        end
        s <= s1;
        t <= t1;
        l <= l1;
        state <= cnt != 10'd0 ? S_SEG : S_IDLE;
      end

      default: state <= S_IDLE;
    endcase
  end
endmodule
