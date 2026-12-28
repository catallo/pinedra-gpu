#!/bin/bash
# launcher_test.sh ROOT: the lookup and osd_lines of sdk/standalone/launcher.sh with a stand-in for the control block
# (tests/test_osd_lines.py runs it)
ROOT=${1:?the repository}
L=$ROOT/sdk/standalone
T=$(mktemp -d)
n=0 bad=0
ok() { n=$((n + 1)); if eval "$2"; then echo "ok $n $1"; else echo "NOT OK $n $1"; bad=$((bad + 1)); fi; }
cp "$L/launcher.sh" "$L/pinedra_osd.py" "$T/"
# the functions alone: everything from "log()" to the line before "game_pid=" needs no MiSTer
{ echo "HERE=$T; TABLE=$T/launcher.txt"; sed -n '/^log() /,/^game_pid=/p' "$T/launcher.sh" | sed '$d'; } > "$T/fn.sh"
head -c $((0x5000)) /dev/zero > "$T/mem"
python3 -c "
import struct
f=open('$T/mem','r+b'); f.seek(0x10); f.write(struct.pack('<Q',0x0000001652444E50)); f.seek(0x2010); f.write(struct.pack('<Q',(1<<25)|(1<<27)))"
printf '# games\nMy Game|bin/game.sh|my game/osd.txt\r\nOther|/abs/other\nThird|t.sh|/abs/osd.txt\n' > "$T/launcher.txt"
mkdir -p "$T/my game"; printf 'detail = Detail: Low, Medium, High\nmode = Mode: Arcade, Story\ncoin = Insert coin\n' > "$T/my game/osd.txt"
export PND_OSD_MEM=$T/mem
. "$T/fn.sh"
ok "the program of a line with three parts" '[ "$(lookup "My Game")" = "$T/bin/game.sh" ]'
ok "its OSD file, relative to the folder, a CR at the line end dropped" '[ "$(lookup "My Game" osd)" = "$T/my game/osd.txt" ]'
ok "a line with two parts has no OSD file" '[ -z "$(lookup Other osd)" ] && lookup Other osd > /dev/null && [ "$(lookup Other)" = /abs/other ]'
ok "an absolute OSD file" '[ "$(lookup Third osd)" = /abs/osd.txt ]'
ok "a name not in the table" '! lookup Nobody > /dev/null && ! lookup Nobody osd > /dev/null'
out=$( osd_lines "$T/my game/osd.txt" > "$T/log" 2>&1; env | grep "^PND_OSD_" | sort | tr "\n" " " )
ok "the choices, the table and the file are in the program's environment" '[ "$out" = "PND_OSD_DETAIL=1 PND_OSD_FILE=$T/my game/osd.txt PND_OSD_MAP=detail:25:2:3,mode:27:1:2,coin:28:0:0 PND_OSD_MEM=$T/mem PND_OSD_MODE=1 PND_OSD_PULSED=0x0000000000000000 " ]'
txt() { python3 -c "
import struct
b=open('$T/mem','rb').read()
t=bytes(struct.unpack_from('<Q',b,0x3000+8*i)[0] & 255 for i in range(928)); print(t[:t.index(0)].decode())"; }
ok "the lines are in the core's words" '[ "$(txt)" = "O[26:25],Detail,Low,Medium,High;O[27],Mode,Arcade,Story;R[28],Insert coin;" ]'
printf 'P1,Video;\nP1O[7],Aspect ratio,Original,Full screen;\n' > "$T/osd_video.txt"
( osd_lines "$T/my game/osd.txt" > /dev/null 2>&1 )
ok "osd_video.txt beside the launcher follows the game's lines" '[ "$(txt)" = "O[26:25],Detail,Low,Medium,High;O[27],Mode,Arcade,Story;R[28],Insert coin;P1,Video;P1O[7],Aspect ratio,Original,Full screen;" ]'
out=$( osd_lines "$T/nothing.txt" 2>&1; env | grep -c "^PND_OSD_[A-LN-Z]" )
ok "a file that is not there: said, the program starts without" 'echo "$out" | grep -q "is not there" && [ "$(echo "$out" | tail -1)" = 0 ]'
mkdir -p "$T/tmp" "$T/media/fat/config" "$T/media/fat/games/E"
printf 'game = Load game: *.iso\n' > "$T/pick.txt"; printf E > "$T/tmp/CORENAME"
f="$T/media/fat/games/E/it's \$(touch ran) \`touch ran\` = 1.iso"; touch "$f"; printf '%s\0\0' "$f" > "$T/media/fat/config/E.s0"
out=$( export PINEDRA_OSD_BASE=$T; osd_lines "$T/pick.txt" > /dev/null 2>&1; printf %s "$PND_OSD_GAME" )
ok "a picked file's path arrives as it is, and nothing in it is run" '[ "$out" = "$f" ] && [ ! -e ran ]'
printf 'a = One; two\n' > "$T/bad.txt"
out=$( osd_lines "$T/bad.txt" 2>&1; env | grep -c "^PND_OSD_[A-LN-Z]" )
ok "a file with a mistake: said with its line, the program starts without" 'echo "$out" | grep -q "bad.txt line 1" && echo "$out" | grep -q "no OSD lines" && [ "$(echo "$out" | tail -1)" = 0 ]'
rm "$T/pinedra_osd.py"
out=$( osd_lines "$T/my game/osd.txt" 2>&1 )
ok "no pinedra_osd.py: said" 'echo "$out" | grep -q "not beside launcher.sh"'
echo "$n checks, $bad failed"; rm -rf "$T"; [ $bad -eq 0 ]
