#!/bin/bash
# run.sh - Build the double-pumped cache probe (inside the quartus container, /work = the repo copy)
set -e
export PATH=/opt/intelFPGA_lite/17.0/quartus/bin:$PATH
cd /work/fpga/probe/dp_cache
rm -rf build; mkdir -p build; cd build
cp ../DpCache.qsf ../DpCache.sdc ../sta.tcl .
echo 'PROJECT_REVISION = "DpCache"' > DpCache.qpf
{ quartus_map DpCache -c DpCache && quartus_fit DpCache -c DpCache && quartus_sta DpCache -c DpCache && quartus_sta -t sta.tcl; } > build.log 2>&1 \
    && echo "dp_cache: OK" || { echo "dp_cache: FAILED (build/build.log)"; exit 1; }
