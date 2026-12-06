#!/bin/bash
# device_session.sh - Load the Pinedra core on the MiSTer, render golden scenes,
# compare them with the model. The core stays loaded afterwards.
#
#   tools/core/device_session.sh [scene ...]      default: gradients mesh_seams
#   MODE=ring tools/core/device_session.sh ...     scenes through the command ring
#                                                  (tools/core/run_ring.py) instead of
#                                                  host-binned frames (run_frame.py)
#   MODE=both ...                                  both, per scene
#   ... /path/to/frame ...                         a directory: a game frame packed by
#                                                  tools/core/pack_ring_frame.py, through the
#                                                  command ring, with its frame period
#   HOLD=10 ...                                    leave each game frame on screen 10 s
#                                                  (HDMI and the analog port show it)
#
# After the load, tools/core/hdmi_check.py measures what the HDMI transmitter
# sends (a placement that upsets Main's HDMI PLL reconfiguration gives the TV
# a wrong refresh rate); a bad verdict fails the session.
#
# The MiSTer is $MISTER_HOST, else $PND_MISTER (an ssh target with key login).
# When PND_MISTER_LOCK names a device lock (a command that runs the command
# it is given while it holds the MiSTer), the session runs under it, so no
# other session drives the MiSTer meanwhile. The RBF is the own framework's,
# fpga/own/output_files/Pinedra.rbf (tools/probe/own_sweep.sh fetch), or
# RBF=FILE; it is copied to /media/fat/_Other/Pinedra.rbf, or DST=PATH on the
# card (a core that is not to take the plain one's place). Results land in
# $PND_WORK/out/device/<date>/.
set -u
cd "$(dirname "$0")/../.."
HOST="${MISTER_HOST:-${PND_MISTER:?name the MiSTer (an ssh target with key login) in MISTER_HOST or PND_MISTER}}"
RBF="${RBF:-fpga/own/output_files/Pinedra.rbf}"
DST="${DST:-/media/fat/_Other/Pinedra.rbf}"
LOCK="${PND_MISTER_LOCK:-}"
OUT="${PND_WORK:?set PND_WORK to a directory for the results}/out/device/$(date +%Y%m%d-%H%M%S)"
SCENES="${*:-gradients mesh_seams}"
MODE="${MODE:-frame}"
HOLD="${HOLD:-0}"
[ -f "$RBF" ] || { echo "no $RBF"; exit 1; }
mkdir -p "$OUT"

session() {
    set -e
    local md5
    md5=$(md5sum "$RBF" | cut -d' ' -f1)
    echo "== copying $RBF ($md5)"
    scp -q -o BatchMode=yes "$RBF" "$HOST:$DST.new"
    ssh -o BatchMode=yes "$HOST" "test \$(md5sum $DST.new | cut -d' ' -f1) = $md5 && rm -f $DST && mv $DST.new $DST"
    echo "== loading the Pinedra core"
    ssh -o BatchMode=yes "$HOST" "echo 'load_core $DST' > /dev/MiSTer_cmd"
    sleep 20
    ssh -o BatchMode=yes "$HOST" "cat /tmp/CORENAME; echo" 2>/dev/null | grep -v quantum
    set +e
    local rc=0
    echo "== HDMI output"
    ssh -o BatchMode=yes "$HOST" python3 - < tools/core/hdmi_check.py || rc=1
    for s in $SCENES; do
        if [ -d "$s" ]; then
            echo "== $(basename "$s") (game frame, command ring)"
            python3 tools/core/run_ring.py "$s" --host "$HOST" --out "$OUT" || rc=1
            sleep "$HOLD"
            continue
        fi
        if [ "$MODE" != ring ]; then
            echo "== $s (host-binned)"
            python3 tools/core/run_frame.py "$s" --host "$HOST" --out "$OUT" || rc=1
        fi
        if [ "$MODE" != frame ]; then
            echo "== $s (command ring)"
            python3 tools/core/run_ring.py "$s" --host "$HOST" --out "$OUT" || rc=1
        fi
    done
    return $rc
}

export -f session
export HOST RBF DST OUT SCENES MODE HOLD
if [ -n "$LOCK" ]; then "$LOCK" bash -c session; else bash -c session; fi 2>&1 | grep -v "post-quantum\|store now\|openssh.com/pq" | tee "$OUT/session.log"
exit "${PIPESTATUS[0]}"
