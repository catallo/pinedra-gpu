# Building bigger projects and shipping them

## Building

Inside the SDK's container (`toolchain/sdk.sh`), `$SDK` is the SDK's folder.

- **Make / plain compiler:** `arm-linux-gnueabihf-gcc -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard`
  with `-I$SDK/include` and `-L$SDK/lib -lSDL2 -lGL`.
- **CMake:** `cmake -DCMAKE_TOOLCHAIN_FILE=$SDK/toolchain/pinedra-arm.cmake -S . -B build`. It puts
  the SDK's headers and libraries first, points pkg-config at `$SDK/lib/pkgconfig`, and sets
  `OPENGL_gl_LIBRARY` to Pinedra's libGL.
- **Autotools and others:** `PKG_CONFIG_LIBDIR=$SDK/lib/pkgconfig ./configure --host=arm-linux-gnueabihf`
  with the CFLAGS above. `pkg-config` knows `sdl2`, `SDL2_image`, `SDL2_mixer`, `sdl`, `gl`, `glu`,
  `openal`.

The container also has Debian bullseye's armhf libraries (`libpng`, `zlib`, `libvorbis`,
`freetype`, `physfs`, ...) and their headers. Use the SDK's SDL2 and GL, never the container's
(Debian's SDL2 2.0.14 has no Pinedra drivers). For libraries the MiSTer doesn't have, link the
static `.a` from the container, or ship the `.so` files in your `lib/` with the SDK's.

Things that help on this CPU: `-O2` (or `-O3` for hot code), link-time optimisation (`-flto`),
`-Wl,-Bsymbolic-functions` for shared libraries that call their own exported functions. Profile
before tuning ([`07-debugging.md`](07-debugging.md)).

### Profile-guided builds

The compiler can arrange your code by how it really runs on the MiSTer: which branches are taken,
which functions are hot. On Pinedra's ports and a port we helped with this saved 3 to 7 % of the
frame time where the game's own code was the limit (Jedi Outcast 5.6 %, Jedi Academy 3.5 %, a
decompiled game's renderer 7 %), on top of `-O2` and `-flto`, without a change to the code. Where
the time goes into a script engine's generated code or `memcpy`, it gained nothing (Elite Force):

1. Build with `-fprofile-generate=/tmp/myprof -fprofile-update=atomic` (compile and link). The
   paths of the profile files include the object files' paths, so build in the same directory
   you will build the final version in.
2. Run it on the MiSTer through what players do most (menus, a level, the busy scenes), and let
   it end normally: the profile is written at exit (a program that is killed writes nothing; end
   it on `SIGTERM` with `exit()`, or call `__gcov_dump()` yourself if yours never exits). Several runs add up in the same files, so
   train every path that matters, settings that change the code taken included.
3. Copy `/tmp/myprof/*.gcda` into your source tree and build with `-fprofile-use=DIR
   -fprofile-correction -Wno-missing-profile -Wno-coverage-mismatch`. The last flag lets a
   function changed since the profile build without it, so an old profile never breaks a build.

Check that the pictures and the frame times are what you expect afterwards: a profile from one
scene can make another one slower.

## A standalone port

A port brings everything it needs: players install it and nothing else. `make dist` in the
examples builds exactly this. On the card, below `/media/fat`:

```
myport/                     your folder (any name, anywhere on the card)
  core/My Port.rbf          a copy of the SDK's core/Pinedra SDK.rbf (125 MHz), under any file name
  lib/                      a copy of the SDK's lib/ (the *.so.N files and segv_report.so)
  launcher.sh               the SDK's daemon, standalone/launcher.sh, unchanged (or your own)
  launcher.txt              My Port|run.sh
  run.sh                    sets LD_LIBRARY_PATH to lib/ and starts your program
  (your program and its data)
Scripts/myport_setup.sh     the SDK's standalone/setup.sh, its first four lines set
```

The player runs `myport_setup` once from MiSTer's Scripts menu. It:

1. adds one line to `/media/fat/linux/user-startup.sh` that starts your daemon at every boot,
2. starts the daemon now,
3. writes your shortcut(s) into a menu folder:

   ```xml
   <mistergamedescription>
     <rbf>myport/core/My Port</rbf>
     <setname>My Port</setname>
   </mistergamedescription>
   ```

Picking the shortcut loads the core under your name, the daemon sees the name and starts your
program (the SDK's daemon by the lines of `launcher.txt`). Several games in one port: one line each in
`launcher.txt` (`My Port 2|run2.sh`), one entry each in the setup's `SHORTCUTS`.

The `setname` is your core's name for MiSTer: its OSD settings, controller maps and `MiSTer.ini`
sections go by it (`[My Port]`). Choose one that won't collide with another project's core,
19 characters at most. Pinedra's own games use `p_` names, don't use that prefix.

MiSTer also sends the name over HDMI, in the packet that tells the TV or a scaler what plays
(a RetroTINK 4K picks its profile by it, and sees the first 16 characters, 14 with Direct Video),
and puts the OSD's screenshots in `screenshots/My Port`. Leave out `same_dir="1"` in
`<setname>`: with it MiSTer sends the core file's name instead and uses the core file's folder.

`setup.sh --off` (over ssh) removes the boot line and the shortcuts. A player who just deletes
your folder leaves a boot line that does nothing (it checks for the daemon first).

### The game's names for the buttons

MiSTer's button dialog (OSD, Define buttons) asks for A, B, X and Y. It can ask for "Fire" and
"Jump" instead when your game's menu entry carries the names. Give them as a third part of the
game's line in the setup's `SHORTCUTS`:

```sh
SHORTCUTS=("My Port|My Port|Fire,Jump,Map,Inventory,-,-,Enter,Menu,-,-,-,-")
```

The order is A, B, X, Y, L, R, Select, Start, L2, R2, L3, R3. A `-` is a button the game doesn't
use, and the dialog skips it. A button left out or left empty keeps its standard name. A name has
up to 31 characters and none of `,` `"` `&` `<` `>`.

The buttons keep their places: "Fire" is still the controller's A unless the player maps it
elsewhere, and a controller map saved before stays valid. So name each button as your program
uses it.

What the setup does for such a game:

- It writes an entry of MiSTer's arcade kind, `My Port.mra`, in place of the shortcut. That is the
  kind MiSTer takes button names from. It loads your core under your `setname` as the shortcut
  does, so your daemon needs no change:

  ```xml
  <misterromdescription>
    <setname>My Port</setname>
    <rbf>MyPort</rbf>
    <buttons names="Fire,Jump,Map,Inventory,-,-,Enter,Menu,-,-,-,-" default="A,B,X,Y,Select,Start"/>
  </misterromdescription>
  ```

  `default` holds the standard names of the buttons in use, one for each name that is not `-`.
- MiSTer finds such an entry's core by its file name in a folder `cores` of the menu folder
  (`_Other/cores/MyPort.rbf`), not by a path. The setup copies your core there, and `--off` removes
  the copy. MiSTer's menu does not list that folder.

The copy is made when the setup runs, so an update of your core does not reach it by itself, and
the core and the driver belong together. Better keep the core in that folder in the first place,
with a menu folder of your own: `MENU_DIR="/media/fat/_My Port"` and
`CORE="_My Port/cores/MyPort"`. Then the entry's core and yours are one file, and the setup copies
nothing.

Two things to know:

- MiSTer treats the entry as an arcade game, so a player's `[arcade]` section in `MiSTer.ini`
  applies to it. A section named as your `setname` further down in that file takes a setting back.
- The names are for a program that gets its pad through Pinedra ([`04-sdl2.md`](04-sdl2.md), "Input"). A program
  that reads the controllers from Linux itself never sees what the dialog maps, so its buttons
  must not be named there.

In Pinedra's collection a game brings a file `buttons.txt` instead and Pinedra Collection does the
rest: `ports/README.md` there, "The buttons' names".

### The game's own lines in the OSD

MiSTer's OSD can show lines of your game: options with their choices ("Detail: High") and actions
("Insert coin"). They work with MiSTer's own main program, so a port needs no main program of its
own for them. It takes a core from this SDK on (its interface level 22).

List the lines in a file, `osd.txt` for example:

```
# name   = what the OSD shows
detail   = Detail: Low, Medium, High
refresh  = Refresh rate: 60 Hz, 50 Hz
freeplay = Free play: Off, On
-
coin     = Insert coin
```

- `name = Label: Choice, Choice` is an option. The first choice is the one a new player has.
- `name = Label` without choices is an action: the OSD closes and your program is told once.
- `name = Label: *.iso, *.zip` is a file: the player picks one in MiSTer's file browser (below).
- `-` is a separating line, and `[Sound]` puts the lines after it on a page of their own called
  Sound.
- A name is made of letters, digits and `_`. A label and its longest choice have up to 26
  characters together, an action's text up to 27, and no line holds a `;` or a `"`.

Then name the file as a third part of the game's line in `launcher.txt`, and copy the SDK's
`standalone/pinedra_osd.py` beside `launcher.sh`:

```
My Port|run.sh|osd.txt
```

The launcher puts the lines into the core's menu before it starts your program. They stand at
the top of the game's OSD.

**Reading the choices.** Your program finds each option's choice in its environment, counted from
0: `PND_OSD_DETAIL=2` is High, `PND_OSD_FREEPLAY=0` is Off. For most options that is all it takes,
and a start script can pass them on as it likes:

```sh
[ "$PND_OSD_REFRESH" = 1 ] && export PND_HZ=50
exec ./mygame --detail "$PND_OSD_DETAIL"
```

While the program runs, the driver tells what the OSD holds now (`pinedra.h`):

```c
int detail = pnd_gl_osd_value("detail");      /* 0, 1 or 2. -1: no such option */
if (pnd_gl_osd_pressed("coin") == 1)          /* chosen since the call before */
    insert_coin();
```

Ask once a frame or less often. Both calls cost a read of the core's memory and nothing else. A
script can wait for the next change instead: `pinedra_osd.py wait osd.txt` prints `detail=1` or
`coin` and ends. The ES2 core's driver has the two calls as `pnd_es2_osd_value` and `pnd_es2_osd_pressed`
([`12-opengl-es2.md`](12-opengl-es2.md)).

**Picking a file.** An engine that plays many games can let the player choose one in the OSD:

```
game = Load game: *.iso, *.zip
```

- The browser starts in `games/<your setname>`, on the card or on a USB drive, and shows folders and the
  files with these extensions, up to three letters or digits each. A setname with `same_dir="1"` has
  the browser start in the folder of the core's own name instead, so leave that out.
- Your program finds the file's full path in its environment: `PND_OSD_GAME=/media/fat/games/My Port/a.iso`.
  Nothing stands behind the `=` when none was picked yet or the file is gone. A player can also go into
  a .zip: the path then goes on behind it (`.../set.zip/a.iso`), and reading that is up to your program.
- While it runs, `pinedra_osd.py wait osd.txt` prints `game=/path` when the player picks a file. The driver
  has no call for it, as the path doesn't go through the core.
- MiSTer keeps the last pick by itself, without "Save settings", so the next start has it. It opens the
  file but neither MiSTer nor the core reads it, however large it is.
- A game has up to four such lines, and they take none of the 38 bits of options and actions. The
  player can pick a file, not a folder.
- For an engine whose games are folders, let the player pick a file inside and take its folder
  (`dirname "$PND_OSD_GAME"`). MiSTer's browser filters by the last extension alone, not by a file's name, so
  the player may pick another file than the one you meant: look at what is in the folder, not at the name.

An engine that has to be started again for another game can leave that to its start script. This one runs in
bash, and the engine has to end when it gets SIGTERM:

```sh
game=$PND_OSD_GAME
while :; do
    ./engine "$game" & pid=$!
    new=
    while kill -0 $pid 2> /dev/null; do
        line=$(python3 pinedra_osd.py wait osd.txt 2) || continue      # 2 seconds without a change
        case "$line" in game=/*) new=${line#game=}; kill $pid; break ;; esac
    done
    wait $pid; status=$?
    [ -n "$new" ] || exit $status
    game=$new
done
```

**Where the choices are kept.** They are the OSD's own, as on any MiSTer core: MiSTer keeps them
for your game's name when the player picks "Save settings" in the OSD, and loads them with the
core. So don't keep the same setting in a file of your own as well.

**Room.** A core's menu has 927 characters for a game: the lines above take 106 of them. The
core's own lines that follow yours (the Video page with the aspect ratio, analog video and the
CRT's picture position, then the buttons' names and the version) need 738, and they only stay
when you copy the SDK's `standalone/osd_video.txt` beside `launcher.sh`. With it, 189 characters
are yours. For more, shorten your copy of that file by lines of the Video page your game does not
need (the three lines of the CRT's picture position alone take 387). Keep its last three lines
(`J`, `jn`, `V`) and keep them last: MiSTer looks up the buttons' names there, and a line it does
not draw must not stand before one it draws, or every choice in the OSD lands on another line
(`pinedra_osd.py` refuses such a file). This shows the menu text a file makes and its length, on any computer:

```sh
python3 pinedra_osd.py text osd.txt --rest osd_video.txt
```

**Good to know.**

- Add new lines at the end of the file. Options take their places in the file's order, so a new
  line in the middle would move the choices players saved.
- A game has 38 bits for its lines: an action takes one, an option with two choices one, with up
  to four choices two, and so on.
- The lines go with the core. When the player loads another core or another game, nothing of
  yours is left in its menu.
- On an older core the lines don't show. Your program then gets every option's first choice and
  `pnd_gl_osd_value` returns -1, so pick first choices a game can run with.
- With your own daemon in place of the launcher, call the tool yourself before the program
  starts and export what it prints: `python3 pinedra_osd.py put osd.txt`.

In Pinedra's collection a game brings the same file and Pinedra Collection does the rest.

### What travels together

The core and the driver of one SDK belong together: the driver talks to the core it was built
for. Ship `core/` and `lib/` from the same SDK, and update both when you move to a newer SDK.
The driver and the runtime's own files are under the LGPL-3.0, the core under the GPL-3.0: ship
them as they are and point to their source (github.com/catallo/pinedra-gpu).
Ports with different SDK versions live side by side on one card, each with its own copy.

### Beside Pinedra's game collection

Players may also have Pinedra Collection (the game collection) installed. That's fine: its daemon acts
only on its own games' names, your daemon only on yours, and each runs its own copy of the core
and the driver. Never put files into `/media/fat/pinedra` or `/media/fat/games/pinedra`: they
belong to the collection and its updates.

### In Pinedra's collection, if you like

Your port is yours, and shipping it on your own as above is the normal way. If you'd ever like it
to become part of Pinedra's game collection as well (installed through update_all with the other
games, started from Pinedra Collection), you're welcome to: open a pull request at
github.com/pinedra-collection/collection, or an issue there to talk it over first. It's an offer, not something you're asked to do.

## Starting your program

MiSTer loads cores, but it never starts a program on the ARM. Something has to watch for your
core and start your program. Pick one:

1. **The SDK's daemon,** `standalone/launcher.sh`: ship it with a `launcher.txt`, and the setup
   script runs it. It's what `make dist` uses, a hundred lines of bash you can read and adapt.
2. **Your own daemon,** if you want other behaviour (your own menu on exit, error screens,
   several programs, logs where you like). Set `DAEMON` and `DAEMON_STOP` in the setup script to
   its start and stop commands, or `DAEMON=""` and start it your own way. It has to follow the
   rules below.
3. **Pinedra's collection daemon,** when the player has Pinedra GPU installed (20261121 or
   later): a line in `/media/fat/pinedra/cores.d/` (see "Shortcuts while developing"). Handy
   while developing. A port shouldn't count on it.
4. **`main=`** in your `MiSTer.ini` section, for a program that replaces MiSTer's main program.

### Rules for your own daemon

- **Watch `/tmp/CORENAME`.** MiSTer writes the core's name there at every load (your
  `setname`), and often a second time about 4 s later for the same load: treat writes within a
  few seconds as one load. inotify on `/tmp` (`close_write`, `moved_to`) beats polling.
- **Act on your own names only, and only on a Pinedra core:** `/tmp/RBFNAME` holds the core's
  own name, `Pinedra SDK` for the SDK's core (`Pinedra Collection` or `p_...` for the collection's).
  Other daemons, the SDK's and Pinedra's, do the same for theirs: several live on one card.
- **Clear the screen** before starting (optional): until your first frame a freshly loaded core
  shows whatever the program before left in its first framebuffer. The SDK's daemon has
  `blank_screen` to copy.
- **One program on the GPU at a time.** When a core is loaded again, the program before it gets
  told to leave and ends within about 3 s with status 75. Wait for it (processes that have a
  `libGL.so` mapped, or `swrast_dri.so` on the ES2 core) before starting yours. If you don't, the
  driver hands the GPU to the program that opened it last and the old one leaves anyway, but both run
  for a moment.
- **Start your program with `PND_GONE_NOTE=FILE`** (a file name of your choice): the driver writes
  that file when the core goes away, also for programs that end with their own status.
- **When it ends:** status 75 or the note there means the player loaded another core: do
  nothing. Status 0: bring back MiSTer's menu, `echo "load_core /media/fat/menu.rbf" >
  /dev/MiSTer_cmd`. Anything else is your call (the SDK's daemon logs it and loads the menu).
  Write to `/dev/MiSTer_cmd` with a timeout: without MiSTer's main program running it blocks.
- **Run from `/media/fat/linux/user-startup.sh`** at boot, detached (the boot script waits for
  each line), one instance (a lock file).

## What the player gets

- MiSTer's OSD (F12) over your program, with the core's Video page (core 1.5.0 and newer), saved by
  your core's name: the picture's shape on HDMI (Original or Full screen), the analog output and its
  15 kHz modes, the vertical sync's source, and for a CRT the picture's position, a flicker filter and
  the visible area. The core applies all of them itself, and the driver the visible area (a 640 x 480
  window drawn reduced in the middle, as with `PND_SAFE`, which wins when you set it). Programs can't
  add OSD entries of their own yet.
- A `MiSTer.ini` section named as your setname applies to your program: video mode, scaler and so
  on.
- MiSTer.ini's `vga_mode` works as with MiSTer's own cores: `rgb`, `ypbpr`, `svideo`, `cvbs`, and with a
  core newer than 1.7.0 `subcarrier` (the colour carrier on the VGA socket's vertical sync pin, for boards
  that make composite and S-Video with an encoder chip of their own).
- Status 0 at the end brings back MiSTer's menu, so give your program a Quit.

## Distributing

An update_all database of your own (MiSTer's Downloader format) can carry the whole port: the
folder, the setup script in `Scripts/`. The player then runs the setup once. Avoid symbolic links
in what you ship (the card's file system may not keep them): the `lib/` copy needs only the
`*.so.N` files.

## Shortcuts while developing

On a card with Pinedra's collection installed (release 20261121 or later) you can skip your own
daemon while you iterate: a line `My Port Dev|/media/fat/myport/run.sh` in a file in
`/media/fat/pinedra/cores.d/` makes Pinedra's daemon start your program when its core
(`pinedra/config/Pinedra Collection`) is loaded under that name. Use another name than your shipped
port's, or both would start it.
