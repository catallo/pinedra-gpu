#!/bin/bash
# fmax_build.sh - Build the Fmax probes (TIMING.md §5, probes 2-4) on the
# build server, up to 8 in parallel, and fetch the reports.
#
#   tools/probe/fmax_build.sh [host] [dut ...]     default: $PND_BUILD_HOST, all DUTs of rtl/probe/fmax/duts.txt
#
# Reports land in fpga/probe/results/<dut>/ (fmax.txt, worst.txt, fit summary
# and report); tools/probe/fmax_summary.py tabulates them.
set -e
cd "$(dirname "$0")/../.."
HOST="${1:-${PND_BUILD_HOST:?name the build host (ssh, Docker and the Quartus image) as the first argument or in PND_BUILD_HOST}}"; shift || true
IMAGE="ryanfb/quartus-mister:latest"
REMOTE_DIR="${REMOTE_DIR:-${PND_BUILD_DIR:-pinedra-build}}"   # under the build host's home; the framework's probes: REMOTE_DIR=pinedra-fw
PAR="${PAR:-8}"

LIST=$(grep -v '^#' rtl/probe/fmax/duts.txt | awk 'NF>=3')
if [ $# -gt 0 ]; then
    LIST=$(echo "$LIST" | grep -w -E "$(echo "$@" | tr ' ' '|')")
fi

python3 fpga/mkconfstr.py fpga/confstr/pinedra.txt fpga/probe/cfgstr.mif > /dev/null
python3 fpga/own/mk_yc_sin.py fpga/probe/yc_sin.mif
rsync -az --delete --exclude 'fpga/probe/build_*' --exclude 'fpga/probe/results' --exclude 'fpga/sys/' \
    --exclude 'fpga/db/' --exclude 'fpga/incremental_db/' --exclude 'fpga/output_files/' \
    --exclude 'fpga/own/db/' --exclude 'fpga/own/incremental_db/' --exclude 'fpga/own/output_files/' \
    --exclude 'fpga/own/*.log' --exclude 'fpga/own/cfgstr.mif' \
    ./fpga ./rtl "$HOST:~/$REMOTE_DIR/"

echo "=== $HOST: building $(echo "$LIST" | wc -l) probes, $PAR in parallel ==="
echo "$LIST" | awk '{print $1, $2, $3}' | ssh "$HOST" "cd ~/$REMOTE_DIR/fpga/probe && xargs -P $PAR -L 1 sh -c 'docker run --rm -v \"\$HOME/$REMOTE_DIR:/work\" -w /work/fpga/probe $IMAGE ./run_one.sh \$0 \$1 \$2'"

mkdir -p fpga/probe/results
for dut in $(echo "$LIST" | awk '{print $1}'); do
    mkdir -p "fpga/probe/results/$dut"
    rsync -az "$HOST:~/$REMOTE_DIR/fpga/probe/build_$dut/output_files/" "fpga/probe/results/$dut/" \
        --include='fmax.txt' --include='worst.txt' --include='Probe.fit.summary' --include='Probe.fit.rpt' \
        --include='Probe.map.summary' --include='*/' --exclude='*' 2>/dev/null || true
    rsync -az "$HOST:~/$REMOTE_DIR/fpga/probe/build_$dut/build.log" "fpga/probe/results/$dut/" 2>/dev/null || true
done
python3 tools/probe/fmax_summary.py
