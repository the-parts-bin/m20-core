// pll_main for the GW2AR-18 (Tang Nano 20K), written by hand from Gowin's
// rPLL template (UG286):
//
//   clkout  = 27 * 40 / 9 = 120 MHz (VCO 960 MHz): system_clk, the SDRAM
//             controller (and the CPU through a CLKDIV /2 in top.v)
//   clkoutp = the same 108 MHz, phase-shifted: the SDRAM's clock pin. The
//             phase comes from the psda input (22.5 degree steps, 8 =
//             180 degrees), set at run time (SDRAM_CFG in soc.v) so that
//             the boot ROM can sweep it on the board. The duty cycle input
//             is the falling edge's position, so psda + 8 keeps it at 50%.
//   clkoutd = clkout / 2 (unused: the USB core's 12 MHz is 108 / 9,
//             which the PLL's even divider can't make; top.v divides it)
module pll_main (clkout, clkoutp, clkoutd, lock, psda, clkin);

output clkout;
output clkoutp;
output clkoutd;
output lock;
input [3:0] psda;
input clkin;

wire clkoutd3_o;
wire gw_gnd;

assign gw_gnd = 1'b0;

wire [3:0] dutyda = psda + 4'd8;

rPLL rpll_inst (
    .CLKOUT(clkout),
    .LOCK(lock),
    .CLKOUTP(clkoutp),
    .CLKOUTD(clkoutd),
    .CLKOUTD3(clkoutd3_o),
    .RESET(gw_gnd),
    .RESET_P(gw_gnd),
    .CLKIN(clkin),
    .CLKFB(gw_gnd),
    .FBDSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
    .IDSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
    .ODSEL({gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd,gw_gnd}),
    .PSDA(psda),
    .DUTYDA(dutyda),
    .FDLY({gw_gnd,gw_gnd,gw_gnd,gw_gnd})
);

defparam rpll_inst.FCLKIN = "27";
defparam rpll_inst.DYN_IDIV_SEL = "false";
defparam rpll_inst.IDIV_SEL = 8;
defparam rpll_inst.DYN_FBDIV_SEL = "false";
defparam rpll_inst.FBDIV_SEL = 39;
defparam rpll_inst.DYN_ODIV_SEL = "false";
defparam rpll_inst.ODIV_SEL = 8;
defparam rpll_inst.PSDA_SEL = "1000";
defparam rpll_inst.DYN_DA_EN = "true";
defparam rpll_inst.DUTYDA_SEL = "0000";
defparam rpll_inst.CLKOUT_FT_DIR = 1'b1;
defparam rpll_inst.CLKOUTP_FT_DIR = 1'b1;
defparam rpll_inst.CLKOUT_DLY_STEP = 0;
defparam rpll_inst.CLKOUTP_DLY_STEP = 0;
defparam rpll_inst.CLKFB_SEL = "internal";
defparam rpll_inst.CLKOUT_BYPASS = "false";
defparam rpll_inst.CLKOUTP_BYPASS = "false";
defparam rpll_inst.CLKOUTD_BYPASS = "false";
defparam rpll_inst.DYN_SDIV_SEL = 2;
defparam rpll_inst.CLKOUTD_SRC = "CLKOUT";
defparam rpll_inst.CLKOUTD3_SRC = "CLKOUT";
defparam rpll_inst.DEVICE = "GW2AR-18C";

endmodule //pll_main
