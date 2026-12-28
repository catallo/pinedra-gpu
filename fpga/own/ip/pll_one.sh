#!/bin/bash
# pll_one.sh - Intel's PLL Reconfig block for one C counter a reconfiguration, from the file of the Quartus installation.
#
#   ip/pll_one.sh .../ip/altera/altera_pll_reconfig/altera_pll_reconfig_core.v ip/pll_core_one.v
#
# The block keeps the values of all 18 C counters until the start, so that one reconfiguration can set several. MiSTer's main
# and vid_mode.sv set one, and the values written last are still in the block's registers usr_c_cnt_*. This makes a copy that
# takes them from there; Quartus then leaves the 18 copies out. Intel's file is not in the repository, nor is the copy
# (NOTICE.md). It stops if the file is not the one it knows (Quartus 17.0).
set -e
[ $# -eq 2 ] || { echo "usage: $0 altera_pll_reconfig_core.v OUT"; exit 1; }
WANT=10                                   # the lines that read them
find='(= *)temp_c_cnt_(lo|hi|bypass_en|odd_duty_div_en) ?\[i\]'
n=$(grep -cE "$find" "$1") || true
[ "$n" = "$WANT" ] || { echo "$0: $n reads of the counters' copies in $1, not $WANT: another version of Intel's file"; exit 1; }
sed -E "s/$find/\\1usr_c_cnt_\\2/" "$1" > "$2.part"
if grep -qE '= *temp_c_cnt' "$2.part"; then echo "$0: reads of the copies are left"; rm -f "$2.part"; exit 1; fi
mv "$2.part" "$2"
