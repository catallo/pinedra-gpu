# The ES2 profile's driver

OpenGL ES 2.0, ES 1.1 and desktop OpenGL 2.1 for the ES2 profile's core ([`doc/SPEC_ES2.md`](../../doc/SPEC_ES2.md)): a Gallium driver,
pinedra, inside Mesa 21.3.9. Programs get a context through EGL; a pbuffer of the surfaceless platform is the screen,
and `eglSwapBuffers` shows it. The core's session claim, lost-core watch, command ring, fences and display go through
the device layer that the GL driver uses too (`driver/src/dev.c`, `dev_open_es2`). The GL driver (`libGL.so.1`) stays
the GL core's; each program's start script chooses its library by the path it sets.

| Path | What it holds |
|---|---|
| `pinedra/` | The Gallium driver, in Mesa's style. `mf_screen.c` the screen and its capabilities, `mf_context.c` the state and the frames, `mf_compile.c` the fragment-program compiler, `mf_vs.c` the vertex shaders on the CPU, `mf_direct.c` the triangles' fast path, `mf_help.c` a large draw's vertices on both CPUs, `mf_resource.c` textures and buffers, `mf_thread.c` the driver thread, `mf_overlay.c` the performance overlay (the GL driver's `hud_core.c`), `mf_hw.c` the core through `dev.c`. A game's own lines in the OSD (`pnd_es2_osd_value`, `pnd_es2_osd_pressed`) are the GL driver's `osd.c` |
| `hook.py` | Adds the driver to Mesa's tree, and the changes it needs in Mesa itself: array indices without integers, a pbuffer as the screen (with the overlay at its swap), faster vertex fetching, the draw module's guard band with GL's depth range, no names of extensions that the core cannot do |
| `build.sh` | Downloads Mesa 21.3.9 (checked against its SHA-256) and builds it with the driver in the `pinedra-arm` image, for the MiSTer and for the PC |
| `pack.sh` | The release's zip: the core at 125 and 100 MHz, the MiSTer's libraries, the licences and `SOURCE.txt` |
| `tests/` | The checks on the PC build: `run.sh`, the compiler against the model (`test_compiler.py`, `shaders.py`, `tgsi.py`, `mf_compile_test.c`) and the scenes (`scenes.c`, `compare.py`), the scaler (`scaler.c`), depth and stencil loaded and kept (`depth.c`), the alpha of RGB textures (`alpha.c`), the extension string (`extensions.c`), what Mesa leaves out between two draws (`states.c`), the calls for a game's OSD lines (`osd.c`). `calls.c` is no check: it measures what the GL calls cost the program's thread |

## Building

```sh
docker build -t pinedra-arm driver/docker
driver/es2/build.sh work                 # the MiSTer's libraries: work/es2/arm/lib/
driver/es2/build.sh work host            # the PC build with the C model in the core's place: work/es2/host/
driver/es2/tests/run.sh work             # the checks, on the PC build
```

Beside the libraries, `work/es2/arm/licenses/` has the licence texts of Mesa and libdrm: ship them too. `pack.sh` makes a
release of the core and the driver, one zip with both clocks of the core, the libraries and the licences.

`work/es2/arm/splash` is Pinedra's start animation for this core (`splash.c`): the GL driver's animation
(`driver/src/splash.c`) as a program that draws it with OpenGL ES 1.1, since Mesa plays none. A game's start script
runs it before the game, with the environment below. It is in the release too.

The first build takes a quarter of an hour; afterwards only what changed is built again. On the MiSTer the libraries
go into one folder, which the program's start script puts first in its library path:

```sh
export LD_LIBRARY_PATH=$DIR LIBGL_DRIVERS_PATH=$DIR EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=pinedra
```

On a core that is not of the ES2 profile the driver is not there, and Mesa draws with softpipe on the CPU. Programs
written for SDL2 need nothing of this: the runtime's SDL2 (`ports/runtime`) makes the context through EGL when the ES2
core is loaded, and sets `GALLIUM_DRIVER` itself ([`doc/SDL2.md`](../../doc/SDL2.md), "On the ES2 profile's core").

## Making a release

A release is the core and the driver that belong together, in one zip, on this repository's Releases page. Make one
when either of them changed.

1. Everything is merged and CI is green on `main`. Work on a clean checkout of it.
2. **The core.** If it changed: raise its version (`ES2_VER_MAJOR`, `MINOR` and `PATCH` in `fpga/own/pinedra_top.sv`)
   and compile it at 125 and at 100 MHz, both with their timing met. If only the driver changed, take the two core
   files of the release before.
3. **The driver.** CI's artifact `es2-armhf` of that `main`, or `driver/es2/build.sh work`.
4. **On a MiSTer:** a few games with the files that will be released, at 125 and at 100 MHz where the core is new.
5. **The zip:** `driver/es2/pack.sh CORE125 CORE100 DRIVER Pinedra_ES2_DATE.zip`. It refuses a compile that missed its
   timing. For a driver change alone, exchange `lib/`, `splash` and `licenses/` in the zip of the release before, and
   say in `SOURCE.txt` which commit they are from.
6. **The release:** the tag is `es2-` and the date, the title `Pinedra ES2 1.1.0 (OpenGL ES 2: core and driver)` with the
   core's version, and what is new behind it when that version stayed the same (`Pinedra ES2 1.1.0 with ...`).

   ```sh
   { cat sdk/which_release.md; echo; cat notes.md; } > text.md
   gh release create es2-DATE Pinedra_ES2_DATE.zip --target main --latest=false \
       --title "Pinedra ES2 VERSION (OpenGL ES 2: core and driver)" --notes-file text.md
   ```

   `notes.md` says what is new, what a program has to do for it, the zip's SHA-256 and what was tested.
   `--latest=false` matters: GitHub's "Latest" stays with the SDK, which links to it. A published release is not
   changed any more. A fix is a new one, with a new tag.
7. **Pinedra Collection** takes a release in with a pull request there: the tag, the zip's name and its SHA-256 in
   `ports/es2core/build.sh`.

## The checks

In CI on `main` and on pull requests that change the driver, `dev.c`, the ES2 profile's model or the build image:

1. **The shader compiler**: random fragment programs, compiled by `mf_compile.c`, run on the ES2 profile's Python
   model (`pinedra.es2.core`) and agree with the TGSI that Mesa gave, run on a floating-point interpreter. Once
   without the dot product, once with it (a core of level 3), and once with varyings that are 1 all over the draw.
2. **The scaler's pictures**: `scaler.c` ends frames in 23 ways; those that `PND_ES2_SCALER=1` may leave to the core's
   scaler are left out, and all others are drawn. The driver decides that in its direct path, which needs NEON, so this runs
   only on an ARM PC (CI's x86 runners skip it).
3. **The scenes**: `scenes.c` draws 62 small scenes, one or more for each part of the driver, with the driver on the
   C model of the core (`model/es2_c`, `PND_ES2_GPU=model`). Each picture must have its recorded SHA-256
   (`goldens.json`; without NEON `goldens_nodirect.json` over it). Softpipe draws them too, for information only.

On a MiSTer the same scenes, drawn by the core, equal the C model's in every byte; each pull request gives those
results.

### Comparing sprite draws on a MiSTer

Build `tests/sprites.c` with the ARM EGL and GLESv2 headers and libraries from the ES2 build.
Run it with the ES2 core active and the new driver in both runs. Leave the direct path and
deduplication enabled.

```sh
mkdir before after
PND_ES2_SPRITES=0 ./sprites before
PND_ES2_SPRITES=1 ./sprites after
cmp before/geometry.csv after/geometry.csv
cmp before/geometry.bin after/geometry.bin
```

Each file of pixels contains 100 consecutive 96 × 96 RGBA8 images in CSV order. The cases include
corners with equal positions but different UVs or colours, clipping, culling and draws spanning
several vertex work units. A completely visible draw must use the original vertex offsets even
if an earlier draw compacted its output.

## Settings

| Variable | Meaning |
|---|---|
| `PND_HUD=1`, `5` | Pinedra's performance overlay at the top right, as the GL driver's (`driver/src/hud_core.c`): frames a second, the frame's time, the CPU's, the driver thread's (`DRV`, with `PND_ES2_THREAD=1`) and the GPU's time a frame, a graph of the last frames; `5` with Linux's figures (each CPU's load, the clock, the memory). Without it, Pinedra Collection's Performance overlay for its games (`all.cfg`'s `overlay=`); Alt + Print Screen steps it through compact, detailed and off. Drawn at `eglSwapBuffers` into the program's frame (`mf_overlay.c`); no notices (`2`) |
| `PND_CPU_MHZ=n` | The ARM's clock while the program runs, 800, 1000 or 1200 MHz, as with the GL driver (`driver/src/cpu.c`): the clock it found comes back at the program's end. Pinedra Collection's Processor clock (`all.cfg`'s `cpu_mhz=`) goes over it for Collection's games, `PND_CPU_FORCE` over both |
| `PND_ES2_THREAD=1` | The driver in a thread of its own on the second CPU, for games with many vertices. `PND_ES2_THREAD_CPU`, `PND_ES2_THREAD_NICE`: its CPU and priority (1, -10) |
| `PND_USB_IRQ=0`, `1` | With the driver's thread on the second CPU: leave the USB controller's interrupt alone (`0`), or keep it on the second CPU (`1`). Without it the driver moves it there while the program's CPU is full, and back when it has a fifth to spare, as the GL driver does (`mf_irq.c`) |
| `PND_ES2_VSYNC=n` | The screen's refreshes a picture waits for, 0 to 4; 1 without it, `0`: none. A number: a word such as `no` or `false` counts as not set. With `0` every frame is drawn into the framebuffer on the screen, which shows parts of two frames (tearing, in whole tiles); a program's interval of 0 and `PND_VSYNC=0` do the same. For programs that use EGL themselves: SDL sets the program's own interval with the context (`pnd_es2_swap_interval`; 0 unless the program asks for one) |
| `PND_VSYNC=n` | The same, over `PND_ES2_VSYNC` and the program's interval, as with the GL driver (Pinedra Collection's Vertical sync: Off 0, On 1) |
| `PND_HZ=n` | A fixed frame rate, 25 to 100, decimals too: the screen's mode at that rate, at twice it under 45, and every picture waits for one refresh of it, two under 45, unless `PND_VSYNC=0`. Which TVs take which rate, and the 1080p mode it needs, are as with the GL driver ([`sdk/docs/06-environment.md`](../../sdk/docs/06-environment.md); `mf_rate.c`) |
| `PND_VRR=1` | Pictures are shown when they are finished (variable refresh), on a TV that names a FreeSync range; `PND_VRR_MIN` (49): the lowest rate. Not beside `PND_HZ` |
| `PND_ES2_SCALER=1` | Leave enlarging to the core's scaler: a window's picture that is one whole texture, drawn before by the program, enlarged by a whole number with the nearest pixel, is not drawn; the screen shows the texture. From the second such picture on that takes no frame of its own: the end of the texture's frame waits for the swap, so the GPU can prepare the next picture while it draws this one. Saves 3.4 ms at 640 x 360. The picture is the same while MiSTer's video filter is off (nearest pixels) and the window has the screen's ratio as before; with a filter, or on the analog output, the size changes between such pictures and drawn ones. `2` also says why a picture does not qualify. Off by default |
| `PND_SAFE=n` | The CRT's visible area, percent (without it the core's OSD's, as for the OpenGL driver): a window of 640 x 480 or 320 x 240 reduced by it (the start script passes it, `pinedra_area.h`) gets that size's framebuffer, itself unscaled in the middle, black around it. Unlike the OpenGL driver a 640 x 480 window is not drawn reduced |
| `PND_WIDE=0`, `PND_PORTRAIT=0` | A window wider than 4:3 (16:9: 640 x 360, 320 x 180) gets a 4:3 framebuffer of its width, black above and below, and a window on end one of its height, black at the sides (left edges on 16 pixels): the analog output spreads any framebuffer over the 4:3 screen, HDMI fits it by its size, so both keep the shape. These turn each off |
| `PND_240P=1` | A 640 x 480 framebuffer is shown as 640 x 240, every second line, which a 15 kHz CRT shows without interlace; all 480 lines are still drawn |
| `PND_ES2_GRAB=n` | Every nth picture (32-bit pixels), once drawn, to `PND_ES2_GRAB_DIR` (default `/tmp/pnd_grab`) as `NNNNN.argb`: width, height (32 bits each), then rows of 0xAARRGGBB |
| `PND_ES2_SIGS=0` | No signatures in the clear maps: the core writes a tile out that memory holds already, but for the clear map's colour (cores of level 6) |
| `PND_ES2_CMAP=0` | No clear maps (SPEC_ES2 §7): the core writes every tile out, also one that holds the clear's colour in memory already (cores of level 5) |
| `PND_ES2_PARTS=n` | Give the core a frame in parts of at least n triangles, so that it starts drawing sooner (200 from level 3 on; 0: whole frames) |
| `PND_ES2_VERTS=0` | The ARM shades all vertices. Without it a core of level 11 shades those of draws whose part of the buffers (by 4 KB pages) has not changed for two pictures (`mf_verts.c`), in pictures of less than 1,024 x 768 pixels, skinned models (uniforms picked by an attribute) only where less than 640 x 480 are drawn. 1: in pictures of any size; 2: from the first picture on, small draws too, for tests.
| `PND_ES2_AGAIN=0` | Passes with `GL_EQUAL` calculate their positions themselves. Without it they take those of the pass that wrote the depth, and its triangles that reach a pixel, if the position's instructions, constants, attributes and indices, the viewport, clipping and culling are the same and all come from buffer objects (`mf_again.c`). |
| `PND_ES2_PASSES=0` | The ARM shades all of such passes. Without it, on a core of level 11, it calculates only the positions, once, for the pass that writes the depth, and the GPU does the rest in every pass whose vertices have not changed for some frames; the indices may be new in each picture (`placed()` in `mf_context.c`, `mf_rows.c`). The depth is exact, as the draw's nearest one goes to the core as a polygon offset; draws whose depths are more than 2^17 steps apart, and triangles that need clipping, stay with the ARM |
| `PND_ES2_SPARE=0` | The memory of Mesa's upload buffers of 1 MB (a program's own arrays) goes back to the system each time. Without it up to four are kept for the next ones, which saves a page fault for every 4 KB copied. |
| `PND_ES2_HELP=0` | A large draw's vertices on the program's CPU alone; without it a second thread takes pieces of them when its CPU is free (`mf_help.c`) |
| `PND_ES2_LINK=0` | Send a varying's components also where they are equal or constant |
| `PND_ES2_PACK=0`, `PND_ES2_NARROW=0` | Each varying in a register of its own, also on a core of level 9; no instructions of one clock (level 8, for a grey colour level 10) |
| `PND_ES2_DOT=0` | No dot product, also on a core of level 3 |
| `PND_ES2_ASTC=0` | Do not offer ASTC textures, which Mesa decodes on the CPU (0.6 to 0.9 s for 1024 x 1024) |
| `PND_ES2_SPRITES=1` | Read XYZ, UV and byte RGBA together for interleaved 24-byte vertices. Reuse two matching corners per triangle pair when deduplication is enabled. Off by default. |
| `PND_ES2_DEDUP=0` | Shade each vertex of a non-indexed triangle list as often as it comes, not once for all its places that are the same in every byte (`mf_direct.c`, `dedup()`) |
| `PND_ES2_DIRECT=0`, `2` | Triangles through Mesa's draw module instead of `mf_direct.c`; or say once why a draw takes that way |
| `PND_ES2_TILES=1` | Copy eligible 2D texture uploads from client memory directly into the tiled allocation. Off by default. Conversions retain the usual upload path. |
| `PND_ES2_PLAIN=0` | Read textures also where they are of one colour |
| `PND_ES2_MB=n` | The C model's memory, in MB (256); on a MiSTer the core's window sets it |
| `PND_ES2_GPU=hw`, `model` | The core, or the C model (PC build only) |
| `PND_ES2_STATS=1`, `PND_ES2_TRACE=1`, `2` | A line for each picture, on a MiSTer with a second one: how many frames the core finished since the line before, and how long the last took, and on a core of level 11 one with the draws whose vertices the GPU shaded and why others stayed with the ARM, and one with the reasons for passes over a level (`PND_ES2_PASSES`); for each frame of the core, with its draws and whether depth was loaded and kept; each draw in a frame of its own |
| `PND_ES2_DEBUG=1`, `PND_ES2_SYNC=1`, `PND_ES2_VS=exec`, `check` | Print shaders and refused formats; wait for the core after each frame (with `PND_ES2_STATS=1` on a MiSTer, a line with the time of all frames of a picture together, in units of 100,000 clocks); vertex shaders interpreted, or both ways and compared |
| `PND_ES2_LESS=n`, `PND_ES2_DUMP=n` | Leave out parts of the core's work to see what they cost (bits in `mf_context.c`; wrong pictures); write the commands of a frame after picture n and the memory they read to `/tmp/pinedra.dump` or the file in `PND_ES2_DUMP_FILE` |

## Comparing texture uploads on a MiSTer

Build `tests/uploads.c` with the ARM EGL and GLESv2 headers and libraries from the ES2 build.
Run it in a fresh directory with the ES2 core active and the new driver loaded.

```sh
for mode in 0 1; do
    mkdir "run$mode"
    PND_ES2_TILES=$mode ./uploads "run$mode" cases
    PND_ES2_TILES=$mode ./uploads "run$mode" stress
done
cmp run0/checks.csv run1/checks.csv
cmp run0/stress.csv run1/stress.csv
```

The two comparisons check sampled texture contents, including pixels outside update rectangles.
For timing, divide each row of `cases.csv` by its call count and take the median of seven rounds
per case. `stream.csv` measures an update, draw and finish together for 60 frames after five warmups.
The stress cases need BGRA and unpack row length support.

## Licences

The driver (`pinedra/`, `hook.py`) is under the GNU Lesser General Public License, version 3, as the GL driver is. Mesa
keeps its own licences (mostly MIT). The PC build links the C model (`model/es2_c`, GPL 3), so that build is under the
GPL 3; the MiSTer's has none of it. The tests are under the GPL 3.
