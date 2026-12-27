#!/bin/bash
# sdlringtest.sh - the host check of the input ring's reader in the runtime's SDL2: SDL_pinedrainput.c as
# ports/runtime/sdl2-2.30.9-pinedra.patch has it, built with tools/sdlringtest.c in place of SDL. The pad's
# and the keyboard's events have to arrive whatever count the core finds in memory. Status 0 when they do.
cd "$(dirname "$0")/.." || exit 1
P=${1:-../ports/runtime/sdl2-2.30.9-pinedra.patch}
T=$(mktemp -d "${TMPDIR:-/tmp}/sdlringtest.XXXXXX")
trap 'rm -rf "$T"' EXIT
# the two new files out of the patch, without SDL's own headers
for f in SDL_pinedra.h SDL_pinedrainput.c; do
    awk -v f="+++ b/src/video/dummy/$f" '$0 == f { on = 1; next } /^diff / { on = 0 }
                                          on && /^\+/ { print substr($0, 2) }' "$P" \
        | grep -vE '^#include "(\.\./.*|SDL_(events|hints|timer|video)\.h)"' > "$T/$f"
    [ -s "$T/$f" ] || { echo "sdlringtest.sh: no $f in $P"; exit 1; }
done
grep -oh 'SDL_SCANCODE_[A-Z0-9_]*' "$T/SDL_pinedrainput.c" | sort -u | grep -v UNKNOWN | sed 's/$/,/' > "$T/scancodes.h"
${CC:-cc} -std=gnu11 -O2 -Wall -Wextra -I"$T" -o "$T/sdlringtest" tools/sdlringtest.c -lm -ldl || exit 1
"$T/sdlringtest"
