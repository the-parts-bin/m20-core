// VexiiRiscv SoC for the Tang Nano 20K (m20): clocks, resets and the
// video/audio side here; CPU, memories and the SDRAM path in soc.v.
//
// 720x480 59.94 Hz: pll_hdmi makes the 135 MHz TMDS bit clock from the
// 27 MHz oscillator, and a CLKDIV /5 of it the 27 MHz pixel clock. pll_main
// makes system_clk (108 MHz: the SDRAM controller, and the CPU at half of
// it) and the SDRAM's clock (the same, phase-shifted); the USB core's
// 12 MHz is system_clk / 9.

`include "soc.v"

module top (
  input  wire       ext_clk,  // 27 MHz onboard oscillator
  input  wire       hdmi_ref, // 74.25 MHz from the MS5351 (see the README: HDMI clock)
  input  wire       reset,    // button S1, active high (pressed = 1)
  input  wire       rxd,      // UART RX (from the BL616)
  output wire       txd,      // UART TX (to the BL616)
  output wire [5:0] led,      // onboard LEDs, active low

  // SPI flash (on-board W25Q64, 8 MB: the bitstream, then the firmware)
  output wire       flash_clk,
  output wire       flash_cs_n,
  output wire       flash_mosi,
  input  wire       flash_miso,

  // SD card (SPI mode; DAT1/DAT2 held high)
  output wire       sd_clk,
  output wire       sd_cs_n,
  output wire       sd_mosi,
  input  wire       sd_miso,
  output wire       sd_dat1,
  output wire       sd_dat2,

  // USB (low speed, keyboard/mouse/gamepad): D- / D+ with 15k pull-downs
  inout  wire       usb_dm,
  inout  wire       usb_dp,
  inout  wire       usb2_dm,  // second port
  inout  wire       usb2_dp,

  // HDMI output
  output            tmds_clk_p,
  output            tmds_clk_n,
  output     [2:0]  tmds_data_p,  // r,g,b
  output     [2:0]  tmds_data_n,

  // Embedded SDRAM (64 Mbit, 32 bits wide; these names are the GW2AR's
  // internal connections, no pin constraints needed)
  output wire        O_sdram_clk,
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

  // -------------------------------------------------------------------
  // Clock / reset
  // -------------------------------------------------------------------

  wire system_clk;      // 108 MHz  (SDRAM controller)
  wire sdram_clk;       // 108 MHz  (SDRAM clock pin, phase-shifted)
  wire usb_clk;         // 12 MHz   (USB HID host core: system_clk / 9)
  wire hdmi_bit_clk;    // 371.25 MHz  (TMDS, DDR 10:1)
  wire pixel_clk;       // 74.25 MHz   (hdmi_bit_clk / 5: video, audio)
  wire cpu_clk;         // 54 MHz   (system_clk / 2: CPU, I/O)
  wire hdmi_pixel_clk = pixel_clk;
  wire pll_lock;
  wire [3:0] sdram_phase;   // SDRAM_CFG (soc.v), the boot ROM's sweep
  wire sdram_ready;

  pll_main pll_main_instance(
    .clkout(system_clk),
    .clkoutp(sdram_clk),
    .clkoutd(),
    .lock(pll_lock),
    .psda(sdram_phase),
    .clkin(ext_clk)
  );
  assign O_sdram_clk = sdram_clk;

  // The USB core needs 12 MHz (8 clocks per low-speed bit, within 1.5%):
  // system_clk / 9 from a counter, high for 4 cycles of 9. (A clock from
  // logic, its own group in top.sdc; the core only meets the rest of the
  // design through the synchronizers in usb_port.v.)
  reg [3:0] usb_cnt = 4'd0;
  reg       usb_clk_r = 1'b0;
  always @(posedge system_clk) begin
    usb_cnt   <= usb_cnt == 4'd8 ? 4'd0 : usb_cnt + 4'd1;
    usb_clk_r <= usb_cnt < 4'd4;
  end
  assign usb_clk = usb_clk_r;

  // The CPU runs at system_clk / 2, from the same clock tree as the SDRAM
  // controller, so the bridge between them is synchronous (timed as one
  // design, no synchronizers). Everything the CPU exchanges with the
  // pixel clock goes through the synchronizers in soc.v.
  CLKDIV #(.DIV_MODE("2"), .GSREN("false")) cpu_div (
    .HCLKIN(system_clk),
    .RESETN(1'b1),
    .CALIB(1'b0),
    .CLKOUT(cpu_clk)
  );

  // clkin: 74.25 MHz from the board's clock generator; clkout: 371.25 MHz.
  // (From the 27 MHz oscillator it's * 55 / 4, a 6.75 MHz comparison
  // frequency: enough jitter at 720p that a picky monitor lost the data.)
  pll_hdmi pll_hdmi_instance(
    .clkout(hdmi_bit_clk),
    .clkin(hdmi_ref)
  );

  // The serializers' parallel clock has to be phase-aligned with their
  // serial clock, so the pixel clock is the serial clock divided down.
  CLKDIV #(.DIV_MODE("5"), .GSREN("false")) pixel_div (
    .HCLKIN(hdmi_bit_clk),
    .RESETN(1'b1),
    .CALIB(1'b0),
    .CLKOUT(pixel_clk)
  );

  // Stretch reset for a few thousand cycles after power-up / button
  // release: some BRAM implementations return garbage for the first
  // few microseconds, and this also debounces the reset button.
  // The UART's receiver resets the whole system, like the button, when it
  // sees "\x1bM9BRESET" (see uart.v), whatever the CPU is doing: tools/run.py
  // uses it before each upload.
  wire uart_reset;

  // The UART goes to the BL616 (its USB serial port). (The m9b also had
  // a second port for an external adapter; not wired up here yet.)
  wire uart_tx;
  wire uart_rx = rxd;
  assign txd = uart_tx;

  // The reset counter runs on the CPU clock, whose domain the UART's reset
  // request comes from; the pixel domain's reset is synchronized from it.
  reg [15:0] reset_cnt = 0;
  wire rst_n = &reset_cnt;
  wire hard_reset = reset | ~pll_lock;   // the button, or pll_main not locked
  always @(posedge cpu_clk or posedge hard_reset) begin
    if (hard_reset)
      reset_cnt <= 0;
    else if (uart_reset)
      reset_cnt <= 0;
    else if (!rst_n)
      reset_cnt <= reset_cnt + 1'b1;
  end

  // Active-high reset for the video/audio logic and the serializers.
  reg rst_pix_s = 1'b1, rst_pix = 1'b1;
  always @(posedge pixel_clk) begin
    rst_pix_s <= ~rst_n;
    rst_pix <= rst_pix_s;
  end

  // -------------------------------------------------------------------
  // Audio and image generation
  // -------------------------------------------------------------------
  wire[11:0] x_cnt;
  wire[9:0] y_cnt;
  wire[9:0] y_cnt_next;
  wire [23:0]color;

  // Free-running video-timing counters, exposed read-only to the CPU (see
  // soc.v; CLOCK_CNT itself is counted in soc.v, on the CPU clock). frame_cnt
  // increments once per frame (detected at the first pixel of a frame,
  // x_cnt==0 && y_cnt==0, which -- since x_cnt increments every cycle
  // with no stalls -- is true for exactly one pixel clock cycle per
  // frame).
  reg [31:0] frame_cnt;

  always @(posedge hdmi_pixel_clk) begin
    if (rst_pix) begin
      frame_cnt <= 32'd0;
    end else begin
      if (x_cnt == 12'd0 && y_cnt == 10'd0) begin
        frame_cnt <= frame_cnt + 1'b1;
      end
    end
  end

  // Picture and sound come from the video/audio engine in soc.v.
  reg [15:0] audio_sample_data[1:0] [1:0];
  wire [23:0] soc_rgb;
  wire [63:0] soc_audio_pair;
  wire [6:0]  soc_audio_frame_counter;
  wire        soc_audio_ready;
  wire [23:0] rgb;
  logic [2:0] tmds;
  logic       tmds_clock;
  reg  [6:0]  audio_frame_counter;
  reg         audio_sample_ready;
  wire        audio_sample_used;

  assign rgb = soc_rgb;
  always @(*) begin
    audio_sample_ready  = soc_audio_ready;
    audio_frame_counter = soc_audio_frame_counter;
    audio_sample_data[0][0] = soc_audio_pair[15:0];
    audio_sample_data[0][1] = soc_audio_pair[31:16];
    audio_sample_data[1][0] = soc_audio_pair[47:32];
    audio_sample_data[1][1] = soc_audio_pair[63:48];
  end
  wire soc_audio_used = audio_sample_used;

  hdmi hdmi_instance(
    .clk_pixel_x5(hdmi_bit_clk),
    .clk_pixel(hdmi_pixel_clk),
    .reset(rst_pix),
    .serializer_reset(rst_pix),
    .rgb(rgb),
    .audio_sample_data(audio_sample_data),
    .audio_sample_ready(audio_sample_ready),
    .audio_sample_used(audio_sample_used),
    .audio_frame_counter(audio_frame_counter),
    .tmds(tmds),
    .tmds_clock(tmds_clock),
    .cx(x_cnt),
    .cy(y_cnt),
    .cy_next(y_cnt_next)
  );

  // Output driver section.
  ELVDS_OBUF tmds_r (.I(tmds[2]), .O(tmds_data_p[2]), .OB(tmds_data_n[2]));
  ELVDS_OBUF tmds_g (.I(tmds[1]), .O(tmds_data_p[1]), .OB(tmds_data_n[1]));
  ELVDS_OBUF tmds_b (.I(tmds[0]), .O(tmds_data_p[0]), .OB(tmds_data_n[0]));
  ELVDS_OBUF tmds_clk (.I(tmds_clock), .O(tmds_clk_p), .OB(tmds_clk_n));

  // -------------------------------------------------------------------
  // CPU, memories, PSRAM
  // -------------------------------------------------------------------
  soc soc_instance (
    .cpu_clk(cpu_clk),
    .rst_n(rst_n),
    .pixel_clk(pixel_clk),
    .pix_rst(rst_pix),
    .system_clk(system_clk),
    .rxd(uart_rx),
    .txd(uart_tx),
    .uart_reset(uart_reset),
    .x_cnt(x_cnt),
    .y_cnt(y_cnt),
    .y_cnt_next(y_cnt_next),
    .frame_cnt(frame_cnt),
    .rgb(soc_rgb),
    .audio_pair(soc_audio_pair),
    .audio_ready(soc_audio_ready),
    .audio_used(soc_audio_used),
    .audio_frame_counter(soc_audio_frame_counter),
    .flash_clk(flash_clk),
    .flash_cs_n(flash_cs_n),
    .flash_mosi(flash_mosi),
    .flash_miso(flash_miso),
    .sd_clk(sd_clk),
    .sd_cs_n(sd_cs_n),
    .sd_mosi(sd_mosi),
    .sd_miso(sd_miso),
    .usb_clk(usb_clk),
    .usb_dm(usb_dm),
    .usb_dp(usb_dp),
    .usb2_dm(usb2_dm),
    .usb2_dp(usb2_dp),
    .sdram_phase(sdram_phase),
    .sdram_ready(sdram_ready),
    .O_sdram_cke(O_sdram_cke),
    .O_sdram_cs_n(O_sdram_cs_n),
    .O_sdram_ras_n(O_sdram_ras_n),
    .O_sdram_cas_n(O_sdram_cas_n),
    .O_sdram_wen_n(O_sdram_wen_n),
    .O_sdram_dqm(O_sdram_dqm),
    .O_sdram_addr(O_sdram_addr),
    .O_sdram_ba(O_sdram_ba),
    .IO_sdram_dq(IO_sdram_dq)
  );


  // -------------------------------------------------------------------
  // Heartbeat LED: purely cosmetic, confirms the design is alive even
  // without a terminal attached. LEDs on the Tang Nano 20K are active low.
  // -------------------------------------------------------------------
  // Bring-up status on the other LEDs (on = true): 1 pll_main locked,
  // 2 cpu_clk running (blinks), 3 out of reset, 4 SDRAM initialized,
  // 5 system_clk running (blinks).
  reg [23:0] blink_cnt = 0;
  always @(posedge ext_clk) blink_cnt <= blink_cnt + 1'b1;
  reg [25:0] cpu_blink = 0;
  always @(posedge cpu_clk) cpu_blink <= cpu_blink + 1'b1;
  reg [26:0] sys_blink = 0;
  always @(posedge system_clk) sys_blink <= sys_blink + 1'b1;
  assign led = {~sys_blink[26], ~sdram_ready, ~rst_n, ~cpu_blink[25], ~pll_lock, ~blink_cnt[23]};
  assign sd_dat1 = 1'b1;
  assign sd_dat2 = 1'b1;



endmodule
