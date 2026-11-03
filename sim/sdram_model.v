`timescale 1ns / 1ps
// Behavioural model of the GW2AR-18's embedded SDRAM (64 Mbit, 2M x 32:
// 4 banks x 2048 rows x 256 columns) for tb_soc.v: commands on the rising
// clock edge, sequential bursts of the mode register's length (1, 2, 4,
// 8), CAS latency 2 or 3, READ/WRITE with auto-precharge (A10).
//
// Read data leaves TAC after the clock edge that ends the CAS latency and
// stays valid until TOH after the next edge (X in between), so a capture
// outside the valid window shows up as bad data.
//
// Writes honour DQM (a byte with its mask bit high is left as it was).
//
// It complains ($display "sdram: ERROR ...", counted in errors) about:
// access before a MODE REGISTER SET, ACTIVE to an open bank, READ/WRITE to
// a closed bank, tRCD / tRP / tRC / tRFC / tMRD shorter than the given
// nanoseconds, REFRESH or MODE REGISTER SET with a bank open, and a bus
// conflict (DQ driven by the controller while the model drives it).
module sdram_model #(
  parameter real TAC  = 6.0,    // clock to data out (CL 2, -6 grade)
  parameter real TOH  = 2.5,    // data hold after the next edge
  parameter real TRCD = 15.0,
  parameter real TRP  = 15.0,
  parameter real TRC  = 60.0,
  parameter real TRFC = 60.0,
  parameter real TWR  = 12.0
) (
  input  wire        clk,
  input  wire        cke,
  input  wire        cs_n,
  input  wire        ras_n,
  input  wire        cas_n,
  input  wire        we_n,
  input  wire [3:0]  dqm,
  input  wire [10:0] addr,
  input  wire [1:0]  ba,
  inout  wire [31:0] dq
);
  reg [31:0] mem [0:(1 << 21) - 1];
  // Zeroed at the start (a real SDRAM powers up with random contents): an
  // X in a fetched instruction word next to code reaches the CPU's PC.
  integer z;
  initial for (z = 0; z < (1 << 21); z = z + 1) mem[z] = 32'd0;
  integer errors = 0, reads = 0, writes = 0, refreshes = 0;

  reg        mode_set = 1'b0;
  reg [2:0]  cl = 3'd2;
  reg [3:0]  bl = 4'd8;
  reg [3:0]  open_ = 4'b0000;
  reg [10:0] row [0:3];
  real       t_act [0:3];
  real       t_pre [0:3];
  real       t_ref = -1000.0, t_mrs = -1000.0, t_wr_last [0:3];
  integer    i;
  initial for (i = 0; i < 4; i = i + 1) begin
    t_act[i] = -1000.0; t_pre[i] = -1000.0; t_wr_last[i] = -1000.0;
  end

  // Burst state (one burst at a time; a new READ/WRITE cuts the old one)
  reg        b_rd = 1'b0, b_wr = 1'b0, b_ap = 1'b0;
  reg [1:0]  b_bank;
  reg [20:0] b_base;     // word address of the burst's start
  reg [7:0]  b_col;
  integer    b_n = 0;    // words done

  // Read pipeline: word addresses to put out, CL edges after the command
  // (queued at index CL; each edge first shifts the queue down, and index 0
  // goes out)
  reg        rq_v [0:7];
  reg [20:0] rq_a [0:7];
  initial for (i = 0; i < 8; i = i + 1) rq_v[i] = 1'b0;

  reg [31:0] dq_o;
  reg        dq_oe = 1'b0;
  assign dq = dq_oe ? dq_o : 32'bz;

  task err(input [8*48-1:0] what);
    begin
      errors = errors + 1;
      if (errors <= 20) $display("%t sdram: ERROR %0s (bank %0d)", $realtime, what, ba);
    end
  endtask

  // A write's bytes, kept where DQM is high (masked)
  function [31:0] masked(input [31:0] old, input [31:0] d, input [3:0] m);
    integer b;
    begin
      for (b = 0; b < 4; b = b + 1) masked[b*8 +: 8] = m[b] ? old[b*8 +: 8] : d[b*8 +: 8];
    end
  endfunction

  wire [3:0] c = {cs_n, ras_n, cas_n, we_n};
  real now;

  always @(posedge clk) begin
    now = $realtime;
    // Read data for this edge: what was queued CL edges ago
    for (i = 0; i < 7; i = i + 1) begin
      rq_v[i] = rq_v[i + 1];
      rq_a[i] = rq_a[i + 1];
    end
    rq_v[7] = 1'b0;
    if (rq_v[0]) begin
      dq_oe <= #(TOH) 1'b1;
      dq_o  <= #(TOH) $random;   // not valid: random (an X would stop the CPU's
                                   // simulation at the first branch on it)
      dq_o  <= #(TAC) mem[rq_a[0]];
    end else begin
      dq_oe <= #(TOH) 1'b0;
    end

    // Burst in progress (before this edge's command: a new command cuts it)
    if (b_rd || b_wr) begin
      if (b_wr) begin
        if (dq_oe && rq_v[0]) err("bus conflict");
        mem[{b_base[20:8], b_col + b_n[7:0]}] = masked(mem[{b_base[20:8], b_col + b_n[7:0]}], dq, dqm);
        writes = writes + 1;
      end else begin
        rq_v[cl] = 1'b1;
        rq_a[cl] = {b_base[20:8], b_col + b_n[7:0]};
        reads = reads + 1;
      end
      b_n = b_n + 1;
      if (b_n == bl) begin
        if (b_ap) begin
          open_[b_bank] = 1'b0;
          t_pre[b_bank] = now;
        end
        if (b_wr) t_wr_last[b_bank] = now;
        b_rd = 1'b0;
        b_wr = 1'b0;
      end
    end

    if (cke && !cs_n) begin
      case (c)
        4'b0011: begin   // ACTIVE
          if (!mode_set) err("ACTIVE before MRS");
          if (open_[ba]) err("ACTIVE to an open bank");
          if (now - t_pre[ba] < TRP - 0.01) err("tRP");
          if (now - t_act[ba] < TRC - 0.01) err("tRC");
          if (now - t_ref < TRFC - 0.01) err("tRFC");
          if (now - t_mrs < 2.0) err("tMRD");
          open_[ba] = 1'b1;
          row[ba] = addr;
          t_act[ba] = now;
        end
        4'b0101, 4'b0100: begin   // READ, WRITE
          if (!open_[ba]) err("READ/WRITE to a closed bank");
          if (now - t_act[ba] < TRCD - 0.01) err("tRCD");
          b_rd = c == 4'b0101;
          b_wr = c == 4'b0100;
          b_ap = addr[10];
          b_bank = ba;
          b_base = {row[ba], ba, 8'd0};
          b_col = addr[7:0];
          b_n = 0;
          // The first word is this edge's
          if (b_wr) begin
            mem[{b_base[20:8], b_col}] = masked(mem[{b_base[20:8], b_col}], dq, dqm);
            writes = writes + 1;
          end else begin
            rq_v[cl] = 1'b1;
            rq_a[cl] = {b_base[20:8], b_col};
            reads = reads + 1;
          end
          b_n = 1;
          if (b_n == bl) begin
            if (b_ap) begin open_[ba] = 1'b0; t_pre[ba] = now; end
            b_rd = 1'b0; b_wr = 1'b0;
          end
        end
        4'b0010: begin   // PRECHARGE
          if (addr[10]) begin
            for (i = 0; i < 4; i = i + 1) if (open_[i]) begin open_[i] = 1'b0; t_pre[i] = now; end
          end else if (open_[ba]) begin
            open_[ba] = 1'b0;
            t_pre[ba] = now;
          end
        end
        4'b0001: begin   // REFRESH
          if (open_ != 4'b0000) err("REFRESH with a bank open");
          if (now - t_ref < TRFC - 0.01) err("tRFC (REF to REF)");
          for (i = 0; i < 4; i = i + 1) if (now - t_pre[i] < TRP - 0.01) err("tRP before REF");
          t_ref = now;
          refreshes = refreshes + 1;
        end
        4'b0000: begin   // MODE REGISTER SET
          if (open_ != 4'b0000) err("MRS with a bank open");
          mode_set = 1'b1;
          cl = addr[6:4];
          bl = addr[2:0] == 3'd0 ? 4'd1 : addr[2:0] == 3'd1 ? 4'd2 :
               addr[2:0] == 3'd2 ? 4'd4 : 4'd8;
          if (addr[3]) err("interleaved bursts not modelled");
          if (cl != 3'd2 && cl != 3'd3) err("CAS latency not 2 or 3");
          t_mrs = now;
        end
        default: ;   // NOP, BURST STOP (not used)
      endcase
    end
  end
endmodule
