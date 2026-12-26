#!/bin/bash
# own_sweep.sh - Compile Pinedra in our own framework (fpga/own) with several fitter seeds on
# the build server, side by side, and tabulate each seed's slack (TIMING.md §5: a new top
# level needs its own sweep).
#
#   tools/probe/own_sweep.sh [host] seed ...      e.g. tools/probe/own_sweep.sh buildbox 1 2 3 4 5 6 7 8
#   tools/probe/own_sweep.sh [host]               only the table of the seeds built so far
#   tools/probe/own_sweep.sh cores [host] seed    that seed's compile: a core for every game
#                                                 (fpga/own/build.sh cores, on the server)
#   tools/probe/own_sweep.sh fetch [host] seed    copy that seed's core, its reports and, when they
#                                                 are made, the games' cores with the kept compile
#                                                 to fpga/own/output_files/
#
# The host defaults to $PND_BUILD_HOST (ssh with key login, Docker and the Quartus image of
# fpga/own/build.sh), the directory under its home to $REMOTE_DIR, else $PND_BUILD_DIR, else pinedra-fw.
# Each seed gets a copy of the tree in ~/pinedra-fw/seeds/s<seed> and a whole compile there
# (fpga/own/build.sh asm), PAR of them at a time. The table gives the worst setup slack of the
# core's clock, of the HDMI pixel clock and of all clocks, the worst hold slack and the ALMs.
# The core files stay on the server: seeds/s<seed>/fpga/own/output_files/Pinedra.rbf.
#
# MACROS="NAME ..." (space-separated) compiles with those Verilog macros, each set to 1 in the copies'
# Pinedra.qsf. Give such a build its own REMOTE_DIR.
set -e
cd "$(dirname "$0")/../.."
REMOTE_DIR="${REMOTE_DIR:-${PND_BUILD_DIR:-pinedra-fw}}"

if [ "$1" = cores ] || [ "$1" = fetch ]; then
    MODE=$1; shift
    [ $# -eq 1 ] && set -- "${PND_BUILD_HOST:?name the build host (ssh, Docker and the Quartus image) as the first argument or in PND_BUILD_HOST}" "$1"
    [ $# -eq 2 ] || { echo "usage: $0 $MODE [host] seed"; exit 1; }
    HOST=$1; SEED=$2
    if [ "$MODE" = cores ]; then
        ssh "$HOST" "cd ~/$REMOTE_DIR/seeds/s$SEED/fpga/own && ./build.sh cores"
    else
        mkdir -p fpga/own/output_files
        rsync -az "$HOST:~/$REMOTE_DIR/seeds/s$SEED/fpga/own/output_files/" fpga/own/output_files/ \
            --include='*.rbf' --include='*.summary' --include='*.rpt' --include='compile-db.tgz' --include='*/' --exclude='*'
        ls -la fpga/own/output_files/
    fi
    exit 0
fi

HOST="${1:-${PND_BUILD_HOST:?name the build host (ssh, Docker and the Quartus image) as the first argument or in PND_BUILD_HOST}}"; shift || true
PAR="${PAR:-8}"

if [ $# -gt 0 ]; then
    for s in "$@"; do
        ssh "$HOST" "mkdir -p ~/$REMOTE_DIR/seeds/s$s"
        rsync -az --delete --exclude 'fpga/probe/build_*' --exclude 'fpga/probe/results' --exclude 'fpga/sys/' \
            --exclude 'fpga/db/' --exclude 'fpga/incremental_db/' --exclude 'fpga/output_files/' \
            --exclude 'fpga/own/db/' --exclude 'fpga/own/incremental_db/' --exclude 'fpga/own/output_files/' \
            --exclude 'fpga/own/*.log' --exclude 'fpga/own/cfgstr.mif' \
            ./fpga ./rtl "$HOST:~/$REMOTE_DIR/seeds/s$s/"
        # the OpenGL ES 2.0 profile's build makes a table with the model (fpga/own/build.sh: pinedra.es2.scalar)
        case " ${MACROS:-} " in *" PND_ES2 "*)
            rsync -az --delete --exclude '__pycache__' --exclude 'es2_c/build*' ./model "$HOST:~/$REMOTE_DIR/seeds/s$s/" ;;
        esac
        for m in ${MACROS:-}; do
            ssh "$HOST" "echo 'set_global_assignment -name VERILOG_MACRO \"$m=1\"' >> ~/$REMOTE_DIR/seeds/s$s/fpga/own/Pinedra.qsf"
        done
    done
    echo "=== $HOST: $# seeds, $PAR at a time ==="
    printf '%s\n' "$@" | ssh "$HOST" "cd ~/$REMOTE_DIR/seeds && xargs -P $PAR -I{} sh -c 'cd s{}/fpga/own && sed -i \"s/^set_global_assignment -name SEED .*/set_global_assignment -name SEED {}/\" Pinedra.qsf && { ./build.sh asm > asm.log 2>&1; echo \"seed {}: build.sh exit \$?\"; }'" || true
fi

ssh "$HOST" "cd ~/$REMOTE_DIR/seeds && python3 - s*/" <<'PY'
import re, sys, os
print("%-6s %9s %9s %9s %9s %8s" % ("seed", "core", "hdmi", "worst", "hold", "ALMs"))
for d in sorted(sys.argv[1:], key=lambda x: int(re.sub(r"\D", "", x) or 0)):
    o = os.path.join(d, "fpga/own/output_files")
    try:
        sta = open(os.path.join(o, "Pinedra.sta.summary")).read()
        fit = open(os.path.join(o, "Pinedra.fit.summary")).read()
    except OSError:
        print("%-6s (no reports)" % d.strip("/")); continue
    setup = {"core": [], "hdmi": [], "all": []}; hold = []
    for typ, slack in re.findall(r"Type\s*:\s*(.*?)\nSlack\s*:\s*(-?[\d.]+)", sta):
        v = float(slack)
        if " Setup " in typ:
            setup["all"].append(v)
            if "u_pll|" in typ and "general[0]" in typ: setup["core"].append(v)
            if "u_hpll|" in typ: setup["hdmi"].append(v)
        elif " Hold " in typ:
            hold.append(v)
    alm = re.search(r"Logic utilization \(in ALMs\)\s*:\s*([\d,]+)", fit)
    rbf = os.path.exists(os.path.join(o, "Pinedra.rbf"))
    print("%-6s %9.3f %9.3f %9.3f %9.3f %8s%s" % (d.strip("/"), min(setup["core"]), min(setup["hdmi"]),
          min(setup["all"]), min(hold), alm.group(1) if alm else "?", "" if rbf else "  (no core file)"))
PY
