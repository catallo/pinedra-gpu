#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# pack.sh - The ES2 profile's release: its core at 125 and at 100 MHz, its driver and their licences in one zip:
#
#     driver/es2/pack.sh CORE125 CORE100 DRIVER OUT.zip
#
# CORE125, CORE100: each the output_files folder of a compile with the macro PND_ES2 (fpga/own/build.sh asm; the first
# with PND_CLK125 too), or a copy of its Pinedra.rbf, Pinedra.sta.summary, Pinedra.fit.summary and Pinedra.fit.rpt or
# a file "seed" with the fitter's seed. A compile that misses timing is not packed.
# DRIVER: driver/es2/build.sh's WORKDIR/es2/arm, or CI's artifact es2-armhf: lib/, licenses/ and splash.
#
# The zip: "Pinedra ES2.rbf", "Pinedra ES2 100 MHz.rbf", lib/, splash, licenses/, COPYING, COPYING.LESSER, NOTICE.md, and
# SOURCE.txt, which says what they were built from: the commit checked out here, so fpga/, rtl/ and driver/ must have
# no change that is not in it (PACK_DIRTY=1: a trial, and SOURCE.txt says so). The zip's files have the commit's
# time, so the same files give the same zip.
# The release on GitHub: tag es2-DATE, title "Pinedra ES2 VERSION (OpenGL ES 2: core and driver)", --latest=false (the
# GL core's SDK is "Latest"), its text led by which download is for whom, as sdk/release.sh writes it.
set -e
[ $# -eq 4 ] || { sed -n '4,5p' "$0" | cut -c3-; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
C125=$1 C100=$2 DRV=$3
case $4 in /*) OUT=$4 ;; *) OUT=$PWD/$4 ;; esac
[ ! -e "$OUT" ] || { echo "pack.sh: $OUT is there already" >&2; exit 1; }
REV=$(git -C "$REPO" rev-parse HEAD)
NOTE=
if [ -n "$(git -C "$REPO" status --porcelain -- fpga rtl driver model)" ]; then
    [ "${PACK_DIRTY:-0}" = 1 ] || { echo "pack.sh: fpga/, rtl/, driver/ or model/ differ from commit $REV" >&2; exit 1; }
    NOTE=" and changes that are not in it: A TRIAL, NOT A RELEASE"
fi
VER=$(cd "$REPO/fpga" && python3 -B -c 'import mkconfstr; print(mkconfstr.rtl_version(True))')
LEVEL=$(sed -n "s/.*\.ES2(1'b1).*\.VERSION(32'd\([0-9]*\)).*/\1/p" "$REPO/fpga/own/pinedra_top.sv")
[ -n "$VER" ] && [ -n "$LEVEL" ] || { echo "pack.sh: no version or level in fpga/own/pinedra_top.sv" >&2; exit 1; }

# the worst slack of KIND (Setup, Hold) over all corners and clocks, from a compile's Pinedra.sta.summary
worst() { awk -v k="$2" '/^Type/ { t = $0 } /^Slack/ && t ~ k { if (w == "" || $3 + 0 < w + 0) w = $3 } END { print w }' "$1/Pinedra.sta.summary"; }
seed() { if [ -f "$1/seed" ]; then cat "$1/seed"; else LC_ALL=C sed -n 's/^; Fitter Initial Placement Seed *; *\([0-9]*\).*/\1/p' "$1/Pinedra.fit.rpt" | head -1; fi; }
core() {                                # core DIR MHZ: the line of SOURCE.txt, or an end where it is not fit to ship
    local s h n
    grep -q '^Slack' "$1/Pinedra.sta.summary" || { echo "pack.sh: $1 has no timing report" >&2; exit 1; }
    if grep '^Slack *: *-' "$1/Pinedra.sta.summary" >&2; then echo "pack.sh: $1 misses timing" >&2; exit 1; fi
    s=$(worst "$1" Setup) h=$(worst "$1" Hold) n=$(seed "$1")
    [ -n "$s" ] && [ -n "$h" ] && [ -n "$n" ] || { echo "pack.sh: $1: no setup, hold or seed" >&2; exit 1; }
    echo "seed $n: worst setup slack +$s ns, worst hold slack +$h ns, $(sed -n 's/^Logic utilization (in ALMs) : *//p' "$1/Pinedra.fit.summary") ALMs"
}
L125=$(core "$C125") L100=$(core "$C100")

T=$(mktemp -d "${TMPDIR:-/tmp}/es2-pack.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir "$T/lib" "$T/licenses"
cp "$C125/Pinedra.rbf" "$T/Pinedra ES2.rbf"
cp "$C100/Pinedra.rbf" "$T/Pinedra ES2 100 MHz.rbf"
for f in libEGL.so.1 libGLESv1_CM.so.1 libGLESv2.so.2 libdrm.so.2 libglapi.so.0 swrast_dri.so; do cp "$DRV/lib/$f" "$T/lib/"; done
for f in LICENSE-Mesa.txt LICENSE-libdrm.txt; do cp "$DRV/licenses/$f" "$T/licenses/"; done
cp "$DRV/splash" "$T/splash"
cp "$REPO/COPYING" "$REPO/COPYING.LESSER" "$REPO/NOTICE.md" "$T/"
cat > "$T/SOURCE.txt" << X
Pinedra GPU's core with the OpenGL ES 2.0 profile, and its driver
Source: https://github.com/catallo/pinedra-gpu, commit $REV$NOTE

The core, version $VER, level $LEVEL (Quartus Prime Lite 17.0.2, macro PND_ES2). GPL 3 (COPYING)
  Pinedra ES2.rbf          125 MHz (PND_CLK125 too), $L125
  Pinedra ES2 100 MHz.rbf  100 MHz, $L100
  For a board that shows wrong pixels or freezes at 125 MHz: the one at 100. Both draw the same pixels.

The driver (driver/es2/build.sh), lib/: Mesa 21.3.9 with the profile's Gallium driver in swrast_dri.so.
  The driver: LGPL 3 (COPYING.LESSER). Mesa: mostly MIT (licenses/LICENSE-Mesa.txt).
  libdrm.so.2 is Debian bullseye's (licenses/LICENSE-libdrm.txt). What else is in them: NOTICE.md.

The start animation, splash (driver/es2/splash.c): a game's start script runs it before the game. LGPL 3.
X
chmod 644 "$T"/*.* "$T"/COPYING "$T"/lib/* "$T"/licenses/*
chmod 755 "$T/splash"
AT=$(TZ=UTC git -C "$REPO" log -1 --date=format-local:%Y%m%d%H%M.%S --format=%cd)
(cd "$T" && find . -exec env TZ=UTC touch -t "$AT" {} + && find . -type f | sed 's|^\./||' | LC_ALL=C sort | TZ=UTC zip -qX "$OUT" -@)
cat "$T/SOURCE.txt"
unzip -l "$OUT"
if command -v sha256sum > /dev/null; then sha256sum "$OUT"; else shasum -a 256 "$OUT"; fi
