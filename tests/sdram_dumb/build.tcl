open_project sdram_dumb.gprj
set_option -top_module sdram_dumb
set_option -verilog_std sysv2017
set_option -place_option 1
set_option -route_option 2
set_option -use_sspi_as_gpio 1
run all
