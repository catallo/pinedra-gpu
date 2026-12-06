#!/bin/bash
# run_one.sh - Build one Fmax probe DUT (runs INSIDE the quartus container,
# working directory /work/fpga/probe). Usage: run_one.sh <dut> <IW> <OW>
set -e
export PATH=/opt/intelFPGA_lite/17.0/quartus/bin:$PATH
DUT="$1"; IW="$2"; OW="$3"
DIR="build_$DUT"
rm -rf "$DIR"; mkdir -p "$DIR"; cd "$DIR"
[ -f ../cfgstr.mif ] && cp ../cfgstr.mif .      # fpga/own/conf_rom.sv's content (fmax_build.sh makes it)
[ -f ../yc_sin.mif ] && cp ../yc_sin.mif .      # fpga/own/yc_enc.sv's sine (the same)
cat > probe_top.sv <<EOT
module probe_top (input logic clk, output logic out);
    logic [$((IW-1)):0] d;
    logic [$((OW-1)):0] q;
    probe_lfsr   #(.W($IW)) lf (.clk(clk), .d(d));
    $DUT dut (.clk(clk), .d(d), .q(q));
    probe_reduce #(.W($OW)) rd (.clk(clk), .q(q), .out(out));
endmodule
EOT
cp ../Probe.qsf.tmpl Probe.qsf
echo 'PROJECT_REVISION = "Probe"' > Probe.qpf
{
  quartus_map --read_settings_files=on --write_settings_files=off Probe -c Probe
  quartus_fit --read_settings_files=off --write_settings_files=off Probe -c Probe
  quartus_sta Probe -c Probe
  quartus_sta -t ../sta_report.tcl
} > build.log 2>&1 && echo "$DUT: OK" || { echo "$DUT: FAILED (see $DIR/build.log)"; exit 1; }
