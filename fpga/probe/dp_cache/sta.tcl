# Fmax per clock, the setup summary per clock and the worst paths of the probe
project_open DpCache
create_timing_netlist
read_sdc
update_timing_netlist
report_clock_fmax_summary -file output_files/fmax.txt
create_timing_summary -setup -file output_files/setup.txt
report_timing -setup -npaths 12 -detail path_only -file output_files/worst.txt
project_close
