// Counts same-address read and write in one cycle on a block RAM, which
// Gowin's UG285 forbids and the simulation model doesn't show. Reports at each
// power of two, so that the count survives however the run ends.
module ram_probe #(parameter NAME = "", parameter W = 10) (
  input wire clk, input wire we, input wire [W-1:0] wa, input wire re, input wire [W-1:0] ra);
  integer n = 0;
  always @(posedge clk) if (we && re && wa == ra) begin
    n = n + 1;
    if ((n & (n - 1)) == 0) $display("%t ram_probe: %0s collision %0d at %h", $realtime, NAME, n, wa);
  end
endmodule
