#!/bin/bash
# tool_test.sh ROOT: sdk/standalone/pinedra_osd.py against a file that stands in for the control block
# (tests/test_osd_lines.py runs it)
ROOT=${1:?the repository}
T=$(mktemp -d)
P="python3 -I $ROOT/sdk/standalone/pinedra_osd.py"
n=0 bad=0
ok() { n=$((n + 1)); if eval "$2"; then echo "ok $n $1"; else echo "NOT OK $n $1"; bad=$((bad + 1)); fi; }
mem() { head -c $((0x5000)) /dev/zero > "$T/mem"; }
w64() { python3 -c "
import struct,sys
f=open('$T/mem','r+b'); f.seek(int(sys.argv[1],0)); f.write(struct.pack('<Q',int(sys.argv[2],0)))" "$1" "$2"; }
r32() { python3 -c "
import struct,sys
f=open('$T/mem','rb'); f.seek(int(sys.argv[1],0)); print('%08x' % struct.unpack('<I',f.read(4))[0])" "$1"; }
lines() { python3 -c "
import struct
b=open('$T/mem','rb').read()
t=bytes(struct.unpack_from('<Q',b,0x3000+8*i)[0] & 255 for i in range(928))
assert all(struct.unpack_from('<Q',b,0x3000+8*i)[0] < 256 for i in range(1,928))
print(t[:t.index(0)].decode())"; }
export PND_OSD_MEM=$T/mem

cat > "$T/vf4.txt" <<'X'
# Virtua Fighter 4's four options, as its own main program shows them
detail   = Detail: Low, Medium, High
refresh  = Refresh rate: 60 Hz, 50 Hz
reverb   = Reverb: Off, On
freeplay = Free play: Off, On
-
coin     = Insert coin
X
want='O[26:25],Detail,Low,Medium,High;O[27],Refresh rate,60 Hz,50 Hz;O[28],Reverb,Off,On;O[29],Free play,Off,On;-;R[30],Insert coin;'
ok "the text of four options, a line and an action" '[ "$($P text "$T/vf4.txt" 2> /dev/null)" = "$want" ]'

mem
out=$($P put "$T/vf4.txt" 2> "$T/err")
ok "a core without the ability: every option 0, said on stderr, nothing written" \
   '[ "$out" = "PND_OSD_DETAIL=0
PND_OSD_REFRESH=0
PND_OSD_REVERB=0
PND_OSD_FREEPLAY=0" ] && grep -q "shows no lines" "$T/err" && [ "$(r32 0x60)" = 00000000 ] && [ -z "$(lines)" ]'

# a core of level 22 by its interface word, the daemon's mask 1 there, the player's saved choices in the option word
w64 0x10 0x0000000C32534550; w64 0xC0 0x32534550000C0016
w64 0x60 0x4544494800000001
w64 0x2010 $(( (2 << 25) | (1 << 27) | (1 << 29) | 0x7F ))
out=$($P put "$T/vf4.txt")
ok "put on a core with the ability: the lines are in the control block" '[ "$(lines)" = "$want" ]'
ok "the number is new, the mask and the tag stay" '[ "$(r32 0x60)" = 00010001 ] && [ "$(r32 0x64)" = 45444948 ]'
ok "the values are the option word's" '[ "$out" = "PND_OSD_DETAIL=2
PND_OSD_REFRESH=1
PND_OSD_REVERB=0
PND_OSD_FREEPLAY=1
PND_OSD_MAP=detail:25:2:3,refresh:27:1:2,reverb:28:1:2,freeplay:29:1:2,coin:30:0:0
PND_OSD_PULSED=0x0000000000000000" ]'
$P put "$T/vf4.txt" > /dev/null
ok "a second put: the next number" '[ "$(r32 0x60)" = 00020001 ]'
ok "env prints the same without writing" '[ "$($P env "$T/vf4.txt" | head -1)" = PND_OSD_DETAIL=2 ] && [ "$(r32 0x60)" = 00020001 ]'

# no tag in +0x60 (no daemon, a port shipped on its own): the tag is written, nothing hidden
w64 0x60 0x00000000DEAD0007
$P put "$T/vf4.txt" > /dev/null
ok "without the tag: the next number, mask 0, then the tag" '[ "$(r32 0x60)" = 00030000 ] && [ "$(r32 0x64)" = 45444948 ]'

# the number is the tool's own count (above the first character), whatever stands in +0x60 [23:16]
w64 0x60 0x4544494800000003
$P put "$T/vf4.txt" > /dev/null
ok "one who wrote the mask alone (number 0) costs no number: the next one follows" '[ "$(r32 0x60)" = 00040003 ]'
w64 0x3000 0xFF4F
w64 0x60 0x4544494800FF0003
$P put "$T/vf4.txt" > /dev/null
ok "after number 255 comes 1" '[ "$(r32 0x60)" = 00010003 ] && [ "$(r32 0x3000)" = 0000014f ]'

# the rest behind the game's lines, shorter lines leave nothing of longer ones behind
printf '# the core'"'"'s own page\nP1,Video;\nP1O[7],Aspect ratio,Original,Full screen;\n' > "$T/rest.txt"
$P put "$T/vf4.txt" --rest "$T/rest.txt" > /dev/null
ok "the rest follows the game's lines" '[ "$(lines)" = "${want}P1,Video;P1O[7],Aspect ratio,Original,Full screen;" ]'
printf 'a = Only: No, Yes\n' > "$T/short.txt"
$P put "$T/short.txt" > /dev/null
ok "a shorter text leaves nothing behind" '[ "$(lines)" = "O[25],Only,No,Yes;" ]'
$P clear --rest "$T/rest.txt"
ok "clear leaves the rest alone" '[ "$(lines)" = "P1,Video;P1O[7],Aspect ratio,Original,Full screen;" ]'

# pages, and an option's width by its choices
cat > "$T/pages.txt" <<'X'
speed = Speed: 1, 2, 3, 4, 5
[Sound]
music = Music: Off, On
-
test  = Sound test
[Cabinet]
lives = Lives: 3, 4, 5, 6, 7, 8, 9, 10, 11
X
want2='O[27:25],Speed,1,2,3,4,5;P2,Sound;P2O[28],Music,Off,On;P2-;P2R[29],Sound test;P3,Cabinet;P3O[33:30],Lives,3,4,5,6,7,8,9,10,11;'
ok "pages and widths" '[ "$($P text "$T/pages.txt" 2> /dev/null)" = "$want2" ]'
w64 0x2010 $(( (7 << 25) | (1 << 28) | (8 << 30) ))
ok "a number past the choices counts as the first" '[ "$($P env "$T/pages.txt" | tr "\n" " ")" = "PND_OSD_SPEED=0 PND_OSD_MUSIC=1 PND_OSD_LIVES=8 PND_OSD_MAP=speed:25:3:5,music:28:1:2,test:29:0:0,lives:30:4:9 PND_OSD_PULSED=0x0000000000000000 " ]'

# wait: an action pressed, an option changed, nothing
( sleep 0.4; w64 0x2018 $((1 << 29)) ) &
ok "wait prints a pressed action's name" '[ "$($P wait "$T/pages.txt" 5)" = test ]'
wait
( sleep 0.4; w64 0x2010 $(( (2 << 25) | (1 << 28) | (8 << 30) )) ) &
ok "wait prints a changed option" '[ "$($P wait "$T/pages.txt" 5)" = speed=2 ]'
wait
$P wait "$T/pages.txt" 0.3 > "$T/w"; st=$?
ok "wait ends with status 1 when nothing happens" '[ $st = 1 ] && [ ! -s "$T/w" ]'

# a file: main's image slot, the path it keeps in config/<name>.s0
export PINEDRA_OSD_BASE=$T
mkdir -p "$T/tmp" "$T/media/fat/config" "$T/media/fat/games/My Engine/sub" "$T/media/usb0/games/My Engine"
printf 'My Engine' > "$T/tmp/CORENAME"
G="$T/media/fat/games/My Engine" S="$T/media/fat/config/My Engine.s0"
touch "$G/A game's \$(x) & more.iso" "$G/sub/two.zip" "$T/media/usb0/games/My Engine/usb.iso"
keep() { python3 -c "import sys; open(sys.argv[1],'wb').write(sys.argv[2].encode().ljust(1024,b'\\0'))" "${2:-$S}" "$1"; }
printf 'game = Load game: *.iso, *.zip\nmode = Mode: A, B\n[More]\ndisk = Second disk: *.d, *.img\n' > "$T/pick.txt"
ok "a file's line, the extensions in threes, a second one on a page" \
   '[ "$($P text "$T/pick.txt" 2> /dev/null)" = "SC0,ISOZIP,Load game;O[25],Mode,A,B;P2,More;P2SC1,D  IMG,Second disk;" ]'
gone() { $P env "$T/pick.txt" | grep "^PND_OSD_GAME="; }
ok "nothing picked yet: an empty value" '[ "$(gone)" = PND_OSD_GAME= ]'
keep "games/My Engine/A game's \$(x) & more.iso"
ok "the picked file's full path, its characters as they are" '[ "$(gone)" = "PND_OSD_GAME=$G/A game'"'"'s \$(x) & more.iso" ]'
ok "a file has no place in the driver's table" '$P env "$T/pick.txt" | grep -qx "PND_OSD_MAP=mode:25:1:2"'
keep "../usb0/games/My Engine/usb.iso"
ok "a file on a USB drive" '[ "$(gone)" = "PND_OSD_GAME=$T/media/usb0/games/My Engine/usb.iso" ]'
keep "$G/sub/two.zip/inside.iso"
ok "a file inside a .zip" '[ "$(gone)" = "PND_OSD_GAME=$G/sub/two.zip/inside.iso" ]'
keep "games/My Engine/deleted.iso"
ok "a file that is gone: an empty value" '[ "$(gone)" = PND_OSD_GAME= ]'
keep "$(printf 'games/My Engine/sub/two.zip\nPND_OSD_MODE=1')"
ok "a line break in the path: an empty value" '[ "$(gone)" = PND_OSD_GAME= ]'
( sleep 0.4; keep "games/My Engine/sub/two.zip" ) &
ok "wait prints a pick" '[ "$($P wait "$T/pick.txt" 5)" = "game=$G/sub/two.zip" ]'
wait
( sleep 0.4; keep "games/My Engine/sub/two.zip" ) &
ok "... also when it is the same file again" '[ "$($P wait "$T/pick.txt" 5)" = "game=$G/sub/two.zip" ]'
wait
( sleep 0.3; : > "$S"; sleep 0.3; keep "" ) &
ok "... and that the player took it out, not main's file half written" '[ "$($P wait "$T/pick.txt" 5)" = "game=" ]'
wait
rm "$T/tmp/CORENAME"
ok "no core's name: an empty value" '[ "$(gone)" = PND_OSD_GAME= ]'

# the level: the word at +0xC0 counts only while it repeats the tag and the level, else the tag decides
lev() { mem; w64 0x10 "$1"; w64 0xC0 "$2"; $P put "$T/short.txt" > /dev/null 2>&1; [ "$(r32 0x60)" = "$3" ]; }
ok "the GL core of level 22 without the word" 'lev 0x0000001652444E50 0 00010000'
ok "the GL core of level 21" 'lev 0x0000001552444E50 0 00000000'
ok "the ES2 profile without the word counts as 21" 'lev 0x0000000C32534550 0 00000000'
ok "a word left by another build (its level differs)" 'lev 0x0000000C32534550 0x32534550000B0016 00000000'
ok "a word of another tag" 'lev 0x0000000C32534550 0x52444E50000C0016 00000000'
ok "a variant whose word says 22" 'lev 0x0000000332525650 0x3252565000030016 00010000'
ok "PND_OSD_FORCE=1 on any core" 'mem; PND_OSD_FORCE=1 $P put "$T/short.txt" > /dev/null && [ "$(r32 0x60)" = 00010000 ]'

# what a file may not hold
bad_file() { printf '%b' "$1" > "$T/bad.txt"; $P text "$T/bad.txt" > /dev/null 2> "$T/err"; [ $? = 3 ] && grep -q "$2" "$T/err"; }
ok "a name twice" 'bad_file "a = One\na = Two\n" "twice"'
ok "a name the tool's own variables have" 'bad_file "map = Map: Small, Large\n" "is taken"'
ok "a semicolon" 'bad_file "a = One; two\n" "no ;"'
ok "one choice alone" 'bad_file "a = Label: Only\n" "two choices"'
ok "a line too long for the OSD" 'bad_file "a = ABCDEFGHIJKLMNOPQRST: No, Seven77\n" "longer than"' 
ok "a label and a choice of 26 characters together fit" 'printf "a = ABCDEFGHIJKLMNOPQRST: No, Six666\n" > "$T/fit.txt"; $P text "$T/fit.txt" > /dev/null 2>&1'
ok "an extension of four letters" 'bad_file "a = Game: *.iso, *.jpeg\n" "up to three"'
ok "extensions and choices mixed" 'bad_file "a = Game: *.iso, Off\n" "up to three"'
ok "a file's line too long for the OSD" 'bad_file "a = Choose the game: *.iso, *.img, *.zip\n" "longer than"'
ok "a fifth file" 'bad_file "a = A: *.x\nb = B: *.x\nc = C: *.x\nd = D: *.x\ne = E: *.x\n" "at most 4"'
ok "a line that is none of the four kinds" 'bad_file "just words\n" "not \"name"'
ok "more bits than a game has" 'bad_file "$(for i in $(seq 1 39); do printf "a$i = Line $i\\\\n"; done)" "no bits left"'
ok "38 actions fit" 'printf "%b" "$(for i in $(seq 1 38); do printf "a$i = L$i\\\\n"; done)" > "$T/38.txt"; $P text "$T/38.txt" 2> /dev/null | grep -q "R\[62\],L38;$"'
python3 -c "print('\n'.join('o%d = Option number %d: Aaaaaaa, Bbbbbbb' % (i,i) for i in range(30)))" > "$T/long.txt"
$P text "$T/long.txt" > /dev/null 2> "$T/err"; st=$?
ok "more text than fits is refused with the numbers" '[ $st = 3 ] && grep -q "927 fit" "$T/err"'
echo "$n checks, $bad failed"; rm -rf "$T"; [ $bad -eq 0 ]
