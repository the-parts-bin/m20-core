// SDRAM controller for the GW2AR-18's embedded 64 Mbit SDRAM (2M x 32:
// 4 banks x 2048 rows x 256 columns), with the same interface as the m9b
// HyperRAM controller it replaces: cache line transfers for psram_bridge
// and DMA blocks for the video/audio engine, both through the 64-bit vr_*
// port, on system_clk (108 MHz; the SDRAM runs on the same clock).
//
// Memory layout: plain linear, 32-bit SDRAM word w at byte address 4w; a
// 64-bit vr_* word is two SDRAM words, the lower address in bits 31:0.
// Word address bits: column 7:0, bank 9:8, row 20:10 (a row of a bank is
// 1 KB; lines and DMA blocks are aligned, so never cross one).
//
// Every transfer is ACTIVE, then 8-word bursts (BL = 8) issued back to
// back every 8 cycles, the last one with auto-precharge: no row is left
// open, so there is nothing to track, and a refresh can go in between any
// two transfers. Lines are 2 bursts (16 words), DMA blocks 8 (64 words).
//
// Timing: one clock. system_clk drives this logic and the SDRAM's clock pin,
// with no phase shift. Commands and write data leave on its rising edge. The
// pin's routing delays the SDRAM's clock a little, which is what gives writes
// their margin (see tests/sdram_dumb). Read data goes through an IODELAY and
// an IDDR in each DQ pin's I/O cell: it is sampled on the rising edge
// rd_extra clocks after the earliest, or on the falling edge after that
// (rd_fall), delayed by the IODELAY's taps (dly_*: about 18 ps a step). The
// boot ROM sweeps all three (SDRAM_CFG in soc.v) and keeps the middle of the
// widest window.
//
// Priorities between transfers: refresh, then cache lines (the CPU is
// stalled on them), then DMA blocks, one block at a time so that lines get
// in between.
module sdram_ctrl #(
  // 1: the line requests come from system_clk / 2 (psram_bridge's SYNC):
  // one flop on line_req_toggle instead of a two-flop synchronizer.
  parameter LINE_SYNC = 0,
  // Timings in system_clk cycles (soc.v sets them for 108 MHz; these
  // defaults are for 72 MHz)
  parameter [2:0] CL    = 3'd2,   // CAS latency (mode register)
  parameter       T_RCD = 2,      // ACTIVE to READ/WRITE (18 ns)
  parameter       T_RP  = 2,      // PRECHARGE to ACTIVE (18 ns)
  parameter       T_WR  = 2,      // last write data to PRECHARGE
  parameter       T_RFC = 6,      // REFRESH to anything (60 ns)
  parameter       T_MRD = 3,      // MODE REGISTER SET to anything
  parameter       INIT_WAIT = 16384,  // power-up wait, >= 200 us
  parameter       REF_INT   = 512     // one refresh per <= 15.6 us (4096 / 64 ms)
) (
  input  wire        system_clk,
  input  wire        rst_n,

  // Run-time settings (system_clk domain, static while in use)
  input  wire [1:0]  rd_extra,     // extra read capture delay, cycles
  input  wire        rd_fall,      // and half a cycle more (the falling edge)
  input  wire        dly_dyn,      // the read data's IODELAYs: 0 = no delay;
  input  wire        dly_down,     // 1 = moved a step by each falling edge of
  input  wire        dly_value,    // dly_value (up, or down with dly_down)
  // Transfers start only on one phase of cpu_clk (system_clk / 2): every
  // other system_clk edge, from a free-running toggle here (fixed against
  // cpu_clk once both run; no signal from cpu_clk, whose edges coincide
  // with these). align_off: start on either; align_sel: the other phase.
  input  wire        align_off,
  input  wire        align_sel,
  input  wire        reinit,       // pulse: run the init sequence again
                                   // (after a clock phase change)
  output reg         init_done,

  // DMA requests (as the m9b's hyperram.sv took them): dma_count 256-byte blocks from
  // dma_psram_block (byte address >> 8) on into hr_ram blocks
  // dma_hr_block on.
  input  wire        dma_start,
  input  wire [15:0] dma_psram_block,
  input  wire [4:0]  dma_hr_block,
  input  wire [4:0]  dma_count,
  output reg         dma_busy,

  // Cache line requests from psram_bridge: pending while line_req_toggle
  // != line_ack_toggle; line_write and line_addr (byte address bits 23:6)
  // are stable until the ack.
  input  wire        line_req_toggle,
  input  wire        line_write,
  input  wire [17:0] line_addr,
  output reg         line_ack_toggle,
  output reg         burst_line,

  // vr_* port: refill / DMA data out (vr_write, vr_addr, vr_write_data),
  // write-back data in (vr_read_data, registered one cycle after vr_addr,
  // from the bridge's wbuf while burst_line). A line uses vr_addr[2:0]
  // (the beat), a DMA block vr_addr = {hr block, beat}.
  // The span engine's line requests (rtl/span_engine.v), in this clock
  // domain: pending while eng_req_toggle != eng_ack_toggle; eng_write and
  // eng_addr (byte address bits 22:6) stable until the ack, which comes
  // when the line is all in (a read: through vr_* while x_eng) or all out
  // (a write: eng_rdata and eng_rmask, its byte enables, registered one
  // cycle after vr_addr like the bridge's wbuf). Lowest priority.
  input  wire        eng_req_toggle,
  input  wire        eng_write,
  input  wire [16:0] eng_addr,
  input  wire [63:0] eng_rdata,
  input  wire [7:0]  eng_rmask,
  output reg         eng_ack_toggle,
  output reg         x_eng,        // the current transfer is the engine's

  output reg         vr_read,
  output reg         vr_write,
  output reg  [9:0]  vr_addr,
  input  wire [63:0] vr_read_data,
  output reg  [63:0] vr_write_data,

  // The embedded SDRAM
  output wire        O_sdram_cke,
  output wire        O_sdram_cs_n,
  output wire        O_sdram_ras_n,
  output wire        O_sdram_cas_n,
  output wire        O_sdram_wen_n,
  output wire [3:0]  O_sdram_dqm,
  output wire [10:0] O_sdram_addr,
  output wire [1:0]  O_sdram_ba,
  inout  wire [31:0] IO_sdram_dq
);

  // Commands: {CS#, RAS#, CAS#, WE#}
  localparam [3:0] C_NOP = 4'b0111, C_ACT = 4'b0011, C_RD  = 4'b0101,
                   C_WR  = 4'b0100, C_PRE = 4'b0010, C_REF = 4'b0001,
                   C_MRS = 4'b0000;
  // Mode register: burst length 8, sequential, CAS latency CL, burst writes.
  localparam [10:0] MODE = {4'b0000, CL, 1'b0, 3'b011};

  reg  [3:0]  cmd;
  reg  [10:0] sa;
  reg  [1:0]  sba;
  reg  [31:0] dq_out;
  reg         dq_oe;
  reg  [31:0] dq_in_r;

  assign O_sdram_cke   = 1'b1;
  assign O_sdram_cs_n  = cmd[3];
  assign O_sdram_ras_n = cmd[2];
  assign O_sdram_cas_n = cmd[1];
  assign O_sdram_wen_n = cmd[0];
  reg  [3:0]  dqm;   // write byte masks (the engine's partial lines)
  assign O_sdram_dqm   = dqm;
  assign O_sdram_addr  = sa;
  assign O_sdram_ba    = sba;

  // DQ: each pin's input through an IODELAY into an IDDR, both in its I/O
  // cell; the IDDR gives the rising edge's sample (Q0) and the falling
  // edge's after it (Q1) together at the next rising edge, and dq_in_r takes
  // one of them a cycle later still. (An earlier falling-edge option took
  // the pins with a fabric register, which left the I/O cells unused, and
  // the window shrank.)
  wire [31:0] dq_raw, dq_dly, dq_q0, dq_q1;
  genvar dq_i;
  generate
    for (dq_i = 0; dq_i < 32; dq_i = dq_i + 1) begin : g_dq
      IOBUF buf_i (.O(dq_raw[dq_i]), .IO(IO_sdram_dq[dq_i]), .I(dq_out[dq_i]), .OEN(~dq_oe));
      IODELAY #(.C_STATIC_DLY(0)) dly_i (.DO(dq_dly[dq_i]), .DF(), .DI(dq_raw[dq_i]),
                                         .SDTAP(dly_dyn), .SETN(dly_down), .VALUE(dly_value));
      IDDR ddr_i (.Q0(dq_q0[dq_i]), .Q1(dq_q1[dq_i]), .D(dq_dly[dq_i]), .CLK(system_clk));
    end
  endgenerate
  always @(posedge system_clk) dq_in_r <= rd_fall ? dq_q1 : dq_q0;

  // ---------------------------------------------------------------------
  // Requests
  // ---------------------------------------------------------------------
  reg [1:0] line_req_s;
  always @(posedge system_clk or negedge rst_n) begin
    if (~rst_n) line_req_s <= 2'b00;
    else        line_req_s <= {line_req_s[0], line_req_toggle};
  end
  wire line_req_now = LINE_SYNC ? line_req_s[0] : line_req_s[1];
  reg  line_busy;
  wire line_pending = (line_req_now != line_ack_toggle) && !line_busy;
  reg  eng_busy;
  // Through a flop like the lines' requests: eng_write and eng_addr are
  // sampled while pending, and launched on the same clock as the toggle, so
  // they get a clock more to arrive than it does.
  reg  eng_req_s;
  always @(posedge system_clk or negedge rst_n) begin
    if (~rst_n) eng_req_s <= 1'b0;
    else        eng_req_s <= eng_req_toggle;
  end
  wire eng_pending = (eng_req_s != eng_ack_toggle) && !eng_busy;

  reg [15:0] dma_psram_cur;
  reg [4:0]  dma_hr_cur;
  reg [4:0]  dma_left;
  wire dma_accept = dma_start && !dma_busy;

  reg [11:0] ref_cnt;
  reg        sph = 1'b0;   // the transfers' start phase (above)
  always @(posedge system_clk) sph <= ~sph;
  reg       ref_pending;
  reg       reinit_pending;

  // ---------------------------------------------------------------------
  // Sequencer
  // ---------------------------------------------------------------------
  localparam [2:0] S_POWERUP = 3'd0, S_INIT = 3'd1, S_IDLE = 3'd2,
                   S_XFER = 3'd3, S_WAIT = 3'd4;
  reg [2:0]  state;
  reg [15:0] wait_cnt;
  reg [3:0]  init_step;

  // The transfer being run (latched when it starts)
  reg        x_write, x_line;
  reg [6:0]  x_words;     // 16 or 64
  reg [7:0]  x_col;
  reg [4:0]  x_hr;
  reg [6:0]  k;           // cycles since ACTIVE
  // What to do at the coming edge, computed a cycle ahead from k + 1 (for
  // 162 MHz: straight from k, the window and column arithmetic didn't fit
  // in front of the command and address registers):
  reg        in_win;      // word wi = k - T_RCD is on the bus (commands, write data)
  reg [6:0]  wi;
  reg        cmd_pt;      // ... and starts a burst: READ / WRITE
  reg        last_b;      // ... the last burst (auto-precharge)
  reg [7:0]  col;         // ... its column
  reg        wb_fetch;    // fetch write-back beat (k + 2 - T_RCD) / 2 from wbuf
  reg [2:0]  wb_beat;
  reg        wb_ack;      // a write-back's data is all out: ack it
  reg        x_end;       // the transfer ends
  wire [6:0] kn = k + 7'd1;
  wire [6:0] wn = kn - T_RCD;
  wire [6:0] wpn = kn + 7'd2 - T_RCD;
  // (A read's last beat has to be in before the next transfer changes
  // burst_line and the rest, so its end moves with the capture.)
  wire [6:0] k_end = T_RCD + x_words + (x_write ? (T_WR + T_RP + 1) : 7'd9 + {5'd0, rd_extra});

  // The next transfer, prepared while idle (registered: the arbitration
  // and the address selection took a cycle of their own at 162 MHz). A
  // pending request can't go away while the sequencer is idle, so a
  // decision taken a cycle late is still right.
  reg        p_go, p_line, p_write, p_eng;
  reg [1:0]  p_bank;
  reg [10:0] p_row;
  reg [7:0]  p_col;
  always @(posedge system_clk) begin
    // (cache lines, then DMA, then the span engine)
    p_go    <= line_pending || dma_left != 5'd0 || eng_pending;
    p_eng   <= !line_pending && dma_left == 5'd0 && eng_pending;
    p_line  <= line_pending || (dma_left == 5'd0 && eng_pending);
    p_write <= line_pending ? line_write : dma_left == 5'd0 && eng_pending && eng_write;
    p_bank  <= line_pending ? line_addr[5:4] : dma_left != 5'd0 ? dma_psram_cur[3:2] : eng_addr[5:4];
    p_row   <= line_pending ? line_addr[16:6] : dma_left != 5'd0 ? dma_psram_cur[14:4] : eng_addr[16:6];
    p_col   <= line_pending ? {line_addr[3:0], 4'b0000} :
               dma_left != 5'd0 ? {dma_psram_cur[1:0], 6'd0} : {eng_addr[3:0], 4'b0000};
  end

  // Read capture: a flag per issued word, delayed to when its data is in
  // dq_in_r (CL + 3 + rd_extra edges after the command edge: the IDDR's
  // two registers, then dq_in_r).
  reg  [7:0] rd_sr;
  wire       rd_take = rd_sr[CL + 2 + rd_extra];
  reg  [5:0] rj;          // words captured in this transfer
  reg  [31:0] rd_lo;
  reg        ack_line_rd; // refill: beat 0 written into rbuf at the next edge

  always @(posedge system_clk or negedge rst_n) begin
    if (~rst_n) begin
      state <= S_POWERUP;
      wait_cnt <= 16'd0;
      init_step <= 4'd0;
      init_done <= 1'b0;
      cmd <= C_NOP;
      sa <= 11'd0;
      sba <= 2'd0;
      dq_oe <= 1'b0;
      dq_out <= 32'd0;
      k <= 7'd0;
      in_win <= 1'b0;
      wi <= 7'd0;
      cmd_pt <= 1'b0;
      last_b <= 1'b0;
      col <= 8'd0;
      wb_fetch <= 1'b0;
      wb_beat <= 3'd0;
      wb_ack <= 1'b0;
      x_end <= 1'b0;
      x_write <= 1'b0;
      x_line <= 1'b0;
      x_words <= 7'd16;
      x_col <= 8'd0;
      x_hr <= 5'd0;
      dma_left <= 5'd0;
      dma_psram_cur <= 16'd0;
      dma_hr_cur <= 5'd0;
      ref_cnt <= 12'd0;
      ref_pending <= 1'b0;
      reinit_pending <= 1'b0;
      line_busy <= 1'b0;
      line_ack_toggle <= 1'b0;
      burst_line <= 1'b0;
      vr_read <= 1'b0;
      vr_write <= 1'b0;
      vr_addr <= 10'd0;
      rd_sr <= 8'd0;
      rj <= 6'd0;
      ack_line_rd <= 1'b0;
      eng_busy <= 1'b0;
      eng_ack_toggle <= 1'b0;
      x_eng <= 1'b0;
      dqm <= 4'd0;
    end else begin
      cmd <= C_NOP;
      vr_write <= 1'b0;

      if (dma_accept) begin
        dma_psram_cur <= dma_psram_block;
        dma_hr_cur <= dma_hr_block;
        dma_left <= dma_count;
      end

      if (ref_cnt == 12'd0) begin
        ref_cnt <= REF_INT - 1;
        if (init_done) ref_pending <= 1'b1;
      end else begin
        ref_cnt <= ref_cnt - 12'd1;
      end
      if (reinit) reinit_pending <= 1'b1;

      // Read data: pairs of SDRAM words into 64-bit vr_* words.
      rd_sr <= {rd_sr[6:0], (state == S_XFER) && in_win && !x_write};
      if (rd_take) begin
        rj <= rj + 6'd1;
        if (!rj[0]) begin
          rd_lo <= dq_in_r;
        end else begin
          vr_write_data <= {dq_in_r, rd_lo};
          vr_write <= 1'b1;
          vr_addr <= x_line ? {7'd0, rj[3:1]} : {x_hr, rj[5:1]};
        end
      end
      ack_line_rd <= rd_take && x_line && !x_eng && rj == 6'd1;
      if (ack_line_rd) begin
        line_busy <= 1'b0;
        line_ack_toggle <= ~line_ack_toggle;
      end
      // The engine's read: acked once the last beat is written (the
      // edge after this one)
      if (rd_take && x_eng && rj == 6'd15) begin
        eng_busy <= 1'b0;
        eng_ack_toggle <= ~eng_ack_toggle;
      end

      case (state)
        S_POWERUP: begin
          // >= 200 us of NOPs with the clock running
          wait_cnt <= wait_cnt + 16'd1;
          if (wait_cnt == INIT_WAIT - 1) begin
            state <= S_INIT;
            init_step <= 4'd0;
          end
        end

        S_INIT: begin
          // PRECHARGE ALL, 8 REFRESH, MODE REGISTER SET
          init_done <= 1'b0;
          init_step <= init_step + 4'd1;
          if (init_step == 4'd0) begin
            cmd <= C_PRE;
            sa <= 11'b100_0000_0000;   // A10: all banks
            wait_cnt <= T_RP;
          end else if (init_step <= 4'd8) begin
            cmd <= C_REF;
            wait_cnt <= T_RFC;
          end else begin
            cmd <= C_MRS;
            sa <= MODE;
            sba <= 2'b00;
            wait_cnt <= T_MRD;
            init_done <= 1'b1;
            reinit_pending <= 1'b0;
            ref_pending <= 1'b0;
          end
          state <= S_WAIT;
        end

        S_WAIT: begin
          if (wait_cnt <= 16'd1)
            state <= init_done ? S_IDLE : S_INIT;
          wait_cnt <= wait_cnt - 16'd1;
        end

        S_IDLE: begin
          if (reinit_pending) begin
            state <= S_INIT;
            init_step <= 4'd0;
          end else if (ref_pending) begin
            ref_pending <= 1'b0;
            cmd <= C_REF;
            wait_cnt <= T_RFC;
            state <= S_WAIT;
          end else if (p_go && (align_off || (sph == align_sel))) begin
            // ACTIVE now; the bursts follow from k = T_RCD (T_RCD >= 2, so
            // nothing happens at k = 1).
            cmd <= C_ACT;
            k <= 7'd1;
            in_win <= 1'b0;
            wb_fetch <= 1'b0;
            wb_ack <= 1'b0;
            x_end <= 1'b0;
            rj <= 6'd0;
            vr_addr <= 10'd0;   // a write-back's first beat, fetched from wbuf
            state <= S_XFER;
            sba <= p_bank;
            sa <= p_row;
            x_col <= p_col;
            x_write <= p_write;
            x_line <= p_line;
            x_eng <= p_eng;
            burst_line <= p_line;
            x_words <= p_line ? 7'd16 : 7'd64;
            if (p_eng) begin
              eng_busy <= 1'b1;
            end else if (p_line) begin
              line_busy <= 1'b1;
            end else begin
              x_hr <= dma_hr_cur;
              dma_psram_cur <= dma_psram_cur + 16'd1;
              dma_hr_cur <= dma_hr_cur + 5'd1;
              dma_left <= dma_left - 5'd1;
            end
          end
        end

        S_XFER: begin
          k <= kn;
          // READ/WRITE every 8 words, auto-precharge on the last burst.
          if (in_win && cmd_pt) begin
            cmd <= x_write ? C_WR : C_RD;
            sa <= {last_b, 2'b00, col};
          end
          // Write data: word wi, from the wbuf beat fetched two cycles ago.
          dq_oe <= in_win && x_write;
          dq_out <= x_eng ? (wi[0] ? eng_rdata[63:32] : eng_rdata[31:0])
                          : (wi[0] ? vr_read_data[63:32] : vr_read_data[31:0]);
          dqm <= in_win && x_write && x_eng ? ~(wi[0] ? eng_rmask[7:4] : eng_rmask[3:0]) : 4'd0;
          if (wb_fetch)
            vr_addr <= {7'd0, wb_beat};
          // A write-back is acked once wbuf has been read out.
          if (wb_ack) begin
            if (x_eng) begin
              eng_busy <= 1'b0;
              eng_ack_toggle <= ~eng_ack_toggle;
            end else begin
              line_busy <= 1'b0;
              line_ack_toggle <= ~line_ack_toggle;
            end
          end
          if (x_end) state <= S_IDLE;
          // The same for the next cycle (k + 1)
          in_win   <= kn >= T_RCD && wn < x_words;
          wi       <= wn;
          cmd_pt   <= wn[2:0] == 3'd0;
          last_b   <= wn + 7'd8 == x_words;
          col      <= x_col + wn[5:0];
          wb_fetch <= x_write && !wpn[0] && wpn < x_words;
          wb_beat  <= wpn[3:1];
          wb_ack   <= x_write && kn == T_RCD + x_words;
          x_end    <= kn == k_end;
        end

        default: state <= S_POWERUP;
      endcase
    end
  end

  // DMA busy: from the request until the last block's data is in hr_ram.
  always @(posedge system_clk or negedge rst_n) begin
    if (~rst_n) begin
      dma_busy <= 1'b0;
    end else if (!dma_busy) begin
      if (dma_start) dma_busy <= 1'b1;
    end else if (dma_left == 5'd0 && !dma_accept &&
                 !(state == S_XFER && !x_line)) begin
      dma_busy <= 1'b0;
    end
  end

endmodule
