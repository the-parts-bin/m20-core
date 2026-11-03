create_clock -name clk_osc -period 37.037 -waveform {0 18.518} [get_ports {ext_clk}]

// pll_main (see top.v): system_clk = 27 * 4 = 108 MHz (SDRAM controller),
// clkoutp the same for the SDRAM's clock pin; system_clk / 9 = 12 MHz for
// the USB core, from a counter (a clock of its own, below). pll_hdmi:
// hdmi_bit_clk = 27 * 5 = 135 MHz, and the pixel clock = hdmi_bit_clk / 5
// through a CLKDIV.
create_generated_clock -name clk_sys -source [get_ports {ext_clk}] -master_clock clk_osc -multiply_by 4 [get_pins {pll_main_instance/rpll_inst/CLKOUT}]
// CPU: system_clk / 2 through a CLKDIV, in the same group as the
// controller: the bridge between the CPU and the controller is synchronous
// and timed (54 <-> 108 MHz paths get one 108 MHz period).
create_generated_clock -name clk_cpu -source [get_pins {pll_main_instance/rpll_inst/CLKOUT}] -master_clock clk_sys -divide_by 2 [get_pins {cpu_div/CLKOUT}]
// The USB core's 12 MHz (system_clk / 9 from a counter in top.v) has no
// constraint: the netlist names are scrambled in this Gowin edition, so the
// counter's register can't be named here. Its logic is small (it met about
// 109 MHz as a constrained clock) and meets the rest of the design only
// through usb_port.v's synchronizers.
create_generated_clock -name clk_hdmi_bit -source [get_ports {ext_clk}] -master_clock clk_osc -multiply_by 5 [get_pins {pll_hdmi_instance/rpll_inst/CLKOUT}]
create_generated_clock -name clk_pix -source [get_pins {pll_hdmi_instance/rpll_inst/CLKOUT}] -master_clock clk_hdmi_bit -divide_by 5 [get_pins {pixel_div/CLKOUT}]

// Unrelated groups: the oscillator itself (heartbeat LED only); the CPU
// and the SDRAM controller; the USB clock; the pixel clock and HDMI
// serializers on pll_hdmi (the two PLLs' output phases aren't related).
// Crossings between groups are synchronized (see soc.v, psram_bridge.v),
// so don't time them as synchronous. (The SDRAM's own clock, clkoutp, only
// leaves the chip; its phase is set at run time, so the SDRAM pins aren't
// timed against it: the boot ROM's sweep checks them on the board.)
set_clock_groups -asynchronous -group [get_clocks {clk_osc}] -group [get_clocks {clk_sys clk_cpu}] -group [get_clocks {clk_hdmi_bit clk_pix}]

// Reports. Custom report_timing commands replace Gowin's default one (the
// 25 worst setup paths overall), so it is repeated first.
report_timing -setup -max_paths 40 -max_common_paths 1
// The CPU's own paths, and its crossings with the SDRAM controller.
report_timing -setup -max_paths 60 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_cpu}]
report_timing -setup -max_paths 20 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_sys}]
report_timing -setup -max_paths 20 -max_common_paths 1 -from_clock [get_clocks {clk_sys}] -to_clock [get_clocks {clk_cpu}]
