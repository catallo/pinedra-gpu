#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# build.sh [SEED] - the core with Quartus Prime Lite 17.0.2: output_files/KonamiHornet.rbf.
# MiSTer's framework (sys/) is taken unmodified from Template_MiSTer at the commit below.
set -eu
cd "$(dirname "$0")"
SYS=d6324f239f43d3b357ddcd82326e10533e32af6e
if [ ! -d sys ]; then
    t=$(mktemp -d)
    git -C "$t" init -q
    git -C "$t" fetch -q --depth 1 https://github.com/MiSTer-devel/Template_MiSTer.git "$SYS"
    git -C "$t" archive FETCH_HEAD sys | tar -x
    rm -rf "$t"
fi
[ $# -eq 0 ] || sed -i "s/^\(set_global_assignment -name SEED\) .*/\1 $1/" KonamiHornet.qsf
quartus_sh --flow compile KonamiHornet
