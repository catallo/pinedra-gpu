# Fmax and worst paths of a probe build (run by run_one.sh with quartus_sta -t)
project_open Probe
create_timing_netlist
read_sdc
update_timing_netlist
report_clock_fmax_summary -file output_files/fmax.txt
report_timing -setup -npaths 3 -detail path_only -file output_files/worst.txt
project_close
