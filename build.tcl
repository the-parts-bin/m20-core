open_project m20.gprj
set_option -top_module top
set_option -output_base_name m20
set_option -verilog_std sysv2017
# Higher-effort place & route (from the m9b, where the defaults missed
# timing; not re-checked on the GW2AR-18 yet).
set_option -place_option 1
set_option -route_option 2
# The SPI flash sits on the MSPI configuration pins (59-62): use them as
# ordinary I/O once configured (the FPGA has loaded its bitstream by then).
set_option -use_mspi_as_gpio 1
# USB port 1 is on SSPI configuration pins (54, 56).
set_option -use_sspi_as_gpio 1
# The bitstream's user code: the build information id (bootrom/Makefile
# writes impl/build_id.tcl; without it, Gowin's default, the checksum).
if {[file exists impl/build_id.tcl]} { source impl/build_id.tcl }
run all
