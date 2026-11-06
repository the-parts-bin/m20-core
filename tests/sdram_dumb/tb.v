`timescale 1ns / 1ps
// Sends W, S, W (a different word), L, R through the UART, with sim/sdram_model.v
module tb;
  reg clk = 0, rxd = 1;
  wire txd, sclk, cke, cs, ras, cas, we; wire [3:0] dqm; wire [10:0] addr; wire [1:0] ba; wire [31:0] dq;
  always #4.63 clk = ~clk;
  sdram_dumb dut(clk, rxd, txd, sclk, cke, cs, ras, cas, we, dqm, addr, ba, dq);
  sdram_model #(.TAC(5.4)) m(sclk, cke, cs, ras, cas, we, dqm, addr, ba, dq);
  localparam BIT = 8680;
  task send(input [7:0] b); integer i; begin
    rxd = 0; #BIT; for (i = 0; i < 8; i = i + 1) begin rxd = b[i]; #BIT; end rxd = 1; #BIT; end endtask
  reg [7:0] fifo [0:15]; integer fw = 0, fr = 0;
  always @(negedge txd) begin : rx
    integer i; reg [7:0] v;
    #(BIT * 3 / 2); for (i = 0; i < 8; i = i + 1) begin v[i] = txd; #BIT; end
    fifo[fw % 16] = v; fw = fw + 1;
  end
  task recv(output [7:0] b); begin
    wait (fr != fw); b = fifo[fr % 16]; fr = fr + 1; end endtask
  reg [7:0] r0, r1, r2, r3; integer w, errs = 0, lat;
  task wr(input [7:0] a, input [31:0] d); begin
    send("W"); send(a); send(d[31:24]); send(d[23:16]); send(d[15:8]); send(d[7:0]); recv(r0); end endtask
  task chk(input [7:0] a, input [31:0] d); begin
    send("R"); send(a); recv(r3); recv(r2); recv(r1); recv(r0);
    if ({r3, r2, r1, r0} !== d) begin errs = errs + 1; $display("word %0d: %h, wanted %h", a, {r3, r2, r1, r0}, d); end end endtask
  initial begin
    #250000;
    for (w = 0; w < 256; w = w + 255) wr(w, 32'hA5000000 + w * 32'h01010101);
    wr(1, 32'h11223344); wr(7, 32'h55667788); wr(8, 32'h99AABBCC);
    send("S"); send(8'd1); send(8'd2); send(8'd3); recv(r0);
    wr(1, 0); wr(7, 0); wr(8, 0); wr(0, 0); wr(255, 0);
    send("L"); send(8'd1); send(8'd2); send(8'd3); recv(r0);
    chk(0, 32'hA5000000); chk(255, 32'hA5000000 + 255 * 32'h01010101); chk(1, 32'h11223344); chk(7, 32'h55667788); chk(8, 32'h99AABBCC);
    $display("tb: %0d wrong, model errors %0d", errs, m.errors); $finish;
  end
  initial #30000000 begin $display("tb: timeout"); $finish; end
endmodule
