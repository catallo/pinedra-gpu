#!/bin/bash
# setup.sh - Your port's setup, for MiSTer's Scripts menu (copy it to /media/fat/Scripts/, named
# after your port, and set the four lines below). Part of the Pinedra SDK (docs/08-shipping.md,
# "Standalone"): the player runs it once after installing your port, and again with --off (or
# after deleting your folder) to undo it.
#
# It starts your daemon at every boot (a line in /media/fat/linux/user-startup.sh), starts it
# now, and puts your shortcut(s) into MiSTer's menu: each loads your copy of the Pinedra core
# under your core name (MiSTer's <setname>), which the daemon starts your program for. The daemon
# is the SDK's launcher (launcher.sh with your launcher.txt) unless DAEMON names your own, or
# none (DAEMON=""): docs/08-shipping.md, "Starting your program".
PORT_DIR=/media/fat/myport              # your port's folder (no spaces): your core, your daemon
CORE=myport/core/MyPort                 # your copy of the SDK's core, from /media/fat, without .rbf
MENU_DIR="/media/fat/_Other"            # a folder of MiSTer's menu (it starts with _)
SHORTCUTS=("My Port|My Port")           # "the shortcut's file name|the core name (setname)", one a game
# The game's own names for the pad's buttons, for MiSTer's button dialog (OSD, Define buttons), as a
# third part: "My Port|My Port|Fire,Jump,Map,-". In the order A, B, X, Y, L, R, Select, Start, L2,
# R2, L3, R3: a "-" is a button the game does not use, a button left out or left empty keeps its
# standard name. Such a game gets an entry of MiSTer's arcade kind (.mra), which is where MiSTer
# takes button names from, and MiSTer looks for that entry's core in a folder "cores" of the menu
# folder: the setup copies your core there (docs/08-shipping.md, "The game's names for the buttons").
DAEMON="$PORT_DIR/launcher.sh"          # what starts at boot: it must return at once (run itself in the background)
DAEMON_STOP="$PORT_DIR/launcher.sh --stop"   # how --off stops it

STARTUP=${STARTUP:-/media/fat/linux/user-startup.sh}
# the boot line and its comment carry this, so that --off finds them
TAG="[pinedra-port $PORT_DIR]"
EXE=${DAEMON%% *}                       # the daemon's file (its arguments after a space)
STD=(A B X Y L R Select Start L2 R2 L3 R3)
# where MiSTer looks for an arcade entry's core: "cores" in the first folder of the path that starts with _
case "$MENU_DIR" in */_*) CORES_DIR=$(echo "$MENU_DIR" | sed 's#\(/_[^/]*\).*#\1#')/cores ;; *) CORES_DIR= ;; esac
CORE_COPY=${CORES_DIR:+$CORES_DIR/${CORE##*/}.rbf}

# the names as given -> NAMES (all twelve) and DEFS (the standard names of the buttons in use: MiSTer
# hands that list to the named buttons alone, none to a "-")
mra_lists() {
    local IFS=, i n
    local -a a
    read -r -a a <<< "$1"
    NAMES= DEFS=
    for i in "${!STD[@]}"; do
        n=${a[i]:-${STD[i]}}
        NAMES+=${NAMES:+,}$n
        [ "$n" = - ] || DEFS+=${DEFS:+,}${STD[i]}
    done
}

has_line() { grep -qF "$TAG" "$STARTUP" 2> /dev/null; }
remove_line() {
    has_line || return 0
    grep -vF -e "$TAG" "$STARTUP" > "$STARTUP.new" && mv "$STARTUP.new" "$STARTUP"
}

if [ "${1:-}" = --off ]; then
    [ -n "$DAEMON_STOP" ] && [ -x "${DAEMON_STOP%% *}" ] && $DAEMON_STOP > /dev/null
    remove_line
    for s in "${SHORTCUTS[@]}"; do rm -f "$MENU_DIR/${s%%|*}.mgl" "$MENU_DIR/${s%%|*}.mra"; done
    # the core's copy, unless the core itself lives there
    if [ -n "$CORE_COPY" ] && ! [ "$CORE_COPY" -ef "/media/fat/$CORE.rbf" ]; then
        rm -f "$CORE_COPY" "$CORE_COPY.new"
        rmdir "$CORES_DIR" 2> /dev/null
    fi
    rmdir "$MENU_DIR" 2> /dev/null
    echo "Done: the launcher no longer starts at boot, the shortcuts are out of the menu."
    exit 0
fi

[ -f "/media/fat/$CORE.rbf" ] || { echo "No core /media/fat/$CORE.rbf"; exit 1; }
if [ -n "$DAEMON" ]; then
    [ -f "$EXE" ] || { echo "No daemon $EXE"; exit 1; }
    chmod +x "$EXE"                     # files from update_all can come without the executable bit
fi
# the SDK's launcher: the programs its launcher.txt names executable too
if [ "$EXE" = "$PORT_DIR/launcher.sh" ] && [ -f "$PORT_DIR/launcher.txt" ]; then
    while IFS='|' read -r n p; do
        p=${p%$'\r'}
        case "$n" in '' | '#'*) continue ;; esac
        case "$p" in /*) ;; *) p=$PORT_DIR/$p ;; esac
        [ -f "$p" ] && chmod +x "$p"
    done < "$PORT_DIR/launcher.txt"
fi

if [ -n "$DAEMON" ] && ! has_line; then
    mkdir -p "$(dirname "$STARTUP")"
    [ -f "$STARTUP" ] || printf '#!/bin/sh\n' > "$STARTUP"
    [ -n "$(tail -c 1 "$STARTUP")" ] && echo >> "$STARTUP"
    printf '%s\n%s\n' "# $TAG: starts its programs on the Pinedra core (its setup script added this)" \
        "[ -x \"$EXE\" ] && $DAEMON # $TAG" >> "$STARTUP"
fi
mkdir -p "$MENU_DIR"
named=0
for s in "${SHORTCUTS[@]}"; do
    IFS='|' read -r file set names <<< "$s"
    case "$names" in *[\"\&\<\>]*) echo "Button names can't hold \" & < or >: $names"; exit 1 ;; esac
    if [ -n "$names" ] && [ -z "$CORES_DIR" ]; then
        echo "No button names for $file: $MENU_DIR is not a menu folder (its name starts with _)"
        names=
    fi
    if [ -n "$names" ]; then
        # the core first, so that the entry never stands without it
        if [ $named = 0 ] && ! cmp -s "/media/fat/$CORE.rbf" "$CORE_COPY"; then
            mkdir -p "$CORES_DIR"
            cp "/media/fat/$CORE.rbf" "$CORE_COPY.new" && mv "$CORE_COPY.new" "$CORE_COPY" ||
                { echo "Couldn't copy the core to $CORES_DIR"; exit 1; }
        fi
        named=1
        mra_lists "$names"
        printf '<misterromdescription>\n  <setname>%s</setname>\n  <rbf>%s</rbf>\n  <buttons names="%s" default="%s"/>\n</misterromdescription>\n' \
            "$set" "${CORE##*/}" "$NAMES" "$DEFS" > "$MENU_DIR/$file.mra"
        rm -f "$MENU_DIR/$file.mgl"
    else
        printf '<mistergamedescription>\n  <rbf>%s</rbf>\n  <setname>%s</setname>\n</mistergamedescription>\n' \
            "$CORE" "$set" > "$MENU_DIR/$file.mgl"
        rm -f "$MENU_DIR/$file.mra"
    fi
done
# no entry needs the copy any more
if [ $named = 0 ] && [ -n "$CORE_COPY" ] && ! [ "$CORE_COPY" -ef "/media/fat/$CORE.rbf" ]; then
    rm -f "$CORE_COPY" "$CORE_COPY.new"
    rmdir "$CORES_DIR" 2> /dev/null
fi
[ -n "$DAEMON" ] && $DAEMON
echo "Done: pick ${SHORTCUTS[0]%%|*} in MiSTer's menu ($(basename "$MENU_DIR" | sed 's/^_//'))."
