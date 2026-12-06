#!/bin/sh
# show.sh COMMIT PATH - a file as it stood in an earlier commit, for the benches that compare a block with what it
# was (sim/own_top, own_yc, own_vid, own_flt): the copy kept in sim/ref/COMMIT/PATH, so that a tree without this
# history runs them as well, else the repository's history (git show)
d=$(dirname "$0")
if [ -f "$d/$1/$2" ]; then cat "$d/$1/$2"; else git show "$1:$2"; fi
