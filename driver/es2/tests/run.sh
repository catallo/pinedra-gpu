#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# run.sh - The ES2 driver's checks on its PC build (driver/es2/build.sh WORKDIR host), in the pinedra-arm image:
#
#     driver/es2/tests/run.sh WORKDIR
#
# 1. The shader compiler: random fragment programs compiled by mf_compile.c (mf_compile_test) run on the ES2 profile's
#    Python model and agree with Mesa's TGSI run on a floating-point interpreter (test_compiler.py), without and with
#    the dot product of a core of level 3, with varyings that are 1 all over the draw, and with texels fetched before
#    the program (level 7), with level 8's instructions, and with varyings that
#    have equal and constant components (mf_links()). branches.tgsi adds branches
#    that the random programs do not make.
# 2. The scenes: scenes.c draws each scene with the driver on the C model of the core (PND_ES2_GPU=model); each
#    picture must have its recorded SHA-256 (check_scenes.py, goldens.json; without NEON, goldens_nodirect.json over
#    it). The same scenes drawn by softpipe are compared with them for information (compare.py).
#    With PND_ES2_VERTS=2 (vertices shaded by the GPU, mf_verts.c) the scenes, drawn from buffer objects, and those of
#    verts.c, a camera moving through a landscape, are the same but for a few pixels.
# 3. The pictures left to the scaler, depth and stencil loaded and kept, the alpha of RGB textures, the names that the
#    extension string must not have (extensions.c), and Pinedra's
#    performance overlay at the swap (overlay.c, check_overlay.py): the program's next frame as without it, the panel
#    at the top right and nothing else changed, its draws in the program's frame.
#    Triangles across the clip planes (clip.c): the driver's own clipper and Mesa's give the same pictures.
# 4. Clear maps (cmap.c): frames of a clear and a square, with what the CPU writes into the target between them, read
#    back exactly; the window's frames must keep tiles, and find tiles by their signatures.
# 5. The start animation as a program (splash.c --check): the picture of its second 5, drawn with OpenGL ES 1.1 by the
#    driver on the C model, is not black.
# SHADERS=N sets the number of random programs of each kind (default 300). PND_IMAGE names another image.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
W=$(cd "$1" && pwd)
docker run --rm -u "$(id -u):$(id -g)" -e N="${SHADERS:-300}" -v "$W:/w" -v "$REPO:/repo:ro" -w /w \
    "${PND_IMAGE:-pinedra-arm}" bash -e -c '
H=/w/es2/host; T=/repo/driver/es2/tests; bad=0
echo "== The shader compiler against the model"
python3 -B $T/test_compiler.py $H/mf_compile_test $T/branches.tgsi --random=$N --folds=$N || bad=1
echo "== The same with the dot product (level 3)"
python3 -B $T/test_compiler.py $H/mf_compile_test --random=$N --folds=$N --dot || bad=1
echo "== The same with varyings that are 1 all over the draw"
python3 -B $T/test_compiler.py $H/mf_compile_test --random=$N --folds=$N --dot --ones || bad=1
echo "== The same with texels fetched before the program (level 7)"
python3 -B $T/test_compiler.py $H/mf_compile_test $T/branches.tgsi --random=$N --folds=$N --dot --early || bad=1
echo "== The same for a core of level 8 (one clock for one or two components, the fraction)"
python3 -B $T/test_compiler.py $H/mf_compile_test $T/branches.tgsi --random=$N --folds=$N --dot --early --narrow || bad=1
echo "== The same with varyings that have equal and constant components, for a core of level 10 (a grey END takes one clock)"
python3 -B $T/test_compiler.py $H/mf_compile_test --random=$N --folds=$N --dot --early --grey --link || bad=1
echo "== The same for a core of level 9 (varyings share registers, one also with the coordinates of a texel)"
python3 -B $T/test_compiler.py $H/mf_compile_test --random=$N --folds=$N --dot --early --grey --pack --link || bad=1
echo "== Vertex shaders as programs of the core (level 11)"
python3 -B $T/test_vertex_compiler.py $H/mf_compile_test $N || bad=1
echo "== The scenes: the driver on the C model against their goldens"
export LD_LIBRARY_PATH=$H/lib LIBGL_DRIVERS_PATH=$H/lib/dri EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1
for d in pinedra softpipe; do
    O=/w/es2/scenes/$d; rm -rf $O; mkdir -p $O
    GALLIUM_DRIVER=$d PND_ES2_GPU=model $H/scenes $O > $O.log 2>&1 || { tail $O.log; bad=1; }
    head -1 $O.log | grep -qi "^$d" || { echo "the scenes were not drawn by $d:"; head -3 $O.log; bad=1; }
done
python3 -B $T/check_scenes.py /w/es2/scenes/pinedra || bad=1
echo "== The same with the work on the vertices in pieces, the last first (PND_ES2_HELP=2)"
O=/w/es2/scenes/pieces; rm -rf $O; mkdir -p $O
GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_HELP=2 $H/scenes $O > $O.log 2>&1 || { tail $O.log; bad=1; }
python3 -B $T/check_scenes.py $O || bad=1
echo "== Vertices shaded by the GPU (PND_ES2_VERTS=2): the pictures of the CPU, but for 0.1 % of the pixels"
O=/w/es2/scenes/verts; rm -rf $O; mkdir -p $O/cpu $O/gpu $O/cam_cpu $O/cam_gpu $O/end_cpu $O/end_gpu $O/thin_cpu $O/thin_gpu
export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model BUFFERS=1
PND_ES2_VERTS=0 $H/scenes $O/cpu > $O/cpu.log 2>&1 && PND_ES2_VERTS=2 $H/scenes $O/gpu > $O/gpu.log 2>&1 || bad=1
PND_ES2_VERTS=0 $H/verts $O/cam_cpu > $O/cam_cpu.log 2>&1 && PND_ES2_VERTS=2 $H/verts $O/cam_gpu > $O/cam_gpu.log 2>&1 || bad=1
# the same camera, the vertex programs with a selection on w at their end
PND_ES2_VERTS=0 $H/verts $O/end_cpu w > $O/end_cpu.log 2>&1 && PND_ES2_VERTS=2 $H/verts $O/end_gpu w > $O/end_gpu.log 2>&1 || bad=1
# and with triangles that have a corner twice in the indexed lists, which the GPU does not get
PND_ES2_VERTS=0 $H/verts $O/thin_cpu thin > $O/thin_cpu.log 2>&1 && PND_ES2_VERTS=2 $H/verts $O/thin_gpu thin > $O/thin_gpu.log 2>&1 || bad=1
unset GALLIUM_DRIVER PND_ES2_GPU BUFFERS
python3 -B $T/check_scenes.py $O/cpu || bad=1
# only draws that the direct path could take go there (mf_direct.c), which needs NEON: on a PC without it (x86) the CPU
# shades all vertices, and only the pictures are checked
case $(uname -m) in aarch64 | arm*) need=1 ;;
*) need=0; echo "no draws to count: no direct path in a build for $(uname -m) (NEON only)" ;; esac
for k in "" cam_ end_ thin_; do
    python3 -B $T/compare.py $O/${k}cpu $O/${k}gpu > $O/$k.txt || bad=1
    awk "/over 16/ && \$8 > 0.1 { print \"too many pixels differ: \" \$0; b = 1 } END { exit b }" $O/$k.txt || bad=1
    # some of the triangles, or nothing was tested; the camera also has some outside and some that are clipped
    grep "draws shaded by the GPU" $O/${k}gpu.log | awk -v k="$k" -v need=$need "{ d += \$2; o += \$12; a += \$15 } END { print d, \"draws,\", o, \"triangles outside,\", a, \"left to the CPU\"; exit need && !(d > 0 && (k == \"\" || (o > 0 && a > 0))) }" || bad=1
done
echo "== Skinned models, whose vertices the GPU takes sorted by their bones"
# at most 0.1 % of the pixels differ; more pairs of bones than the GPU takes stay with the CPU, every byte the same
for k in one many far; do
    O=/w/es2/scenes/skin/$k; rm -rf $O; mkdir -p $O/cpu $O/gpu
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_STATS=1
    PND_ES2_VERTS=0 $H/skin $O/cpu $k > $O/cpu.log 2>&1 & PND_ES2_VERTS=2 $H/skin $O/gpu $k > $O/gpu.log 2>&1 || { echo "$k: failed"; bad=1; }
    wait $! || { echo "$k: failed"; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_STATS
    python3 -B $T/compare.py $O/cpu $O/gpu > $O/diff.txt || bad=1
    awk "/over 16/ && \$8 > 0.1 { print \"too many pixels differ: \" \$0; b = 1 } END { exit b }" $O/diff.txt || bad=1
    n=$(sed -nE "s/.* ([0-9]+) draws shaded by the GPU.*/\1/p" $O/gpu.log | tail -1)
    case $(uname -m) in aarch64 | arm*) [ $k = many ] && want=0 || want=45; [ "${n:-0}" = $want ] || { echo "$k: $n draws by the GPU, expected $want"; bad=1; } ;; esac
    echo "$k: ${n:-0} draws by the GPU"
done
echo "== Buffers that change in part, vertices shaded by the GPU: every picture as with those of the CPU"
for t in 0 1; do for c in still sub other edge index map whole; do
    O=/w/es2/scenes/pages/$t$c; rm -rf $O; mkdir -p $O/cpu $O/gpu
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_THREAD=$t PND_ES2_STATS=1
    PND_ES2_VERTS=0 $H/pages $c $O/cpu > $O/cpu.log 2>&1 && PND_ES2_VERTS=2 $H/pages $c $O/gpu > $O/gpu.log 2>&1 || { echo "$c: failed"; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_THREAD PND_ES2_STATS
    for f in $O/cpu/*.rgba; do cmp -s $f $O/gpu/${f##*/} || { echo "$c, thread $t: ${f##*/} differs"; bad=1; }; done
    # a change to bytes that no draw reads makes no new copy: one for each mesh
    n=$(sed -nE "s/.* ([0-9]+) copies made.*/\1/p" $O/gpu.log | tail -1)
    case $(uname -m) in aarch64 | arm*) case $c in still | other) [ "${n:-0}" = 2 ] || { echo "$c, thread $t: $n copies, expected 2"; bad=1; } ;; esac ;; esac
    echo "$c, thread $t: ${n:-0} copies"
done; done
echo "== Passes that must agree in depth (GL_EQUAL) with vertices shaded by the GPU"
# CASE, the picture that may differ, the least and the most draws by the GPU. One picture may be wrong: the first with a
# GL_EQUAL pass over something the GPU drew (PND_ES2_VERTS=2 takes a draw from its first picture on). In the others at most
# 0.1 % of the pixels differ from those with vertices by the CPU, and the draws that no such pass belongs to stay with the GPU.
# The same with PND_ES2_PASSES, which gives the GPU such passes too: then there are at least as many
while read -r c allowed want most; do for p in 0 1; do
    O=/w/es2/scenes/equal/$c$p; rm -rf $O; mkdir -p $O/cpu $O/gpu
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_PASSES=$p
    [ $p = 0 ] || most=99
    PND_ES2_VERTS=0 $H/equal $c $O/cpu > $O/cpu.log 2>&1 && PND_ES2_VERTS=2 $H/equal $c $O/gpu > $O/gpu.log 2>&1 || { echo "$c: failed"; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_PASSES
    python3 -B $T/compare.py $O/cpu $O/gpu 99 > $O/diff.txt || bad=1
    wrong=$(awk "/over 16/ && \$8 > 0.1 { printf \"%s \", \$1 }" $O/diff.txt)
    for f in $wrong; do [ $f = $allowed ] || { echo "$c: picture $f differs"; bad=1; }; done
    n=$(sed -nE "s/.* ([0-9]+) draws shaded by the GPU.*/\1/p" $O/gpu.log)
    case $(uname -m) in aarch64 | arm*) [ "${n:-0}" -ge $want ] && [ "$n" -le $most ] || { echo "$c: $n draws by the GPU, expected $want to $most"; bad=1; } ;; esac
    echo "$c, passes $p: ${n:-0} draws by the GPU, differing pictures: ${wrong:-none}"
done; done << X
none - 24 24
passes f00 12 13
late f04 16 17
shared f00 12 13
copies f00 1 2
alone - 1 2
back f00 8 14
places f00 24 26
X
echo "== Passes that take the positions of the first (GL_EQUAL, mf_again.c): every byte as with PND_ES2_AGAIN=0"
# CASE and how many draws may take them: two in each picture but the first, or none where something differs between the passes
while read -r c want; do
    O=/w/es2/scenes/again/$c; rm -rf $O; mkdir -p $O/off $O/on
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_STATS=1 PND_ES2_VERTS=0
    PND_ES2_AGAIN=0 $H/again $c $O/off > $O/off.log 2>&1 && $H/again $c $O/on > $O/on.log 2>&1 || { echo "$c: failed"; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_STATS PND_ES2_VERTS
    for f in $O/off/*.rgba; do cmp -s $f $O/on/${f##*/} || { echo "$c: ${f##*/} differs"; bad=1; }; done
    n=$(sed -nE "s/.* ([0-9]+) draws took an earlier one.s positions.*/\1/p" $O/on.log | tail -1)
    case $(uname -m) in aarch64 | arm*) [ "${n:-none}" = $want ] || { echo "$c: $n draws took them, expected $want"; bad=1; } ;; esac
    echo "$c: ${n:-0} draws took them, $(cat $O/off/*.rgba | cksum | cut -d" " -f1)"
done << X
same 14
close 14
small 14
away 14
place 14
between 14
select 14
many 336
matrix 0
vertices 0
indices 0
list 0
part 0
client 0
above 14
deep 14
offset 14
zero 14
viewport 0
cull 0
code 7
X
echo "== The same passes with the GPU doing all but the positions (PND_ES2_PASSES): no pixel more than 2 levels off"
# CASE and the draws that are the GPUs: from the fifth picture on the vertices count as unchanged. Where a second pass has
# another list, the ARM draws it over the depth of the GPUs, and holes would show. Not "code": other instructions, other depth
while read -r c want; do
    O=/w/es2/scenes/passes/$c; rm -rf $O; mkdir -p $O/off $O/on
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_STATS=1
    PND_ES2_PASSES=0 $H/again $c $O/off > $O/off.log 2>&1 && $H/again $c $O/on > $O/on.log 2>&1 || { echo "$c: failed"; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_STATS
    python3 -B $T/compare.py $O/off $O/on 99 > $O/diff.txt || bad=1
    awk "/over 16/ && \$NF > 2 { print \"pixels differ: \" \$0; b = 1 } END { exit b }" $O/diff.txt || bad=1
    n=$(sed -nE "s/.* positions, ([0-9]+) are the GPU.s.*/\1/p" $O/on.log | tail -1)
    case $(uname -m) in aarch64 | arm*) [ "${n:-none}" = $want ] || { echo "$c: $n draws by the GPU, expected $want"; bad=1; } ;; esac
    # deep: why its passes are the ARMs
    case $c-$(uname -m) in deep-aarch64 | deep-arm*) grep -qE "passes left to the CPU: .* [1-9][0-9]* too deep" $O/on.log || { echo "deep: not said"; bad=1; } ;; esac
    echo "$c: ${n:-0} draws by the GPU"
done << X
same 9
close 12
small 3
away 0
place 9
between 0
select 9
many 55
matrix 3
vertices 0
indices 3
list 3
part 3
client 3
above 9
deep 0
offset 0
zero 9
viewport 3
cull 3
X
echo "== Arrays of the program: the memory of the upload buffers is used again (PND_ES2_SPARE), every byte as without"
# without the thread (0) the driver reads the arrays where they are, and there are no such buffers
for t in 0 1; do
    O=/w/es2/scenes/stream/$t; rm -rf $O; mkdir -p $O/off $O/on
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_STATS=1 PND_ES2_THREAD=$t
    PND_ES2_SPARE=0 $H/stream $O/off > $O/off.log 2>&1 && $H/stream $O/on > $O/on.log 2>&1 || { echo "stream: failed"; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_STATS PND_ES2_THREAD
    for f in $O/off/*.rgba; do cmp -s $f $O/on/${f##*/} || { echo "thread $t: ${f##*/} differs"; bad=1; }; done
    n=$(sed -nE "s/^pinedra: ([0-9]+) upload buffers took.*/\1/p" $O/on.log)
    [ "${n:-0}" -ge $((t * 8)) ] && grep -q "^pinedra: 0 upload buffers took" $O/off.log || { echo "thread $t: $n buffers took the memory of an earlier one, expected $((t * 8)) or more, and none without"; bad=1; }
    echo "thread $t: $n buffers took the memory of an earlier one, $(cat $O/off/*.rgba | cksum | cut -d" " -f1)"
done
echo "== The pictures left to the scaler (PND_ES2_SCALER=1)"
# the driver decides it in its direct path (mf_direct.c), which needs NEON: on a PC without it (x86) every picture
# is drawn, so there is nothing to check
case $(uname -m) in aarch64 | arm*) cases=$(sed -n "/NAME\[\] = {/,/};/p" $T/scaler.c | grep -oE "\"[a-z_]+\"" | tr -d "\"") ;;
*) cases=; echo "skipped: no direct path in a build for $(uname -m) (NEON only)" ;; esac
for c in $cases; do
    # the program ends at the swap, which has nowhere to go here: the driver has said by then what it drew
    # mesh_*: with a draw whose vertices the GPU shades, before or after the picture
    case $c in mesh_*) export PND_ES2_VERTS=2 ;; *) unset PND_ES2_VERTS ;; esac
    (GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_STATS=1 PND_ES2_SCALER=1 $H/scaler $c) > /tmp/scaler.log 2>&1 || true
    case $c in mesh_*) grep -qE "^pinedra vertices 1: [1-9]" /tmp/scaler.log || { echo "$c: no draw by the GPU"; bad=1; } ;; esac
    want=$(sed -n "s/^case $c //p" /tmp/scaler.log | head -1)
    n=$(sed -nE "s/^pinedra picture .* ([0-9]+) triangles.*/\1/p" /tmp/scaler.log | head -1)
    [ "$n" = 1 ] && got=scaler || got=drawn
    [ -n "$n" ] && [ "$got" = "$want" ] || { echo "$c: $got, expected $want ($n triangles)"; bad=1; }
    echo "$c: $got"
done
unset PND_ES2_VERTS
echo "== When depth and stencil are loaded and kept (PND_ES2_TRACE=1)"
# each "case NAME |WANT" is followed by the trace line of its frame, whose depth words must be WANT exactly
(GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_TRACE=1 $H/depth) 2>&1 | grep -E "^case |^pinedra pass" > /tmp/depth.log
n=0
while read -r w c rest; do
    want=$(echo ${rest#|}); read -r line || break; n=$((n + 1))
    got=$(echo "${line%%:*}" | grep -oE "depth (loaded|kept)" | cut -c7- | tr "\n" " "); got=$(echo $got)
    [ "$got" = "$want" ] || { echo "$c: depth ${got:-neither}, expected ${want:-neither}"; bad=1; }
done < /tmp/depth.log
[ $n = 5 ] || { echo "the depth cases gave $n results, not 5"; bad=1; }
echo "== The alpha of RGB textures, which the programs no longer set: 255 however they were written"
n=0
while read -r w c a; do
    n=$((n + 1)); [ "$a" = 255 ] || { echo "$c: alpha $a, expected 255"; bad=1; }
done < <(GALLIUM_DRIVER=pinedra PND_ES2_GPU=model $H/alpha 2> /dev/null | grep "^case ")
[ $n = 7 ] || { echo "the alpha cases gave $n results, not 7"; bad=1; }
echo "== What the core cannot do is not in the extension string"
GALLIUM_DRIVER=pinedra PND_ES2_GPU=model $H/extensions > /tmp/ext.log 2>&1 || bad=1
n=$(grep -cE "^case .* (absent|ok)$" /tmp/ext.log || true)
[ "$n" = 18 ] || { grep -vE " (absent|ok)$" /tmp/ext.log; echo "the extension cases: $n of 18 ok"; bad=1; }
echo "== What Mesa leaves out between two draws because it did not change (hook.py)"
for t in 0 1; do
    GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_THREAD=$t $H/states > /tmp/states.log 2>&1 || bad=1
    n=$(grep -c "^case .* ok$" /tmp/states.log || true)
    [ "$n" = 52 ] || { grep -v " ok$" /tmp/states.log; echo "the state cases, thread $t: $n of 52 ok"; bad=1; }
done
echo "== Clear maps: tiles that hold the colour of the clear are not written again (PND_ES2_STATS=1)"
GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_STATS=1 $H/cmap > /tmp/cmap.log 2>&1 || bad=1
n=$(grep -c "^case .* ok$" /tmp/cmap.log || true)
[ "$n" = 6 ] || { grep "^case" /tmp/cmap.log; echo "the clear map cases: $n of 6 ok"; bad=1; }
k=$(sed -nE "s/^pinedra picture .* ([0-9]+) tiles kept.*/\1/p" /tmp/cmap.log | awk "{ n += \$1 } END { print n + 0 }")
[ "$k" -gt 0 ] || { echo "no tile kept in the frames of the window"; bad=1; }
q=$(sed -nE "s/^pinedra picture .* ([0-9]+) found by their signature.*/\1/p" /tmp/cmap.log | awk "{ n += \$1 } END { print n + 0 }")
[ "$q" -gt 0 ] || { echo "no tile found by its signature in the frames of the window"; bad=1; }
echo "$n cases ok, $k tiles kept, $q found by their signature"
echo "== The performance overlay at the swap (PND_HUD=1 and 5, PND_ES2_THREAD=1)"
O=/w/es2/overlay; rm -rf $O; mkdir -p $O/off $O/on $O/det $O/thr
export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model
$H/overlay $O/off || bad=1
PND_HUD=1 $H/overlay $O/on || bad=1
PND_HUD=5 $H/overlay $O/det || bad=1
PND_HUD=1 PND_ES2_THREAD=1 $H/overlay $O/thr || bad=1
python3 -B $T/check_overlay.py $O/off $O/on $O/det || bad=1
python3 -B $T/check_overlay.py $O/off $O/thr || bad=1
# its draws join the frame the program drew: the core gets as many frames as without it
a=$(PND_ES2_TRACE=1 $H/overlay - 6 2>&1 | grep -c "^pinedra pass" || true)
b=$(PND_HUD=1 PND_ES2_TRACE=1 $H/overlay - 6 2>&1 | grep -c "^pinedra pass" || true)
[ "$a" = 6 ] && [ "$b" = 6 ] || { echo "frames for the core: $a without the overlay, $b with it, expected 6"; bad=1; }
echo "== The start animation as a program: its picture of second 5 on the C model"
$H/splash --check > /tmp/splash.log 2>&1 || { echo "the start animation was not drawn:"; cat /tmp/splash.log; bad=1; }
grep -q "drawn by \"Pinedra" /tmp/splash.log || { echo "not drawn by the driver:"; cat /tmp/splash.log; bad=1; }
cat /tmp/splash.log
unset GALLIUM_DRIVER PND_ES2_GPU
echo "== Triangles across the clip planes (clip.c): every byte as with the clipper of Mesa (PND_ES2_CLIP=0)"
for m in 0 1; do GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_CLIP=$m $H/clip 60 > /tmp/clip$m 2> /dev/null & done; wait
[ $(wc -l < /tmp/clip1) = 60 ] && cmp /tmp/clip0 /tmp/clip1 || { echo "the clippers differ"; bad=1; }
echo "== Changing lists of quads (PND_ES2_SPRITES=1, sprites.c): every byte as without it"
# both orders of the inputs of the program, without and with the driver thread; and such a list between passes with GL_EQUAL
# that take the positions of an earlier pass (again.c with "sprites")
for o in uv colour; do for t in 0 1; do
    O=/w/es2/scenes/sprites/$o$t; rm -rf $O; mkdir -p $O/off $O/on
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_THREAD=$t
    PND_ES2_SPRITES=0 $H/sprites $O/off $o > $O/off.log 2>&1 && PND_ES2_SPRITES=1 $H/sprites $O/on $o > $O/on.log 2>&1 || { echo "$o, thread $t: failed"; tail -3 $O/off.log $O/on.log; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_THREAD
    cmp $O/off/geometry.bin $O/on/geometry.bin && [ -s $O/on/geometry.bin ] || { echo "$o, thread $t: the pictures differ"; bad=1; }
    echo "$o, thread $t: $(tail -1 $O/on.log), $(cksum < $O/on/geometry.bin | cut -d" " -f1)"
done; done
for p in 0 1; do for c in same close many between cull; do
    O=/w/es2/scenes/sprites/$c$p; rm -rf $O; mkdir -p $O/off $O/on
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_PASSES=$p
    PND_ES2_SPRITES=0 $H/again $c $O/off sprites > $O/off.log 2>&1 && PND_ES2_SPRITES=1 $H/again $c $O/on sprites > $O/on.log 2>&1 || { echo "$c, passes $p: failed"; tail -3 $O/on.log; bad=1; }
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_PASSES
    for f in $O/off/*.rgba; do cmp -s $f $O/on/${f##*/} || { echo "$c, passes $p: ${f##*/} differs"; bad=1; }; done
done; done
echo "== Uploads written straight into a texture (PND_ES2_TILES=1): the texels as without it"
# uploads.c: the texels after each upload, also outside its rectangle; upload_order.c: an upload between two draws that
# sample the texture. Without and with the driver thread
for t in 0 1; do
    O=/w/es2/scenes/uploads/$t; rm -rf $O; mkdir -p $O/0 $O/1
    export GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_ES2_THREAD=$t
    for m in 0 1; do
        PND_ES2_TILES=$m $H/uploads $O/$m cases > $O/$m/cases.log 2>&1 && PND_ES2_TILES=$m $H/uploads $O/$m stress > $O/$m/stress.log 2>&1 || { echo "tiles $m, thread $t: failed"; tail -3 $O/$m/cases.log $O/$m/stress.log; bad=1; }
        PND_ES2_TILES=$m $H/upload_order > $O/$m/order.log 2>&1 || { echo "tiles $m, thread $t: an upload between two draws"; grep WRONG $O/$m/order.log; bad=1; }
    done
    unset GALLIUM_DRIVER PND_ES2_GPU PND_ES2_THREAD
    for f in checks.csv stress.csv; do cmp $O/0/$f $O/1/$f && [ -s $O/1/$f ] || { echo "thread $t: $f differs"; bad=1; }; done
    grep -q "direct texture tiles enabled" $O/1/order.log || { echo "thread $t: PND_ES2_TILES=1 was not taken"; bad=1; }
    echo "thread $t: $(cat $O/1/checks.csv $O/1/stress.csv | wc -l) lines of checks, $(tail -1 $O/1/order.log)"
done
echo "== A game'"'"'s own lines in the OSD: the two calls, found by name (osd.c)"
GALLIUM_DRIVER=pinedra PND_ES2_GPU=model PND_OSD_MAP=detail:25:2:3,coin:27:0:0 PND_OSD_DETAIL=2 PND_OSD_PULSED=0x0 $H/osd || bad=1
echo "== The screen'"'"'s refreshes: the three calls, found by name (refresh.c)"
GALLIUM_DRIVER=pinedra PND_ES2_GPU=model $H/refresh || bad=1
echo "== For information: the same scenes against softpipe, whose rules differ in places (lines, 16-bit targets)"
python3 -B $T/compare.py /w/es2/scenes/pinedra /w/es2/scenes/softpipe 99 || true
exit $bad
'
