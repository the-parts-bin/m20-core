// The dumbest SDRAM controller: one clock. It drives this logic and, on the
// same net, the SDRAM's clock pin: no phase shift, no inversion, no delays.
// Read data is sampled on a rising edge of that clock, `lat` cycles after the
// READ left (T command). Does that work, and up to which clock?
//
// Over the UART (115200 8N1), each answered by 'k' or the data:
//   W a d3 d2 d1 d0   write word a of the buffer
//   R a               read word a: d3 d2 d1 d0
//   S b r1 r0         buffer -> SDRAM: all 256 words of bank b, row r
//   L b r1 r0         SDRAM -> buffer
//   T n               read latency in cycles (start: 4 = CL + 1)
// The buffer is a dual port block RAM: this side on port A, bursts on port B.
// test.py drives it.
//
// On the board, one burst at a time, no other traffic: T 2 (sampled 3 cycles
// after the READ) from 108 to 135 MHz, 15360 words right at 135; T 3 at
// 162 MHz; one word in 512 wrong at 189. Read data comes about 21 ns after
// the READ leaves. The clock pin's routing makes the SDRAM's clock late enough
// that a command is caught on the edge that launched it, a cycle early.
`include "clk_sel.vh"
module sdram_dumb (
  input  wire        ext_clk,
  input  wire        rxd,
  output wire        txd,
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
  localparam MHZ = `CLK_MHZ;
  localparam UART_DIV = MHZ * 1000000 / 115200;
  // Enough for tRCD, tRP 18 ns, tRC, tRFC 60 ns, tWR 12 ns up to 200 MHz
  localparam T_RCD = 4, T_RP = 4, T_RFC = 12, T_WR = 3, T_MRD = 3;
  localparam [10:0] MODE = 11'b0000_011_0_011;   // CL 3, sequential, BL 8
  localparam [3:0] C_NOP = 4'b0111, C_ACT = 4'b0011, C_RD = 4'b0101, C_WR = 4'b0100,
                   C_PRE = 4'b0010, C_REF = 4'b0001, C_MRS = 4'b0000;

`ifdef SIM
  wire clk = ext_clk;
`else
  wire clk;
  pll_dumb pll (.clkout(clk), .clkin(ext_clk));
`endif
  assign O_sdram_clk = clk;

  // The buffer
  reg  [31:0] mem [0:255];
  reg  [7:0]  a_addr, b_addr;
  reg  [31:0] a_wd, a_q, b_q;
  reg         a_we, b_we;
  reg  [31:0] dq_in;
  always @(posedge clk) begin
    if (a_we) mem[a_addr] <= a_wd;
    else a_q <= mem[a_addr];
  end
  always @(posedge clk) begin
    if (b_we) mem[b_addr] <= dq_in;
    else b_q <= mem[b_addr];
  end

  // UART
  reg  [15:0] rx_t = 0, tx_t = 0;
  reg  [3:0]  rx_n = 0, tx_n = 0;
  reg  [7:0]  rx_sh = 0, rx_d = 0;
  reg  [9:0]  tx_sh = 10'h3FF;
  reg         rx_s0 = 1, rx_s1 = 1, rx_ok = 0, tx_go = 0;
  reg  [7:0]  tx_d = 0;
  assign txd = tx_sh[0];
  wire tx_busy = tx_n != 0;
  always @(posedge clk) begin
    rx_s0 <= rxd;
    rx_s1 <= rx_s0;
    rx_ok <= 1'b0;
    if (rx_n == 0) begin
      if (!rx_s1) begin
        rx_n <= 4'd10;
        rx_t <= UART_DIV / 2;
      end
    end else if (rx_t != 0) rx_t <= rx_t - 16'd1;
    else begin
      rx_t <= UART_DIV - 1;
      rx_n <= rx_n - 4'd1;
      if (rx_n == 4'd1) begin
        rx_d <= rx_sh;
        rx_ok <= 1'b1;
      end else if (rx_n != 4'd10) rx_sh <= {rx_s1, rx_sh[7:1]};
    end
    if (tx_go) begin
      tx_sh <= {1'b1, tx_d, 1'b0};
      tx_n <= 4'd10;
      tx_t <= UART_DIV - 1;
    end else if (tx_n != 0) begin
      if (tx_t != 0) tx_t <= tx_t - 16'd1;
      else begin
        tx_t <= UART_DIV - 1;
        tx_sh <= {1'b1, tx_sh[9:1]};
        tx_n <= tx_n - 4'd1;
      end
    end
  end

  // SDRAM pins: all registered, nothing else between them and the clock
  reg  [3:0]  cmd = C_NOP;
  reg  [10:0] sa = 0;
  reg  [1:0]  sba = 0;
  reg  [31:0] dq_out = 0;
  reg         dq_oe = 0;
  assign {O_sdram_cs_n, O_sdram_ras_n, O_sdram_cas_n, O_sdram_wen_n} = cmd;
  assign O_sdram_cke = 1'b1;
  assign O_sdram_dqm = 4'd0;
  assign O_sdram_addr = sa;
  assign O_sdram_ba = sba;
  assign IO_sdram_dq = dq_oe ? dq_out : 32'bz;
  always @(posedge clk) dq_in <= IO_sdram_dq;

  // Sequencer
  localparam S_POWER = 0, S_INITP = 1, S_INITR = 2, S_INITM = 3, S_IDLE = 4, S_ACT = 5,
             S_WRITE = 6, S_READ = 7, S_PRE = 8, S_WAIT = 9;
  reg  [3:0]  st = S_POWER;
  reg  [3:0]  st_next = S_IDLE;
  reg  [15:0] t = MHZ * 210;           // 200 us after power-up
  reg  [3:0]  init_n = 0;
  reg  [15:0] ref_t = 0;
  reg  [8:0]  c = 0, got = 0;
  reg         go_w = 0, go_r = 0, burst_w = 0;
  reg  [1:0]  x_bank = 0;
  reg  [10:0] x_row = 0;
  reg  [3:0]  lat = 4'd4;
  reg  [15:0] rd_sr = 0;
  wire        take = rd_sr[lat];
  reg         done = 0;

  always @(posedge clk) begin
    cmd <= C_NOP;
    dq_oe <= 1'b0;
    b_we <= 1'b0;
    done <= 1'b0;
    rd_sr <= {rd_sr[14:0], 1'b0};
    ref_t <= ref_t + 16'd1;
    case (st)
      S_POWER: if (t != 0) t <= t - 16'd1; else st <= S_INITP;
      S_INITP: begin
        cmd <= C_PRE; sa <= 11'h400;
        t <= T_RP; st <= S_WAIT; st_next <= S_INITR; init_n <= 4'd8;
      end
      S_INITR: begin
        if (init_n != 0) begin
          cmd <= C_REF; init_n <= init_n - 4'd1;
          t <= T_RFC; st <= S_WAIT; st_next <= S_INITR;
        end else st <= S_INITM;
      end
      S_INITM: begin
        cmd <= C_MRS; sa <= MODE; sba <= 2'd0;
        t <= T_MRD; st <= S_WAIT; st_next <= S_IDLE;
      end
      S_IDLE: begin
        if (ref_t >= MHZ * 7) begin
          ref_t <= 16'd0;
          cmd <= C_REF;
          t <= T_RFC; st <= S_WAIT; st_next <= S_IDLE;
        end else if (go_w || go_r) begin
          burst_w <= go_w;
          go_w <= 1'b0;
          go_r <= 1'b0;
          st <= S_ACT;
        end
      end
      S_ACT: begin
        cmd <= C_ACT; sba <= x_bank; sa <= x_row;
        c <= 9'd0; got <= 9'd0;
        t <= T_RCD - 1; st <= S_WAIT; st_next <= burst_w ? S_WRITE : S_READ;
      end
      S_WRITE: begin   // word e reaches dq_out two cycles after its address
        c <= c + 9'd1;
        b_addr <= c[7:0];
        if (c >= 9'd2 && c < 9'd258) begin
          dq_oe <= 1'b1;
          dq_out <= b_q;
          if (((c - 9'd2) & 9'd7) == 9'd0) begin
            cmd <= C_WR;
            sa <= {3'b000, 8'(c - 9'd2)};
          end
        end
        if (c == 9'd258) begin
          t <= T_WR; st <= S_WAIT; st_next <= S_PRE;
        end
      end
      S_READ: begin
        if (c < 9'd256) begin
          c <= c + 9'd1;
          rd_sr <= {rd_sr[14:0], 1'b1};
          if (c[2:0] == 3'd0) begin
            cmd <= C_RD;
            sa <= {3'b000, c[7:0]};
          end
        end
        if (take) begin
          b_we <= 1'b1;
          b_addr <= got[7:0];
          got <= got + 9'd1;
        end
        if (got == 9'd256) st <= S_PRE;
      end
      S_PRE: begin
        cmd <= C_PRE; sa <= 11'h400;
        t <= T_RP; st <= S_WAIT; st_next <= S_IDLE;
        done <= 1'b1;
      end
      S_WAIT: if (t != 0) t <= t - 16'd1; else st <= st_next;
      default: st <= S_POWER;
    endcase
    if (cs_go_w) go_w <= 1'b1;
    if (cs_go_r) go_r <= 1'b1;
    if (cs_lat) lat <= rx_d[3:0];
    if (cs_bank) x_bank <= rx_d[1:0];
    if (cs_r1) x_row[10:8] <= rx_d[2:0];
    if (cs_r0) x_row[7:0] <= rx_d;
  end

  // Commands
  reg  [2:0] n = 0;        // bytes still to come
  reg  [7:0] op = 0;
  reg  [1:0] out_n = 0;
  reg        out_on = 0, wait_done = 0, want_read = 0, ack = 0;
  reg  [1:0] rd_wait = 0;
  wire is_b = op == "S" || op == "L";
  wire cs_bank = rx_ok && n == 3'd3 && is_b;
  wire cs_r1 = rx_ok && n == 3'd2 && is_b;
  wire cs_r0 = rx_ok && n == 3'd1 && is_b;
  wire cs_lat = rx_ok && n == 3'd1 && op == "T";
  wire cs_go_w = cs_r0 && op == "S";
  wire cs_go_r = cs_r0 && op == "L";
  always @(posedge clk) begin
    a_we <= 1'b0;
    tx_go <= 1'b0;
    if (rx_ok) begin
      if (n == 0) begin
        op <= rx_d;
        n <= rx_d == "W" ? 3'd5 : rx_d == "R" ? 3'd1 : rx_d == "T" ? 3'd1 : 3'd3;
      end else begin
        n <= n - 3'd1;
        if (op == "W" || op == "R") begin
          if (n == (op == "W" ? 3'd5 : 3'd1)) a_addr <= rx_d;
          if (op == "W" && n != 3'd5) a_wd <= {a_wd[23:0], rx_d};
        end
        if (n == 3'd1) begin
          if (op == "W") begin a_we <= 1'b1; ack <= 1'b1; end
          if (op == "R") rd_wait <= 2'd3;
          if (op == "T") ack <= 1'b1;
          if (is_b) wait_done <= 1'b1;
        end
      end
    end
    if (rd_wait != 0) begin
      rd_wait <= rd_wait - 2'd1;
      if (rd_wait == 2'd1) begin
        out_on <= 1'b1;
        out_n <= 2'd3;
      end
    end
    if (wait_done && done) begin
      wait_done <= 1'b0;
      ack <= 1'b1;
    end
    if (!tx_busy && !tx_go) begin
      if (ack) begin
        ack <= 1'b0;
        tx_d <= "k";
        tx_go <= 1'b1;
      end else if (out_on) begin
        tx_d <= a_q[8 * out_n +: 8];
        tx_go <= 1'b1;
        if (out_n == 0) out_on <= 1'b0;
        out_n <= out_n - 2'd1;
      end
    end
  end
endmodule
