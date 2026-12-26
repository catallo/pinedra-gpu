#!/bin/bash
# blendseptest.sh - the host check of alpha's own blend factors (driver 0.5.86, SPEC D58; after `make
# host`): tools/blendsepstream.py's frames, drawn with glBlendFuncSeparate straight, from a display list and
# with the blend state pushed and popped, give the model's packets in the C driver, on the exact path with
# and without the driver thread; the alpha register (0x1C, BLEND_ALPHA) is written with the values the
# stream's quadruples mean, and never while alpha's pair is the color's. Status 0 when all of it holds.
cd "$(dirname "$0")/.." || exit 1
R=build/host/pndreplay
[ -x $R ] || { echo "blendseptest.sh: no $R (make host)"; exit 1; }
T=$(mktemp -d "${TMPDIR:-/tmp}/blendseptest.XXXXXX")
trap 'rm -rf "$T"' EXIT
python3 tools/blendsepstream.py "$T/a.pickle" || exit 1
python3 tools/trace_to_calls.py "$T/a.pickle" "$T/a.pndc" > /dev/null || { echo "FAILED: trace_to_calls"; exit 1; }
bad=0
python3 tools/canon_log.py "$T/a.pickle" "$T/a.py.txt" --width 160 --height 120 --trace-size 160x120 > "$T/a.py.log" 2>&1 \
    || { echo "FAILED: the model"; cat "$T/a.py.log"; bad=1; }
grep -q "unsupported" "$T/a.py.log" && { echo "FAILED: the model left calls out"; cat "$T/a.py.log"; bad=1; }
for m in "" "--thread"; do
    tag=x$(echo "$m" | tr -d ' -')
    $R --emulate $m --canon "$T/a.$tag.txt" --size 160x120 --trace-size 160x120 "$T/a.pndc" > "$T/a.$tag.log" 2>&1 \
        || { echo "FAILED: pndreplay $m"; bad=1; }
    cmp -s "$T/a.py.txt" "$T/a.$tag.txt" || { echo "FAILED: C ($tag): not the model's packets"; diff "$T/a.py.txt" "$T/a.$tag.txt" | head -6; bad=1; }
done
# the alpha register's values in order (register 0x1C), frame 0's: 0 at the context's start; then ONE,
# ONE_MINUS_SRC_ALPHA (0x0e3); ZERO, ONE (0x021); ONE, ZERO (0x003); SRC_ALPHA_SATURATE, ONE_MINUS_DST_ALPHA
# (0x135); DST_ALPHA, ONE_MINUS_SRC_ALPHA (0x0f1); none again at glBlendFunc (0). The first quadruple's alpha
# pair is the color's: no write for it
got=$(grep '^0100001c ' "$T/a.py.txt" | cut -c10- | head -7 | tr '\n' ' ')
want="00000000 000000e3 00000021 00000003 00000135 000000f1 00000000 "
[ "$got" = "$want" ] || { echo "FAILED: the alpha register's values: $got (wanted $want)"; bad=1; }
n=$(grep -c '^0100001c ' "$T/a.py.txt")
[ "$n" -ge 12 ] || { echo "FAILED: $n writes of the alpha register in two frames"; bad=1; }
[ $bad = 0 ] && echo "blendseptest: the model's packets with and without the driver thread, $n writes of the alpha register"
exit $bad
