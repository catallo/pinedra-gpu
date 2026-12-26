#!/bin/bash
# launcher.sh - Starts your program when MiSTer loads the Pinedra core under one of your names.
# Part of the Pinedra SDK (docs/08-shipping.md, "Standalone"): copy it into your port's folder
# beside launcher.txt and ship both. It needs nothing of Pinedra's own installation.
#
# MiSTer's main program loads cores but starts no programs on the ARM. This script waits for core
# loads (/tmp/CORENAME, watched with inotify, no polling), and when the name is one of
# launcher.txt's lines ("NAME|PROGRAM", PROGRAM relative to this folder, or absolute) and the core
# is a Pinedra core, it starts PROGRAM. When PROGRAM ends with 0 MiSTer's menu is loaded again;
# with 75 (the driver's status when the player loaded another core) nothing happens; anything
# else is written into the log and the menu loaded.
#
# The game's own lines in MiSTer's OSD (docs/08-shipping.md, "The game's own lines in the OSD"): a
# third part of a line, "NAME|PROGRAM|OSD FILE", names the file with them. With pinedra_osd.py
# beside this script the lines are put into the core before PROGRAM starts, and PROGRAM finds the
# player's choices in its environment (PND_OSD_<NAME>, and PND_OSD_MAP for the driver's calls).
# osd_video.txt beside this script, when it is there, follows the game's lines: the core's own
# Video page.
#
#     launcher.sh          starts it in the background (one per folder; log /tmp/pnd-launcher-ID.log)
#     launcher.sh --stop   stops it
#
# Your setup script (setup.sh) starts it at every boot from /media/fat/linux/user-startup.sh.
# Several ports, each with its own launcher, live side by side, and beside Pinedra's own daemon:
# each acts on its own names only.
HERE=$(cd "$(dirname "$0")" && pwd)
TABLE=$HERE/launcher.txt
ID=$(printf '%s' "$HERE" | md5sum | cut -c1-8)
LOCK=/tmp/pnd-launcher-$ID.lock
LOG=/tmp/pnd-launcher-$ID.log
MENU=/media/fat/menu.rbf

case "${1:-}" in
--stop)
    p=$(cat "$LOCK" 2> /dev/null)
    [ -n "$p" ] && [ -d "/proc/$p" ] && kill "$p" && echo "stopped $p"
    exit 0
    ;;
--detached) ;;
*)
    setsid "$0" --detached >> "$LOG" 2>&1 < /dev/null &
    exit 0
    ;;
esac

# one instance a folder; what it starts closes the lock's descriptor
exec 9>> "$LOCK"
flock -n 9 || { echo "$(date +%T) another launcher runs for $HERE"; exit 0; }
echo $$ > "$LOCK"

log() { echo "$(date +%T) $*"; }
mister_cmd() { timeout 5 sh -c "echo '$1' > /dev/MiSTer_cmd" || log "MiSTer_cmd: no answer"; }
corename() { cat /tmp/CORENAME 2> /dev/null; }

# launcher.txt's program for a name ($2 = osd: the file with its OSD lines, nothing when it has none)
lookup() {
    local n p o
    [ -f "$TABLE" ] || return 1
    while IFS='|' read -r n p o; do
        n=${n%$'\r'} p=${p%$'\r'} o=${o%$'\r'}
        case "$n" in '' | '#'*) continue ;; esac
        if [ "$n" = "$1" ] && [ -n "$p" ]; then
            [ "${2:-}" = osd ] && p=$o
            case "$p" in '') ;; /*) echo "$p" ;; *) echo "$HERE/$p" ;; esac
            return 0
        fi
    done < "$TABLE"
    return 1
}

# The game's lines into the core's menu, and the player's choices into the environment of what
# starts next (pinedra_osd.py put: PND_OSD_<NAME>=number a line, then PND_OSD_MAP). A core that
# takes no lines, a file with a mistake or no pinedra_osd.py: said in the log, and the program
# starts without (it then takes its options' first choices, as for a new player). $1: the file
osd_lines() {
    local out v rest=
    [ -f "$1" ] || { log "the OSD lines' file $1 is not there"; return 0; }
    [ -f "$HERE/pinedra_osd.py" ] || { log "pinedra_osd.py is not beside launcher.sh: no OSD lines"; return 0; }
    [ -f "$HERE/osd_video.txt" ] && rest=$HERE/osd_video.txt
    out=$(python3 "$HERE/pinedra_osd.py" put "$1" ${rest:+--rest "$rest"}) || { log "no OSD lines ($1)"; return 0; }
    while read -r v; do
        case "$v" in PND_OSD_[A-Z0-9_]*=*) export "$v" ;; esac
    done <<< "$out"
    export PND_OSD_FILE=$1
}

# programs drawing with a Pinedra driver (the only OpenGL on a MiSTer): a process with a libGL mapped,
# or with swrast_dri.so, the ES2 core's driver (docs/12-opengl-es2.md)
programs() {
    local m
    for m in $(grep -l -e "libGL\.so" -e "swrast_dri\.so" /proc/[0-9]*/maps 2> /dev/null); do
        m=${m#/proc/}
        echo "${m%/maps}"
    done
}

# A core just loaded shows its first framebuffer until the program's first frame, and that holds
# what the program before left there (a frame of another size: stripes). Black instead: the
# framebuffer at the start of the core's memory (this SDK's core: 640 x 480 x 4 bytes at
# 0x30000000), written through /dev/mem (python3, which the MiSTer has)
blank_screen() {
    python3 -c 'import mmap, os
m = mmap.mmap(os.open("/dev/mem", os.O_RDWR | os.O_SYNC), 640 * 480 * 4, offset=0x30000000)
m.write(bytes(640 * 480 * 4))' 2> /dev/null || log "the screen could not be cleared"
}

game_pid=
game_t=0
run() {
    local name=$1 prog=$2 osd=$3
    game_t=$(date +%s)
    (
        exec 9>&-
        log "starting $prog on $name"
        [ -n "$osd" ] && osd_lines "$osd"
        note=/tmp/pnd-gone.$BASHPID     # the driver notes there that the core went away
        rm -f "$note"
        cd "$(dirname "$prog")" && PND_GONE_NOTE=$note "$prog" >> "$LOG" 2>&1 < /dev/null
        status=$?
        gone=; [ -f "$note" ] && gone=1; rm -f "$note"
        log "$prog ended with $status${gone:+ (its core went away)}"
        [ $status -eq 75 ] && exit 0
        [ -n "$gone" ] && exit 0
        [ "$(corename)" = "$name" ] || exit 0       # another core was loaded meanwhile
        [ $status -ne 0 ] && log "$name: failed, back to the menu (the log above has its output)"
        mister_cmd "load_core $MENU"
    ) &
    game_pid=$!
    disown "$game_pid"
}

handle() {
    local name prog p i
    name=$(corename)
    prog=$(lookup "$name") || return 0
    # only on a Pinedra core: its own name (MiSTer's /tmp/RBFNAME) starts with Pinedra or p_
    case "$(cat /tmp/RBFNAME 2> /dev/null)" in
    Pinedra* | p_*) ;;
    *) log "$name: the core loaded is $(cat /tmp/RBFNAME 2> /dev/null), not a Pinedra core"; return 0 ;;
    esac
    # Main writes CORENAME more than once a load (about 4 s apart): the program started for it in
    # the last 8 s is that load's
    if [ -n "$game_pid" ] && [ -d "/proc/$game_pid" ] && [ $(($(date +%s) - game_t)) -lt 8 ]; then
        return 0
    fi
    [ -x "$prog" ] || { log "$name: $prog is not there or not executable"; return 0; }
    # at the launcher's own start a program that runs is the loaded core's (setup.sh run again):
    # it stays
    set -- $(programs)
    if [ $# -gt 0 ] && [ "$mode" = start ]; then
        log "$name: a program runs already ($*)"
        return 0
    fi
    blank_screen
    # a program of the core before leaves by itself (the driver's status 75) within a few seconds;
    # up to 5 s for it, then it is stopped
    for i in $(seq 50); do
        set -- $(for p in "$@"; do [ -d "/proc/$p" ] && echo "$p"; done)
        [ $# -eq 0 ] && break
        sleep 0.1
    done
    if [ $# -gt 0 ]; then
        log "$name: stopping $* (still running from before)"
        kill "$@" 2> /dev/null
        sleep 1
        kill -9 "$@" 2> /dev/null
    fi
    run "$name" "$prog" "$(lookup "$name" osd)"
}

log "launcher $$ for $HERE watching /tmp/CORENAME"
mode=start
handle
mode=load
exec 3< <(exec inotifywait -m -q -e close_write -e moved_to --format '%f' /tmp 2> /dev/null 9>&-)
watch_pid=$!
trap 'kill $watch_pid 2> /dev/null; exit 0' TERM INT
while read -r f <&3; do
    [ "$f" = CORENAME ] && handle
done
