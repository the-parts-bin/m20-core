`timescale 1ns / 1ps
// rtl/span_core.v against the reference arithmetic (firmware/span_core.h):
// sim/spantest/gen.c's vectors (span_vectors.txt) drive the core's
// surface registers and spans, and every pixel it puts out (texel offset,
// z) is compared with the reference's. pix_ready drops at random, to check
// the core waits. Run with sim/run_span.sh.
module tb;
  reg clk = 1'b0;
  always #4.6296 clk = ~clk;   // 108 MHz
  reg rst = 1'b1;

  reg        [11:0] tex_w;
  reg signed [31:0] s0, su, sv, t0, tu, tv, z0, zu, zv, sadj, tadj, smax, tmax;
  reg        [5:0]  es, et;
  reg               span_valid = 1'b0;
  reg        [9:0]  span_u, span_count;
  reg        [8:0]  span_v;
  wire              span_ready;
  wire              pix_valid, pix_last;
  reg               pix_ready = 1'b1;
  wire       [23:0] pix_tex;
  wire       [8:0]  pix_scale;
  wire       [15:0] pix_z;
  reg               lit = 1'b0;
  reg               tiled = 1'b0;
  reg        [3:0]  tw_log2, th_log2;
  reg        [8:0]  soff, toff;
  reg        [2:0]  lshift;
  reg        [4:0]  lw;
  wire       [8:0]  lm_k;
  // The engine's register file (3 s0 .. 15 tmax)
  wire       [3:0]  rf_a1, rf_a2;
  wire signed [31:0] rf [0:15];
  assign rf[0] = 0; assign rf[1] = 0; assign rf[2] = 0;
  assign rf[3] = s0; assign rf[4] = su; assign rf[5] = sv; assign rf[6] = t0;
  assign rf[7] = tu; assign rf[8] = tv; assign rf[9] = z0; assign rf[10] = zu;
  assign rf[11] = zv; assign rf[12] = sadj; assign rf[13] = tadj; assign rf[14] = smax;
  assign rf[15] = tmax;
  reg        [7:0]  lm [0:511];
  reg        [7:0]  lm_q;
  always @(posedge clk) lm_q <= lm[lm_k];   // (a registered read, as the engine's block RAM)

  span_core dut (
    .clk(clk), .rst(rst),
    .tex_w(tex_w), .es(es), .et(et),
    .rf_a1(rf_a1), .rf_a2(rf_a2), .rf_q1(rf[rf_a1]), .rf_q2(rf[rf_a2]), .zu(zu),
    .lit(lit), .tiled(tiled), .tw_log2(tw_log2), .th_log2(th_log2), .soff(soff), .toff(toff),
    .lshift(lshift), .lw(lw), .lm_k(lm_k), .lm_q(lm_q),
    .span_valid(span_valid), .span_u(span_u), .span_v(span_v), .span_count(span_count),
    .span_ready(span_ready),
    .pix_valid(pix_valid), .pix_ready(pix_ready), .pix_tex(pix_tex), .pix_scale(pix_scale), .pix_z(pix_z),
    .pix_last(pix_last)
  );

  integer fd, r, spans = 0, pixels = 0, errors = 0, cycles = 0, busy = 0;
  reg [8*2-1:0] tag;
  reg [31:0] w[0:15];
  reg [31:0] want_tex [0:1023];
  reg [31:0] want_z [0:1023];
  reg [31:0] want_row [0:1023];
  reg [31:0] lv [0:7];
  integer got, i, n, lit_pixels = 0;
  reg [31:0] pu, pv, pc;

  always @(posedge clk) begin
    cycles = cycles + 1;
    if (!span_ready) busy = busy + 1;
    pix_ready <= ($random & 3) != 0;   // ready 3 clocks in 4
  end

  initial begin
    fd = $fopen("span_vectors.txt", "r");
    if (fd == 0) begin $display("no span_vectors.txt"); $finish; end
    repeat (4) @(posedge clk);
    rst <= 1'b0;
    forever begin
      r = $fscanf(fd, " %s", tag);
      if (r != 1 || tag == "E") begin
        $display("span_core: %0d spans, %0d pixels (%0d lit), %0d errors; %0d clocks busy (%0d.%02d per pixel)",
                 spans, pixels, lit_pixels, errors, busy, busy / (pixels ? pixels : 1),
                 (busy * 100 / (pixels ? pixels : 1)) % 100);
        if (errors == 0) $display("PASS"); else $display("FAIL");
        $finish;
      end
      if (tag == "S") begin
        for (i = 0; i < 16; i = i + 1) r = $fscanf(fd, " %h", w[i]);
        @(posedge clk);
        tex_w <= w[0]; s0 <= w[1]; su <= w[2]; sv <= w[3]; t0 <= w[4]; tu <= w[5]; tv <= w[6];
        z0 <= w[7]; zu <= w[8]; zv <= w[9]; es <= w[10]; et <= w[11];
        sadj <= w[12]; tadj <= w[13]; smax <= w[14]; tmax <= w[15];
      end else if (tag == "L") begin
        for (i = 0; i < 8; i = i + 1) r = $fscanf(fd, " %h", lv[i]);
        @(posedge clk);
        lit <= lv[0][0]; tiled <= lv[0][1]; tw_log2 <= lv[1]; th_log2 <= lv[2]; soff <= lv[3]; toff <= lv[4];
        lshift <= lv[5]; lw <= lv[6];
      end else if (tag == "M") begin
        for (i = 0; i < lv[6] * lv[7]; i = i + 1) r = $fscanf(fd, " %h", lm[i]);
      end else if (tag == "P") begin
        r = $fscanf(fd, " %h %h %h", pu, pv, pc);
        n = pc;
        for (i = 0; i < n; i = i + 1) begin
          r = $fscanf(fd, " %s %h %h %h", tag, want_tex[i], want_z[i], want_row[i]);
        end
        // start the span
        @(posedge clk);
        while (!span_ready) @(posedge clk);
        span_u <= pu; span_v <= pv; span_count <= pc; span_valid <= 1'b1;
        @(posedge clk);
        span_valid <= 1'b0;
        // collect its pixels
        got = 0;
        while (got < n) begin
          @(posedge clk);
          if (pix_valid && pix_ready) begin
            if (pix_tex !== want_tex[got][23:0] || pix_z !== want_z[got][15:0] ||
                (lit && pix_scale !== want_row[got][8:0]) || pix_last !== (got == n - 1)) begin
              errors = errors + 1;
              if (errors <= 10)
                $display("span %0d (u %0d v %0d count %0d, lit %b) pixel %0d: tex %h z %h scale %0d last %b, want tex %h z %h scale %0d",
                         spans, pu, pv, pc, lit, got, pix_tex, pix_z, pix_scale, pix_last,
                         want_tex[got][23:0], want_z[got][15:0], want_row[got]);
            end
            if (lit) lit_pixels = lit_pixels + 1;
            got = got + 1;
            pixels = pixels + 1;
          end
        end
        spans = spans + 1;
      end
    end
  end

  initial begin
    #200000000;
    $display("TIMEOUT");
    $finish;
  end
endmodule
