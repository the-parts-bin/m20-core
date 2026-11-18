// span_persp against sc_persp (sim/spantest/gen_persp.c's vectors in
// persp_vectors.txt): an operand set every 10 clocks (izi has to stay
// steady while one is in flight: the table's output is registered every
// clock), each result checked as it comes out. run_span.sh runs it.
`timescale 1ns / 1ps
module tb;
  reg clk = 1'b0;
  always #5 clk = ~clk;
  reg go = 1'b0;
  reg signed [31:0] v, izi, adj, lo, hi;
  reg [5:0] e;
  wire done;
  wire signed [31:0] result;
  // (each vector as s or t in turn, the other side's operands inverted:
  // a wrong pick shows)
  reg t = 1'b0;
  span_persp dut (.clk(clk), .go(go), .go_t(t), .izi(izi), .e(e),
                  .v_s(t ? ~v : v), .v_t(t ? v : ~v), .adj_s(t ? ~adj : adj), .adj_t(t ? adj : ~adj),
                  .hi_s(t ? ~hi : hi), .hi_t(t ? hi : ~hi), .lo16(lo == 32'sd16),
                  .done(done), .result(result));

  reg [31:0] vec [0:7 * 40000 - 1];
  integer n = 0, i = 0, got = 0, errors = 0, fd, r, gap = 0;
  reg [31:0] a, b, c, d, f, g, h;
  initial begin
    fd = $fopen("persp_vectors.txt", "r");
    while (!$feof(fd)) begin
      r = $fscanf(fd, "%h %h %h %h %h %h %h\n", a, b, c, d, f, g, h);
      if (r == 7) begin
        vec[7*n] = a; vec[7*n+1] = b; vec[7*n+2] = c; vec[7*n+3] = d;
        vec[7*n+4] = f; vec[7*n+5] = g; vec[7*n+6] = h;
        n = n + 1;
      end
    end
    $fclose(fd);
  end

  always @(posedge clk) begin
    gap <= gap == 9 ? 0 : gap + 1;
    if (i < n && gap == 0) begin
      go <= 1'b1;
      v <= vec[7*i]; izi <= vec[7*i+1]; e <= vec[7*i+2][5:0];
      adj <= vec[7*i+3]; lo <= vec[7*i+4]; hi <= vec[7*i+5];
      t <= i[0];
      i <= i + 1;
    end else begin
      go <= 1'b0;
    end
    if (done) begin
      if (result !== vec[7*got+6]) begin
        errors = errors + 1;
        if (errors <= 10)
          $display("vector %0d: v %h izi %h e %0d adj %h lo %h hi %h: got %h, want %h", got,
                   vec[7*got], vec[7*got+1], vec[7*got+2], vec[7*got+3], vec[7*got+4], vec[7*got+5],
                   result, vec[7*got+6]);
      end
      got = got + 1;
      if (got == n) begin
        $display("span_persp: %0d vectors, %0d errors", n, errors);
        $display(errors ? "FAIL" : "PASS");
        $finish;
      end
    end
  end
  initial begin
    #50000000;
    $display("TIMEOUT");
    $finish;
  end
endmodule
