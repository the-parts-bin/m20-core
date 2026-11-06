`ifdef RAM_PROBE
`include "ram_probe.v"
`endif
`timescale 1ns / 1ps

// Whole-system simulation of rtl/soc.v (VexiiRiscv, boot ROM, bridge,
// SDRAM controller, video/audio engine) with sim/sdram_model.v. The boot ROM
// (a simulation build, bootrom_sim.v: no phase sweep) loads the firmware
// image from the SPI flash model (fw_image.hex at 0x100000, built from
// sim/fw/sim_main.c) into SDRAM and runs it.
// UART output is printed from the UART's write strobe; the UART's baud
// divider is shrunk with a defparam so the program doesn't wait on real
// 115200 baud timing. The video timing is a short frame (858 x 10, 6
// visible lines, set into the video engine with defparams); the firmware
// draws a one-pixel white frame, which is checked pixel by pixel (rgb at
// cycle t is the pixel at cx(t) - 1).
//
// Run with sim/run_soc.sh.
module tb;
  // The SDRAM model's output timing (data valid TAC after its clock edge,
  // held TOH after the next): the datasheet's 5.4 ns access time.
`ifndef TIMEOUT_NS
`define TIMEOUT_NS 40000000
`endif
`ifndef SDRAM_TAC
`define SDRAM_TAC 5.4
`endif

  GSR GSR (.GSRI(1'b1));   // referenced by the Gowin primitive models

  // As on the board: video on the 27 MHz pixel clock, the SDRAM controller
  // on 108 MHz from another PLL (unrelated phase), the CPU at half that, and
  // the SDRAM's clock the controller's delayed by the phase the design asks
  // pll_main for (SDRAM_CFG, sdram_phase: 16ths of a period; 8 inverts it).
  reg pixel_clk = 1'b0;
  always #18.519 pixel_clk = ~pixel_clk;   // 27 MHz
  reg  cpu_clk = 1'b0;                      // 54 MHz: system_clk / 2 (see below)
  reg system_clk = 1'b0;
  initial begin
    #1.3;
    forever #4.6296 system_clk = ~system_clk;   // 108 MHz
  end
  always @(posedge system_clk) cpu_clk <= ~cpu_clk;         // 54 MHz, synchronous
  reg sdram_clk = 1'b0;
  real sdram_delay;
  always @(system_clk) begin
    sdram_delay = dut.sdram_phase * 9.2593 / 16.0;
    sdram_clk <= #(sdram_delay) system_clk;
  end

  reg rst_n = 1'b0;
  reg pix_rst = 1'b0;

  wire txd;

  // HDMI-style timing, as hdmi.sv produces it.
  localparam ACTIVE_W = 720, FRAME_W = 858, ACTIVE_H = 6, FRAME_H = 10;
  reg [11:0] cx = 0;
  reg [9:0]  cy = 0, cy_next = 1;
  always @(posedge pixel_clk) begin
    if (cx == FRAME_W - 1) begin
      cx <= 0;
      cy <= cy_next;
      cy_next <= (cy_next == FRAME_H - 1) ? 10'd0 : cy_next + 1'b1;
    end else begin
      cx <= cx + 1'b1;
    end
  end
  wire [23:0] rgb;
  wire [63:0] audio_pair;
  wire        audio_ready;
  reg         audio_used = 1'b0;
  always @(posedge pixel_clk) audio_used <= audio_ready && !audio_used;
  wire        sdram_cke, sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n;
  wire [3:0]  sdram_dqm;
  wire [10:0] sdram_addr;
  wire [1:0]  sdram_ba;
  wire [31:0] sdram_dq;
  wire [3:0]  sdram_phase;
  wire        flash_clk, flash_cs_n, flash_mosi, flash_miso;
  // USB: no device, just the pull-downs.
  reg usb_clk = 1'b0;
  always #41.667 usb_clk = ~usb_clk;   // 12 MHz
  wire usb_dm, usb_dp;
  pulldown (usb_dm); pulldown (usb_dp);
  pullup (flash_clk); pullup (flash_cs_n); pullup (flash_mosi); pullup (flash_miso);   // as in top.cst
  // SD card: with SD_MODEL (run_sd.sh), sd_card_model.v behind board-like
  // pin delays (SD_OUTD to the card, SD_IND back; the card's output delay
  // is SD_TODLY, 14 ns by default, the SD maximum); else MISO idles high.
  wire sd_clk, sd_cs_n, sd_mosi, sd_miso;
`ifdef SD_MODEL
`ifndef SD_TODLY
`define SD_TODLY 14.0
`endif
`ifndef SD_OUTD
`define SD_OUTD 6.0
`endif
`ifndef SD_IND
`define SD_IND 4.0
`endif
  wire sd_clk_c, sd_cs_n_c, sd_mosi_c, sd_miso_c;
  assign #(`SD_OUTD) sd_clk_c = sd_clk;
  assign #(`SD_OUTD) sd_cs_n_c = sd_cs_n;
  assign #(`SD_OUTD) sd_mosi_c = sd_mosi;
  assign #(`SD_IND) sd_miso = sd_miso_c;
  pullup (sd_miso_c);
  sd_card_model #(.TODLY(`SD_TODLY)) sd (.sclk(sd_clk_c), .cs_n(sd_cs_n_c), .mosi(sd_mosi_c), .miso(sd_miso_c));
`else
  assign sd_miso = 1'b1;
`endif
  spi_flash_model spi_flash (.sclk(flash_clk), .cs_n(flash_cs_n), .mosi(flash_mosi), .miso(flash_miso));

  soc dut (
    .cpu_clk(cpu_clk),
    .rst_n(rst_n),
    .pixel_clk(pixel_clk),
    .pix_rst(pix_rst),
    .system_clk(system_clk),
    .rxd(1'b1),
    .txd(txd),
    .x_cnt(cx),
    .y_cnt(cy),
    .y_cnt_next(cy_next),
    .frame_cnt(32'd0),
    .rgb(rgb),
    .audio_pair(audio_pair),
    .audio_ready(audio_ready),
    .audio_used(audio_used),
    .audio_frame_counter(),
    .flash_clk(flash_clk),
    .flash_cs_n(flash_cs_n),
    .flash_mosi(flash_mosi),
    .flash_miso(flash_miso),
    .usb_clk(usb_clk),
    .usb_dm(usb_dm),
    .usb_dp(usb_dp),
    .sd_clk(sd_clk),
    .sd_cs_n(sd_cs_n),
    .sd_mosi(sd_mosi),
    .sd_miso(sd_miso),
    .sdram_phase(sdram_phase),
    .O_sdram_cke(sdram_cke),
    .O_sdram_cs_n(sdram_cs_n),
    .O_sdram_ras_n(sdram_ras_n),
    .O_sdram_cas_n(sdram_cas_n),
    .O_sdram_wen_n(sdram_wen_n),
    .O_sdram_dqm(sdram_dqm),
    .O_sdram_addr(sdram_addr),
    .O_sdram_ba(sdram_ba),
    .IO_sdram_dq(sdram_dq)
  );
  // Fast UART (the divider register, 8 clocks per bit) so the program
  // doesn't wait on real 115200 baud timing.
  initial force dut.UART.div = 16'd8;
  defparam dut.video.ACTIVE_W = ACTIVE_W;
  defparam dut.video.FRAME_W = FRAME_W;
  defparam dut.video.FETCH_X = 736;
  defparam dut.video.AUDIO_X0 = 744;
  defparam dut.video.AUDIO_X1 = 840;
  defparam dut.video.ACTIVE_H = ACTIVE_H;
  defparam dut.video.FRAME_H = FRAME_H;

  // Frame checker: once video is on and a whole frame has been fetched,
  // every visible pixel must be white on rows 0 and ACTIVE_H - 1 and at
  // columns 0 and ACTIVE_W - 1, black elsewhere; everything else black.
  integer frames_on = 0, pix_checked = 0, pix_errors = 0;
  reg [11:0] px;
  reg [23:0] want;
  always @(posedge pixel_clk) begin
    if (cx == 0 && cy == 0 && dut.video_enable_pix) frames_on = frames_on + 1;
    if (frames_on >= 2) begin
      if (cx >= 1 && cx <= ACTIVE_W && cy < ACTIVE_H) begin
        px = cx - 1;
        want = (cy == 0 || cy == ACTIVE_H - 1 || px == 0 || px == ACTIVE_W - 1) ? 24'hFFFFFF : 24'h000000;
        pix_checked = pix_checked + 1;
      end else begin
        want = 24'h000000;
      end
      if (rgb !== want && !(cx == 0 && cy == 0)) begin
        pix_errors = pix_errors + 1;
        if (pix_errors <= 8) $display("  pixel at cx %0d cy %0d: %h, expected %h", cx, cy, rgb, want);
      end
    end
  end

`include "vexii_mem_init.vh"

  // An undriven DQ reads as garbage on the board; here pull-ups, so that a
  // capture at a bad phase can't put a z (X) into the CPU.
  genvar dqi;
  generate for (dqi = 0; dqi < 32; dqi = dqi + 1) begin : dq_pu
    pullup (sdram_dq[dqi]);
  end endgenerate
  sdram_model #(.TAC(`SDRAM_TAC)) sdram (
    .clk(sdram_clk), .cke(sdram_cke), .cs_n(sdram_cs_n), .ras_n(sdram_ras_n),
    .cas_n(sdram_cas_n), .we_n(sdram_wen_n), .dqm(sdram_dqm), .addr(sdram_addr),
    .ba(sdram_ba), .dq(sdram_dq)
  );

  // UART output, one line at a time; stop on "done".
  reg [8*160-1:0] line = 0;
  always @(posedge cpu_clk) begin
    if (dut.UART.tx_wr && dut.UART.tx_left == 4'd0) begin
      if (dut.UART.tx_data == 8'h0a) begin
        $display("%t uart: %0s", $realtime, line);
        if (line[8*4-1:0] == "done") begin
          $display("line transfers: %0d refills, %0d write-backs", refills, writebacks);
          $display("sdram model: %0d words read, %0d written, %0d refreshes, %0d ERRORS",
                   sdram.reads, sdram.writes, sdram.refreshes, sdram.errors);
`ifdef SD_MODEL
          $display("sd model: %0d commands, %0d MOSI setup errors", sd.commands, sd.setup_errors);
`endif
          $display("video: %s, %0d visible pixels checked over %0d frames, %0d errors",
                   (pix_errors == 0 && pix_checked > 0) ? "PASS" : "FAIL", pix_checked, frames_on - 1, pix_errors);
          $finish;
        end
        line = 0;
      end else begin
        line = {line[8*159-1:0], dut.UART.tx_data};
      end
    end
  end

  // Count cache line transfers through the bridge.
  integer refills = 0, writebacks = 0;
  reg prev_req = 1'b0;
  always @(posedge cpu_clk) begin
    if (dut.bridge.line_req_toggle != prev_req) begin
      if (dut.bridge.line_write) writebacks = writebacks + 1;
      else                       refills    = refills + 1;
    end
    prev_req <= dut.bridge.line_req_toggle;
  end

  // Miss trace: every step of the data L1 line transfers for PSRAM lines
  // 0x28000 .. 0x283FF (sim_main.c's miss test), in CPU cycles since the
  // CPU's request, until the CPU's next I/O access (its CLOCK_CNT read).
  integer cc = 0, t_req = 0, beats = 0, rwords = 0;
  reg tr = 1'b0, p_fl1 = 1'b0, p_dl1 = 1'b0, p_lrt = 1'b0, p_lat = 1'b0, p_cs = 1'b1, p_dio = 1'b0, p_busy = 1'b0;
  // the traced lines, or (once they have started) the dirty victims at
  // 0x14100 .. 0x142FF that go out first
  reg armed = 1'b0;
  wire tr_line = (dut.dl1_adr[19:3] >= 17'hA00 && dut.dl1_adr[19:3] < 17'hA10) ||   // PSRAM lines
                 (armed && dut.dl1_adr[19:3] >= 17'h504 && dut.dl1_adr[19:3] < 17'h50C);
  always @(posedge cpu_clk) if (dut.dl1_cyc && dut.dl1_adr[19:3] == 17'hA00) armed <= 1'b1;
  task ev(input [8*40-1:0] what);
    $display("  miss +%0d cpu cycles (%0t): %0s", cc - t_req, $realtime, what);
  endtask
  always @(posedge system_clk) begin
    // on system_clk to see the controller's steps (cc counts cpu cycles)
    if (tr) begin
      if (dut.bridge.line_req_toggle != p_lrt) ev(dut.bridge.line_write ? "bridge: write-back request out" : "bridge: refill request out");
      if (dut.sdram_instance.line_busy && !p_busy) ev("ctrl: accepted (ACTIVE)");
      if (!sdram_cs_n && sdram_ras_n && !sdram_cas_n) ev(sdram_wen_n ? "ctrl: READ" : "ctrl: WRITE");
      if (dut.bridge.rbuf_we) begin
        if (rwords == 0) ev("ctrl: first refill word into rbuf");
        if (rwords == 7) ev("ctrl: last refill word into rbuf");
        rwords = rwords + 1;
      end
      if (dut.sdram_instance.line_ack_toggle != p_lat) ev("ctrl: ack toggled");
    end
    p_lrt <= dut.bridge.line_req_toggle;
    p_busy <= dut.sdram_instance.line_busy;
    p_lat <= dut.sdram_instance.line_ack_toggle;
  end
  always @(posedge cpu_clk) begin
    cc = cc + 1;
    if (dut.dl1_cyc && !p_dl1 && tr_line) begin
      if (!tr) begin
        tr = 1'b1; t_req = cc; rwords = 0;
        $display("miss trace: line %h", {dut.dl1_adr[20:3], 6'b0});
      end
      ev(dut.dl1_we ? "cpu: dl1 write-back cycle starts" : "cpu: dl1 refill cycle starts");
      beats = 0;
    end
    if (tr && dut.dl1_ack) begin
      if (beats == 0) ev("bridge: first beat acked to cpu");
      beats = beats + 1;
      if (dut.dl1_cti == 3'b111) ev("bridge: last beat acked to cpu");
    end
    if (tr && !dut.dl1_cyc && p_dl1) ev("cpu: dl1 cycle ends");
    if (tr && dut.dio_cyc && !p_dio) begin
      ev("cpu: next I/O access (CLOCK_CNT)");
      tr = 1'b0;
    end
    if (tr && dut.fl1_cyc && !p_fl1) ev("cpu: fetch L1 refill cycle starts");
    if (tr && !dut.fl1_cyc && p_fl1) ev("cpu: fetch L1 refill cycle ends");
    p_fl1 <= dut.fl1_cyc;
    p_dl1 <= dut.dl1_cyc;
    p_dio <= dut.dio_cyc;
  end


  initial begin
    if ($test$plusargs("fst")) begin
      $dumpfile("soc.fst");
      $dumpvars(0, tb);
    end
    repeat (20) @(posedge cpu_clk);
    rst_n = 1'b1;
    // pix_rst: a clean pulse on the pixel clock (on the board it's rst_pix);
    // non-blocking so the design sees it.
    repeat (4) @(posedge pixel_clk);
    pix_rst <= 1'b1;
    repeat (4) @(posedge pixel_clk);
    pix_rst <= 1'b0;
  end

  // +lines: every line request to the controller and every ack
  reg lq_p = 1'b0, la_p = 1'b0;
  always @(posedge system_clk) if ($test$plusargs("lines")) begin
    if (dut.line_req_toggle != lq_p)
      $display("%t line %s %h", $realtime, dut.line_write ? "WB    " : "REFILL", {dut.line_addr, 6'b0});
    if (dut.line_ack_toggle != la_p)
      $display("%t line ack", $realtime);
    lq_p <= dut.line_req_toggle;
    la_p <= dut.line_ack_toggle;
  end

  // fw_ww's condition, counted: a partial store at the data L1's control stage
  // while a writeback took the read of the bank it hits (LsuL1Plugin's bankNotRead)
`ifdef RAM_PROBE
  // The RAMs' own ports, after tools/vexii_safe_ram.py
  `define C dut.CPU
  ram_probe #("fetch bank", 10) p_c0(dut.cpu_clk, `C.FetchL1Plugin_logic_banks_0_mem_pw, `C.FetchL1Plugin_logic_banks_0_mem_pa,
    `C.FetchL1Plugin_logic_banks_0_read_cmd_valid && !`C.FetchL1Plugin_logic_banks_0_mem_hit, `C.FetchL1Plugin_logic_banks_0_read_cmd_payload);
  ram_probe #("fetch tags", 7) p_c1(dut.cpu_clk, `C.FetchL1Plugin_logic_ways_0_mem_pw, `C.FetchL1Plugin_logic_ways_0_mem_pa,
    `C.FetchL1Plugin_logic_ways_0_read_cmd_valid && !`C.FetchL1Plugin_logic_ways_0_mem_hit, `C.FetchL1Plugin_logic_ways_0_read_cmd_payload);
  ram_probe #("lsu bank 0 lo", 10) p_c2(dut.cpu_clk, `C.LsuL1Plugin_logic_banks_0_mem_symbol0_pw, `C.LsuL1Plugin_logic_banks_0_mem_symbol0_pa,
    `C.LsuL1Plugin_logic_banks_0_read_cmd_valid && !`C.LsuL1Plugin_logic_banks_0_mem_symbol0_hit, `C.LsuL1Plugin_logic_banks_0_read_cmd_payload);
  ram_probe #("lsu bank 0 hi", 10) p_c3(dut.cpu_clk, `C.LsuL1Plugin_logic_banks_0_mem_symbol1_pw, `C.LsuL1Plugin_logic_banks_0_mem_symbol1_pa,
    `C.LsuL1Plugin_logic_banks_0_read_cmd_valid && !`C.LsuL1Plugin_logic_banks_0_mem_symbol1_hit, `C.LsuL1Plugin_logic_banks_0_read_cmd_payload);
  ram_probe #("lsu bank 1 lo", 10) p_c4(dut.cpu_clk, `C.LsuL1Plugin_logic_banks_1_mem_symbol0_pw, `C.LsuL1Plugin_logic_banks_1_mem_symbol0_pa,
    `C.LsuL1Plugin_logic_banks_1_read_cmd_valid && !`C.LsuL1Plugin_logic_banks_1_mem_symbol0_hit, `C.LsuL1Plugin_logic_banks_1_read_cmd_payload);
  ram_probe #("lsu bank 1 hi", 10) p_c5(dut.cpu_clk, `C.LsuL1Plugin_logic_banks_1_mem_symbol1_pw, `C.LsuL1Plugin_logic_banks_1_mem_symbol1_pa,
    `C.LsuL1Plugin_logic_banks_1_read_cmd_valid && !`C.LsuL1Plugin_logic_banks_1_mem_symbol1_hit, `C.LsuL1Plugin_logic_banks_1_read_cmd_payload);
  ram_probe #("lsu tags 0", 7) p_c6(dut.cpu_clk, `C.LsuL1Plugin_logic_ways_0_mem_pw, `C.LsuL1Plugin_logic_ways_0_mem_pa,
    `C.LsuL1Plugin_logic_ways_0_lsuRead_cmd_valid && !`C.LsuL1Plugin_logic_ways_0_mem_hit, `C.LsuL1Plugin_logic_ways_0_lsuRead_cmd_payload);
  ram_probe #("lsu tags 1", 7) p_c7(dut.cpu_clk, `C.LsuL1Plugin_logic_ways_1_mem_pw, `C.LsuL1Plugin_logic_ways_1_mem_pa,
    `C.LsuL1Plugin_logic_ways_1_lsuRead_cmd_valid && !`C.LsuL1Plugin_logic_ways_1_mem_hit, `C.LsuL1Plugin_logic_ways_1_lsuRead_cmd_payload);
  ram_probe #("lsu shared", 7) p_c8(dut.cpu_clk, `C.LsuL1Plugin_logic_shared_mem_pw, `C.LsuL1Plugin_logic_shared_mem_pa,
    `C.LsuL1Plugin_logic_shared_lsuRead_cmd_valid && !`C.LsuL1Plugin_logic_shared_mem_hit, `C.LsuL1Plugin_logic_shared_lsuRead_cmd_payload);
  ram_probe #("btb", 9) p_c9(dut.cpu_clk, `C.BtbPlugin_logic_mem_pw, `C.BtbPlugin_logic_mem_pa,
    `C.BtbPlugin_logic_memDp_rp_cmd_valid && !`C.BtbPlugin_logic_mem_hit, `C.BtbPlugin_logic_memDp_rp_cmd_payload);
`endif
`ifdef WW_PROBE
  integer ww_hits = 0, ww_wb = 0;
  always @(posedge dut.cpu_clk) begin
    if (dut.CPU.LsuL1Plugin_logic_banks_0_usedByWriteback || dut.CPU.LsuL1Plugin_logic_banks_1_usedByWriteback) ww_wb = ww_wb + 1;
    if (dut.CPU.execute_ctrl3_down_LsuL1_SEL_lane0 && dut.CPU.execute_ctrl3_down_LsuL1_STORE_lane0
        && dut.CPU.execute_ctrl3_down_LsuL1_MASK_lane0 != 4'hF
        && dut.CPU.LsuL1Plugin_logic_lsu_ctrl_bankNotRead) begin
      ww_hits = ww_hits + 1;
      if (ww_hits <= 4) $display("%t ww: partial store on a busy bank, %0d", $realtime, ww_hits);
    end
  end
  integer ww_n = 0;
  integer ww_rec = 0;
  always @(posedge dut.cpu_clk) if ($realtime > 7000000.0 && ww_n < 1200) begin
   if (dut.CPU.LsuL1Plugin_logic_banks_0_usedByWriteback || dut.CPU.LsuL1Plugin_logic_banks_1_usedByWriteback) ww_rec = 14;
   if (ww_rec > 0) begin
    ww_rec = ww_rec - 1;
    ww_n = ww_n + 1;
    $display("c wb %b%b sel %b st %b ld %b pf %b mask %h hits %b busy %b frz %b adr %h", dut.CPU.LsuL1Plugin_logic_banks_1_usedByWriteback, dut.CPU.LsuL1Plugin_logic_banks_0_usedByWriteback,
      dut.CPU.execute_ctrl3_down_LsuL1_SEL_lane0, dut.CPU.execute_ctrl3_down_LsuL1_STORE_lane0, dut.CPU.execute_ctrl3_down_LsuL1_LOAD_lane0, dut.CPU.execute_ctrl3_down_LsuL1_PREFETCH_lane0,
      dut.CPU.execute_ctrl3_down_LsuL1_MASK_lane0, dut.CPU.execute_ctrl3_down_LsuL1Plugin_logic_WAYS_HITS_lane0, dut.CPU.execute_ctrl3_down_LsuL1Plugin_logic_BANK_BUSY_REMAPPED_lane0, dut.CPU.execute_freeze_valid, dut.CPU.execute_ctrl3_down_LsuL1_MIXED_ADDRESS_lane0);
   end
  end
  final $display("ww probe: %0d partial stores on a busy bank, %0d writeback read cycles", ww_hits, ww_wb);
`endif

  // +status: the SDRAM controller's and the bridge's state every 2 ms
  initial if ($test$plusargs("status")) forever begin
    #2000000;
    $display("%t status: ctrl state %0d init_done %b line req %b ack %b busy %b dma_left %0d; bridge rd_wait %b rd_valid %b wb_held %b; dl1_cyc %b fl1_cyc %b adr %h; model reads %0d writes %0d errors %0d",
      $realtime, dut.sdram_instance.state, dut.sdram_instance.init_done, dut.line_req_toggle,
      dut.line_ack_toggle, dut.sdram_instance.line_busy, dut.sdram_instance.dma_left,
      dut.bridge.rd_wait, dut.bridge.rd_valid, dut.bridge.wb_held, dut.dl1_cyc, dut.fl1_cyc,
      {dut.mb_adr, 3'b000}, sdram.reads, sdram.writes, sdram.errors);
    $display("  pc (execute stage 2): %h", dut.CPU.execute_ctrl2_down_PC_lane0);
    $display("  sdram words at 0x814000: %h %h %h %h", sdram.mem[21'h5000], sdram.mem[21'h5001], sdram.mem[21'h5002], sdram.mem[21'h5003]);
  end

  initial begin
    #`TIMEOUT_NS;
    $display("TIMEOUT");
    $finish;
  end
endmodule
