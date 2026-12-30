# Changelog

The releases of the Pinedra SDK, newest first. An SDK release has the driver's version: the tag
`v0.5.37` is the SDK with driver 0.5.37, with a GitHub Release whose notes are its entry here.
Build your port against a release, not against `main`: `main` moves between releases.

## What stays from release to release

- The calls in `include/pinedra.h`: their names, arguments and meanings.
- The functions the driver exports (`gl*`, `pnd_gl_*`): there only ever come more of them.
- The environment variables in [`docs/06-environment.md`](docs/06-environment.md): their names and meanings.
- How a daemon starts a program ([`docs/08-shipping.md`](docs/08-shipping.md), "Rules for your own daemon"), and
  `launcher.txt`'s format.

A change to any of these is announced in the release before it and raises the driver's major
version. The core and the driver of one release belong together: ship both from the same release.
A new release changes nothing for ports already out there: each ships its own copy of the core
and the driver, and moves to a new release when its author chooses.

## Versions

One number: the driver's, in SemVer. MAJOR for a break of the list above, MINOR for something new
(functions, extensions, calls), PATCH for fixes. Every release raises it, a release with only new
documentation or examples too, so a number always names one SDK. The core has its own version,
listed in each release's `VERSIONS` (a new core comes with a new driver version). The driver is
still at 0.5: version 1.0.0 is the one that freezes `pinedra.h`.

## 0.5.89 (2026-12-30)

- **Less input delay, for any program that paces its own frames.** `pnd_gl_wait_before_refresh` waits until a chosen time
  before the screen refreshes, so a game reads its controller as late as it can and a press is on the screen sooner. In
  our test program the time from reading the input to the screen fell from 37 ms with the swap interval, or 19 ms with a
  timer of its own, to 13 ms, the same in every frame. It costs about 0.1 % of one of the ARM's cores.
- **The refreshes' times** by themselves, for a program that does its own waiting: `pnd_gl_refresh_info`.
- **A frame's times**, to find the right wait for a game: `pnd_gl_frame_info` tells when a frame was swapped, finished and
  shown. It costs 3 to 5 % of a core while it is in use, so it is mostly for development.

The guide has a section on them, "Less input delay" in [`docs/05-driver-calls.md`](docs/05-driver-calls.md). They are the
GL core's driver's, work with the cores already out, and a program that doesn't call them runs as before. Asked for by
kuzearcade.

## 0.5.88 (2026-12-29)

For games with their own lines in MiSTer's OSD, and for programs that use SDL2. It has the changes of 0.5.87 too, which
came with Pinedra Collection alone.

- **A game's own OSD lines on the ES2 core:** its driver has `pnd_es2_osd_value` and `pnd_es2_osd_pressed`, found with
  `dlsym` (`docs/12-opengl-es2.md`). They need ES2 core 1.1.0 and its driver, release `es2-20261229`.
- **The OSD calls when the core goes away:** `pnd_gl_osd_value` and `pnd_gl_osd_pressed` keep their last answers while a
  game saves and ends. Before, an option went back to its first choice, so a game could save the wrong one, and an action
  could look pressed again. Found by gmcnaught.
- **A file picked in MiSTer's OSD:** `game = Load game: *.iso, *.zip` in a game's OSD file opens MiSTer's file browser,
  and the program gets the path (`PND_OSD_GAME`, or `pinedra_osd.py wait` while it runs). For engines that play many games.
  It is in `standalone/pinedra_osd.py` alone and works on every core that shows a game's lines
  (`docs/08-shipping.md`, "The game's own lines in the OSD").
- **SDL2 on Pinedra GPU SPEC VR2:** a program that draws with that core by itself gets its window, keyboard, mouse,
  controllers and sound from SDL. Before, SDL knew the GL core and the ES2 core alone. There is no OpenGL on that core,
  and SDL says so when it is asked for one.
- **Controllers and keyboard at the first start after power-on:** SDL could take what happened to lie in memory for the
  core's count of input events, and then passed nothing on for the first 256 events (128 presses). Such a program looked
  dead to its buttons, and worked at the next start. The mend is in `libSDL2-2.0.so.0`, no program needs a change.

## 0.5.86 (2026-12-26)

A new core, 1.7.0, and the driver for it. The driver also runs on the older cores, where it does what 0.5.85
did. What is new below needs the core of this release.

- **Your game's own lines in MiSTer's OSD.** A text file names your game's options and actions.
  `standalone/pinedra_osd.py` puts them into the core's menu before your program starts, and the program finds
  the player's choices in its environment, or asks while it runs with `pnd_gl_osd_value` and
  `pnd_gl_osd_pressed` (`include/pinedra.h`). MiSTer keeps the choices with its own "Save settings", as for any
  core. A port no longer needs a build of MiSTer's main program of its own to have options in the OSD.
  `standalone/launcher.sh` takes the file as a third part of a line in `launcher.txt`
  ([`docs/08-shipping.md`](docs/08-shipping.md), "The game's own lines in the OSD").
- **`glBlendFuncSeparate` with alpha's own factors.** The core blends alpha with a pair of its own, and the
  extension string has `GL_EXT_blend_func_separate`. A port that drew its layers a second time for their alpha,
  with the color mask off, can drop that pass where the extension is listed. On an older core the color
  factors hold for alpha as before, and the extension is not listed ([`docs/03-opengl.md`](docs/03-opengl.md)).
- **A three-point texture filter**, by Turbochop: with `PND_THREE_POINT=1` the core draws `GL_LINEAR` textures
  with three-point interpolation inside each mip level, the look of the Nintendo 64. Bilinear stays the
  default ([`docs/06-environment.md`](docs/06-environment.md)).
- **The OSD on a turned screen.** With `osd_rotate` in MiSTer.ini the core draws MiSTer's OSD turned, for a
  screen that stands on its side. Before, the menu lay on its side over a Pinedra game.
- **A fixed frame rate leaves a Direct Video picture alone.** `PND_HZ` with a rate other than 60 switched HDMI
  to a 1080p mode whenever the screen's EDID lists one. With `direct_video` in MiSTer.ini that took the
  picture from a CRT behind a DAC. The driver now reads MiSTer.ini and leaves the mode alone there.
- **480i and 576i:** the field sync begins at a line sync or half a line before one, and both fields have the
  same count of lines above the picture. With Direct Video the picture's last line is no longer left out in
  every other field.
- The core is 1.7.0, at 125 MHz (`core/Pinedra SDK.rbf`) and at 100 MHz (`core/Pinedra SDK 100 MHz.rbf`).
  It reports interface level 22.

## 0.5.85 (2026-12-25)

For ports shipped on their own. The driver is 0.5.84's under the new number, and the core is 1.6.3, as in 0.5.84.

- **The game's own names for the pad's buttons** in MiSTer's button dialog (OSD, Define buttons): "Fire" and "Jump"
  in place of A and B. `standalone/setup.sh` takes the names as a third part of a game's line in `SHORTCUTS`. For
  such a game it writes the menu entry as one of MiSTer's arcade kind, which is where MiSTer takes button names
  from, and puts the core where MiSTer looks for that entry's core. `--off` removes both. A game without names
  gets its shortcut as before.
- [`docs/08-shipping.md`](docs/08-shipping.md), "The game's names for the buttons": the format, where your core should live so that an
  update reaches it, a player's `[arcade]` section in `MiSTer.ini`, and why a program that reads the controllers
  from Linux itself must not name its buttons there.

## 0.5.84 (2026-12-24)

SDL and the driver for the ES2 profile's core belong together from here on. The core is 1.6.3, as in 0.5.83.

- **SDL2 on the ES2 core** hands the program's swap interval to that core's driver. The SDL of 0.5.83 and before
  switches the driver's own vertical sync off and waits itself: with the ES2 driver of today every frame is then
  drawn into the framebuffer on the screen, and the picture tears. Take the driver and SDL of one release.
- **Sound after a core change on the ES2 core:** SDL asks the ES2 driver too whether its core is gone, and stops.
  Before, it went on writing sound that the next core played, for as long as the program took to end.
- The driver no longer reads one byte past the end of a released `GL_LUMINANCE` or `GL_ALPHA` texture when it reads it
  back. The value was never used, so no picture changes.
- `PND_STATS=N` has the texture heap in its line and a summary at the program's end for any N
  ([`docs/07-debugging.md`](docs/07-debugging.md)).
- `standalone/launcher.sh` also sees a program on the ES2 core as one that has to end first.
- New chapter: [`docs/12-opengl-es2.md`](docs/12-opengl-es2.md), shaders on the ES2 core. That core and its driver are not in the SDK yet.
- **The start animation names the core.** The first line in its corner now reads `core ogl 1.6.3` on the GL
  core (it was `core 1.6.3`) and `core es2 1.0.0` on the ES2 core.
- **A start animation on the ES2 core:** that core's driver plays none, so its release has the animation as
  a program, `splash`, for your start script to run before your program ([`docs/12-opengl-es2.md`](docs/12-opengl-es2.md), "The start
  animation").
- On the GL core nothing changes for a program: SDL's 2D renderer, vertical sync and sound work as in 0.5.83.

## 0.5.83 (2026-12-19)

The start animation can be turned. The core is 1.6.3, as in 0.5.82.

- A program that draws its picture turned, for a monitor that stands on its side, got Pinedra's start
  animation lying on its side. `PND_SPLASH_TURN=90` in its start script plays the animation turned a
  quarter clockwise (the picture's top at the screen's right edge), `270` the other way, `180` upside down
  ([`docs/06-environment.md`](docs/06-environment.md)). The animation is laid out anew for the turned screen, not just rotated: the
  logo fits the narrow side, and the versions stand in the turned picture's lower right corner.
- Without the variable nothing changes.

## 0.5.82 (2026-12-18)

The USB interrupt no longer takes its time from a game thread that has none to spare. The core is 1.6.3,
as in 0.5.81.

- The MiSTer's USB controller interrupts the processor about 8,200 times a second while a keyboard, a pad
  or a receiver is plugged in, and all of it lands on core 0, where your main thread runs: about 9 % of
  that core. The driver now moves the interrupt to core 1 while core 0 is full, and back when your thread
  has time to spare or the driver's side becomes the limit. Programs whose own thread is the limit gain
  up to 9 % in frame time (Jedi Outcast, Serious Sam, Elite Force at 640 x 480), the others stay as they
  were. Nothing in a program changes.
- `PND_USB_IRQ=0` leaves the interrupt where the system has it, `PND_USB_IRQ=1` keeps it on core 1
  ([`docs/06-environment.md`](docs/06-environment.md)).
- When the program ends, the driver puts the interrupt back on core 0. A program that is killed cannot,
  so a daemon of your own may write `3` to `/proc/irq/N/smp_affinity` (N: the `dwc2_hsotg` line of
  `/proc/interrupts`) after its program has ended.
- Under the hood the driver's device layer and SDL's `pinedra` video driver have learned a second core,
  the ES2 profile's, which has a driver of its own (Mesa, `driver/es2`) and is not part of the SDK yet.
  On the GL core, the one this SDK ships, both work as before: SDL's 2D renderer is as fast as in 0.5.81
  and no program needs a change.

## 0.5.81 (2026-12-13)

The core for two clocks, and the start animation names the clock. The core is 1.6.3, as in 0.5.80.

- The SDK has the core twice now: `core/Pinedra SDK.rbf` runs the GPU at 125 MHz, about 20 % faster in
  frames the GPU is busy with, and `core/Pinedra SDK 100 MHz.rbf` at 100 MHz, the clock it was designed
  for. Both draw the same pixels. Pinedra Collection runs at 125 MHz by default since its release
  20261213c and has a setting for 100 MHz. Ship the 125 MHz core, and the 100 MHz one for boards that
  show wrong pixels or freeze at 125 ([`docs/02-the-gpu.md`](docs/02-the-gpu.md), "The core's clock"). The driver reads the
  clock from the core, so nothing in a program changes.
- The start animation's corner has a line under the core's version, the GPU's clock as the core
  reports it: `clock 125 MHz` on the 125 MHz core, `clock 100 MHz` on the 100 MHz one, so players
  see which one runs.

## 0.5.80 (2026-12-13)

Fog that changes from draw to draw is fast again. The core is 1.6.3, as in 0.5.79.

- A game that sets many different fog densities in a frame no longer slows the driver down. Since
  0.5.67 the driver computes a fogged draw's fog from a table per fog setting, and it kept four. Duke
  Nukem 3D sets a fog density for nearly every wall and changes them with its flickering lights, so the
  driver made a new table for nearly every draw: as few as 18 frames a second in big views at 640 x 480.
  Now 64 tables are kept, and making one takes about a quarter of the time. The same views run at 115 to
  180 frames a second. The fog itself is the same: every table is the one 0.5.79 made.
- `PND_STATS=N`: the statistics line says how many fog tables were made since the last line, when there
  were any.

## 0.5.79 (2026-12-11)

The driver's lines during play no longer wait for the log. The core is 1.6.3, as in 0.5.78.

- A log on the SD card no longer costs frames: MiSTer mounts the SD card `sync`, so every write waits
  for the card: about 13 ms for one line (4 to 29 ms when measured), against 0.1 ms into `/tmp`. The
  driver wrote its lines where it made them. A port whose stderr is a file on the card and that asks for
  the statistics during play (`PND_STATS=N`) had a late frame at every line, when its frames were full.
  Now a thread of the driver's own writes the lines said during play: the statistics line, and what the
  driver says about the screen in the first frames (the TV's game mode, a fixed rate, FreeSync, HDR). The
  same text goes to the same stderr, a few milliseconds later. The lines at the start and at the end are
  written where they are said, as before. `PND_LOG_THREAD=0` writes every line at once again
  ([`docs/06-environment.md`](docs/06-environment.md)). Thanks to gibletto, who found the repeated frame in his Marvel vs. Capcom 2
  port.
- [`docs/07-debugging.md`](docs/07-debugging.md), Logs: how to keep a log of your own on the card without holding the game's
  thread.

## 0.5.78 (2026-12-10)

Core 1.6.3 with a steady picture at 15 kHz, portrait windows in shape on analog screens, the start
animation without a black moment, and the GPU's clock from the core.

- Core 1.6.3 and whole pixels at 15 kHz (0.5.77): with `pnd_gl_set_refresh` or `PND_SCAN_HZ`, a 15 kHz
  line could be half a pixel longer than the mode's. Cores up to 1.6.2 can't show that: every other line
  came out half a pixel aside on a CRT, so vertical edges wobbled at 480i and stood jagged at 240p. With
  those cores the driver now keeps 15 kHz lines to whole pixels, and the rate comes within 0.03 Hz of the
  one asked for (59.94 at 480i: 59.942). Core 1.6.3 shows the half pixels as they are and gets the nearer
  rates. Thanks to kimchiman52, who found the wobble and traced it to its cause.
- A window on end in a 4:3 frame on analog screens (0.5.76): a window taller than it is wide, up to 480
  lines, is drawn unscaled in the middle of a 4:3 frame of its height, black at the sides. An analog screen
  has no scaler and spread such a frame over its whole width: a vertical arcade game turned upright (360 x
  480) came out far too wide there. Now it is 640 x 480 (480p at 31 kHz, 480i at 15 kHz, 640 x 240 with
  `PND_240P`), the same on HDMI as before. The program sees its own window: its viewport, scissor and
  pixel reads are unchanged. `PND_PORTRAIT=0` turns it off ([`docs/06-environment.md`](docs/06-environment.md)).
- The start animation without a black moment (0.5.75): the TV's game mode, a fixed frame rate's screen
  mode (`PND_HZ`) and FreeSync (`PND_VRR`) are set once the start animation has ended. They went out 1.5 s
  after the start, and a TV goes black for a moment when it switches, which cut into the animation right
  after the logo locked. Without the animation, 1.5 s after the start as before.
- The GPU's clock from the core: a core can now say how fast its GPU runs (the control block's 0x58, top
  16 bits). Every core so far leaves 0 there, which reads as 100 MHz. The driver turns the core's clock
  counts into time with it: the longest refresh while waiting for a frame (FreeSync's lowest rate), the
  frame queue's measure of the GPU, and the GPU times in the overlay and in `PND_STATS`, which names the
  clock at the start. With today's cores nothing changes.

## 0.5.74 (2026-12-06)

Core 1.6.2 for I/O boards with their own audio chip, an opt-in scissor test on the fast path, and an
honest extension list.

- Core 1.6.2: the I2S lines to an I/O board's DAC (the MiSTer Pi's AV board, the A/V Pro 9.2) change as
  MiSTer's framework changes them, data and word select one audio clock before the bit clock falls. With
  core 1.6.1 those boards played static with the sound, with 1.6.0 nothing at all.
- `PND_SOA_SCISSOR=cull` (by Turbochop): indexed triangles that lie wholly outside the scissor box are
  dropped on the fast path before they are packed, which the GPU would otherwise discard at the
  scissor. `count` only counts them. Off by default ([`docs/06-environment.md`](docs/06-environment.md)).
- `GL_EXT_blend_func_separate` is no longer in the extension string (0.5.73): the GPU has one pair of
  blend factors for colour and alpha, and `glBlendFuncSeparate` applies the colour pair to alpha too. A
  separate alpha pair needs a second pass with the colour mask off for now ([`docs/03-opengl.md`](docs/03-opengl.md)).

## 0.5.72 (2026-12-05)

The TV's game mode as the player sets it, and core 1.6.1.

- The driver asks a TV for its game mode (ALLM on HDMI) unless `PND_TV_GAME=0`, and now reads Pinedra
  Collection's Settings, Display, TV game mode (`tv_game=` in `settings/all.cfg`) itself when the variable
  isn't set: the player's choice holds for every program, yours included ([`docs/06-environment.md`](docs/06-environment.md)).
- Core 1.6.1: on I/O boards with an expander (the A/V Pro 9.2), whose DAC takes I2S on the analog sound
  pins, the sound works again. The pins now come from registers in their own I/O cells, and the board's
  mode switch counts only after two agreeing reads.

## 0.5.71 (2026-12-04)

A fixed frame rate no longer takes a screen out of the player's mode.

- `PND_HZ`'s rates other than 60 (and 30) set a 1080p mode on HDMI, in place of the one the player
  chose in MiSTer.ini. That mode now goes only to a screen whose EDID lists 1920 x 1080: a VGA
  monitor behind an HDMI adapter, or a 1920 x 1200 one, could show no picture with it. Any other
  screen keeps its mode and its own refresh, and the swap waits for that refresh
  ([`docs/06-environment.md`](docs/06-environment.md)).

## 0.5.70 (2026-12-04)

Up to six players, and lit draws with fog as fast as without it.

- Core 1.6.0 passes all of MiSTer's pads on, players 1 to 6. SDL adds "MiSTer gamepad 2" to
  "MiSTer gamepad 6" as their players first press something, in player order
  ([`docs/04-sdl2.md`](docs/04-sdl2.md), "More players"). A program for one player sees what it saw before.
- Lit draws with fog stay on the driver's fast path, for every fog mode: a game that turns fog on in
  every room no longer falls back to the slow vertex path for its lit models (Tomb Raider's port:
  12.3 ms to 8.4 ms a frame at one spot).
- The driver's start animation ends on any pad's button.
- Core 1.6.0's timing: more margin on its HDMI paths.

## 0.5.69 (2026-12-01)

A texture list for tracking down memory leaks.

- Driver 0.5.69, the core of 0.5.68 (1.5.0).
- `PND_TEXDUMP=PREFIX` together with `PND_STATS=N` writes every texture the driver holds to
  `PREFIX.N` at each statistics line: its size, levels and format, how much memory it takes on
  the CPU and in the core's memory, and whether it's a render target or was uploaded ahead. Compare
  two lists a few minutes apart to see which textures pile up. It found a leak in Hexen's engine
  (dsda-doom 0.25.6) that filled the texture memory overnight. Nothing changes without the
  variable ([`docs/06-environment.md`](docs/06-environment.md)).

## 0.5.68 (2026-11-30)

The OSD's Video page with Full screen, and fog on the driver's fast path.

- Driver 0.5.68 (with 0.5.67), core 1.5.0.
- Core 1.5.0: a Video page in the OSD for every program on the core, saved under your core's name:
  Aspect ratio (Original, or Full screen: the picture fills the HDMI mode, and the analog output's
  picture with `vga_scaler=1`), the analog video settings, and for a CRT the picture's position, a
  flicker filter and the visible area. The core applies the aspect ratio, the position and the
  flicker filter itself ([`docs/08-shipping.md`](docs/08-shipping.md)).
- The driver takes the visible area the player chose on that page when `PND_SAFE` is not set: a
  640 x 480 window is drawn reduced in its framebuffer's middle. `PND_SAFE` still wins
  ([`docs/06-environment.md`](docs/06-environment.md)).
- Fog by the distance from the eye (linear, exp and exp2, getting thicker with the distance) no
  longer keeps a draw off the driver's fast path (driver 0.5.67): the driver thread of a game that
  fogs nearly every draw needs about a third less time.

## 0.5.66 (2026-11-29)

Less input delay for programs faster than the screen, and the overlay on a reduced CRT picture.

- Driver 0.5.66, the core of 0.5.60 (1.4.1).
- With the vertical sync on and a program faster than the screen, the frames queued between the
  program and the screen are cut to the fewest, as they already were where the GPU is the limit:
  the driver now also watches how long the swaps wait for the screen, keeps the queues short while
  that wait is at least a fifth of a frame, and makes them deep again as soon as the frames come
  4 % further apart. `PND_FRAMES_AHEAD` and `PND_CORE_AHEAD` still fix the queues: a program
  that sets them keeps that depth.
- The overlay (`PND_HUD`) stays inside the picture when `PND_SAFE` reduces the window for a CRT's
  visible area: it sized itself to the full framebuffer, so its top row and right side lay outside.
- `tools/arm/inputlag` takes a pad: `inputlag SAMPLES 0 pad CODE` presses a button (Linux code),
  `pad hat` the d-pad right and left in turn, for programs that read pads only.

## 0.5.65 (2026-11-28)

A game's own frame rate on HDMI, and large points at the window's edge.

- Driver 0.5.65 (with 0.5.64), the core of 0.5.60 (1.4.1).
- `PND_HZ` takes decimals, a game's own rate such as 59.7927 (Marvel vs. Capcom 2's arcade board).
  Within 2 Hz of 60 (58 to 62) it goes to every TV as 60 does, a fixed signal: within half a
  percent of 60 (59.94, 59.79) every TV must take it, farther off most do, some stutter and a few
  show no picture. Other rates need a TV whose FreeSync range takes them, as before, and within
  2 Hz of 50 they go as a fixed signal too: an LG C1 went black now and then with FreeSync near 50
  and 60. `PND_TV_GAME=0` now also keeps the game-mode packet from going along with FreeSync's.
- 0.5.63 dropped every point whose centre was outside the view, as GL's rule has it, so a large
  point crossing the window's edge vanished at once. Now only points that lie wholly outside the
  viewport are dropped: a large point slides off the edge as before, and the points far off the
  screen still cost nothing. The pictures are 0.5.62's.

## 0.5.63 (2026-11-28)

Points off the screen no longer cost anything.

- Driver 0.5.63, the core of 0.5.60 (1.4.1).
- A point whose centre is outside the view volume is no longer drawn, as GL says
  (before, only points beyond the near and far planes were dropped, and points off the window's
  sides were packed and drawn for nothing). Points with distance attenuation are cheaper for the
  driver's thread: they take its NEON paths now.

## 0.5.62 (2026-11-28)

Point sprites, and two settings for ports of programs made for other hardware.

- Driver 0.5.62 (with 0.5.61), the core of 0.5.60 (1.4.1).
- GL ES 1.1's point sprites and point size arrays (`GL_OES_point_sprite`, `GL_ARB_point_sprite`,
  `GL_OES_point_size_array`): a particle drawn as one textured point instead of two triangles. On
  the MiSTer at 800 MHz, 3,840 particles a frame took the driver about 6 ms as sprites against
  about 11 ms as quads, and the core became the limit. Programs that don't use them draw the same
  packets as before.
- `PND_ALPHA_BITS=0`: the window has no alpha, as a program made for a 16-bit screen (RGB565)
  expects. Blending by destination alpha takes 1 (`GL_DST_ALPHA` blends as `GL_ONE`,
  `GL_ONE_MINUS_DST_ALPHA` and `GL_SRC_ALPHA_SATURATE` as `GL_ZERO`), `GL_ALPHA_BITS` is 0 and
  `glReadPixels` gives alpha 255. Render targets keep their alpha. Without the variable nothing
  changes: the same packets, bit for bit.
- `PND_AUDIO_MS=N`: how much sound the runtime's SDL keeps queued for the core, about 21 to 256 ms
  (32 by default). A program whose sound comes in bursts is heard with gaps at 32; a longer queue
  delays every sound by as much. From the next Pinedra release, Pinedra's start scripts also take
  it from a game's settings file (`audio_ms=N` in `settings/GAME.cfg`).

## 0.5.60 (2026-11-27)

A faster texture cache in the core.

- Core 1.4.1 (`core/Pinedra SDK.rbf`), driver 0.5.60: the same driver as 0.5.59, its number raised
  for the new core. Nothing changes for your program: the same calls, the same pictures, bit for bit.
- The core's texture cache no longer crowds textures that start at round addresses into a few of its
  slots, and it keeps twice as many memory reads going at once. Programs that draw many separate
  textures gain the most: Marvel vs. Capcom 2's Dreamcast port needs 22 % less GPU time a frame in
  its character select and 10 % less in its fights, Warzone 2100 16 % less. Programs with a few
  large textures stay about where they were.

## 0.5.59 (2026-11-26)

The overlay in every program, with a detailed panel, and a red mark when a figure is over the frame.

- Driver 0.5.59 (with 0.5.54 to 0.5.58), the core of 0.5.48 (1.4.0).
- Alt + Print Screen switches the overlay in every program, also in one without SDL: the driver reads
  the key from the core's input ring itself, beside your program (which still gets every key event).
  The runtime's SDL2 keeps the key from your program, as before.
- The overlay's statistics show DRV between CPU and GPU: the driver thread's CPU time a frame (on
  core 1, the GL calls made into the core's packets). CPU, DRV and GPU turn yellow for the one the
  frames wait for and red when it takes longer than the frame (the screen's refresh, times the
  refreshes a swap waits for). A red mark under the graph flags a frame that came late while your
  program's thread waited for something outside the program and the driver (a file being read,
  another program on its core).
- A detailed panel: `PND_HUD=5` (7 with the notices), or `pnd_gl_hud` with 4 added, or Alt + Print
  Screen, which steps through compact, detailed and off. It adds the driver thread's line to the
  graph, each CPU core's load (your program's threads and the rest), the clock, the free memory,
  the time your program's thread was ready to run while its core ran something else ("CPU stolen")
  and the two busiest other programs. Its figures are read from Linux by a thread of the driver's
  at the lowest priority, only while the panel shows.
- The processor clock a player chooses in Pinedra Collection (Settings, General, Processor clock)
  applies to Pinedra Collection's own games. Your program keeps its own `PND_CPU_MHZ`.

## 0.5.53 (2026-11-26)

HDR on HDMI, the overlay by a key, and a program leaves at once when its core is loaded again.

- Driver 0.5.53 (with 0.5.51 and 0.5.52), the core of 0.5.48 (1.4.0).
- Fixed (since 0.5.48): when the core was loaded again, under another name too (a player leaving
  your program for another one that runs on the same core, or for Pinedra Collection), the driver
  could miss it, since the core's first refresh can count on the other screen. The program then ran
  on in the new core, its sound included, until the daemon ended it 5 s later. Now the driver asks
  it to end at once (SIGTERM, which SDL turns into its quit event: leave on it).
- `pnd_gl_hdr(mode)` and `PND_HDR=N` switch the TV on HDMI to HDR, as hybrid log-gamma (HLG), which
  a TV shows without a brightness calibration: 1 the picture's BT.709 colours converted into BT.2020
  (it looks as in SDR), 2 the colours sent as BT.2020 unconverted (stronger), 3 HLG with BT.709
  colours. Only a TV that is on and names HLG in its EDID gets it, the call returns 0 otherwise. The
  context's end puts the TV back to SDR.
- `pnd_gl_hud(mode)` sets the driver's overlay while the program runs: 0 to 3 as `PND_HUD`, -1 turns
  its statistics on or off. The runtime's SDL2 does that on Alt + Print Screen and keeps that key
  from the program.
- The runtime's SDL2_mixer plays MP3 (minimp3, built in).

## 0.5.50 (2026-11-25)

Fog as GL draws it, under flat shading and at the near plane.

- Driver 0.5.50, the core of 0.5.48 (1.4.0).
- Flat shading gives a triangle its provoking vertex's color, and each corner keeps its own fog.
  The driver gave every corner the provoking vertex's fog, so a flat-shaded triangle whose last
  corner lay far away, or behind the eye, came out fogged all over (Doom's fog-based light mode,
  where everything is flat-shaded, showed dark wedges up to the player's feet). Draws with fog and
  flat shading now take the driver's exact path. In Doom that costs about 0.5 ms of CPU time a frame
  and no frame rate.
- A vertex made by clipping takes the fog of its own distance, its eye position or fog coordinate
  interpolated along the edge, not the corners' fog interpolated. A floor running from behind the
  eye into the distance was fogged in front of the eye.
- `pndreplay` replays `glFogCoordf` and `glFogCoordd`.

## 0.5.48 (2026-11-24)

Your system's own refresh rate on the analog output, for emulators of systems that did not run at
60 Hz, and the ordered translucency in a chapter of its own.

- Driver 0.5.48, core 1.4.0 (`core/Pinedra SDK.rbf`). The core takes MiSTer's filter files and
  shadow masks on HDMI (the OSD's video processing), as other MiSTer cores do.
- `pnd_gl_set_refresh(hz)` and `PND_SCAN_HZ=N`: the analog output runs at the rate you ask, 59.94
  for a Naomi or an NTSC console, 59.185 for a Neo Geo. The 60 Hz modes take 53 to 63, the 50 Hz
  modes 47 to 53, within 0.01 a second at 15 kHz and 0.02 at 31 kHz, and HDMI follows where
  MiSTer.ini has `vsync_adjust=1` or `2`. The call returns the rate in force
  ([`docs/09-emulators.md`](docs/09-emulators.md), "Frames, sound, threads").
- Ordered translucency: [`docs/11-ordered-translucency.md`](docs/11-ordered-translucency.md) says what it is for, why it is in the
  driver and how to use it. Window-space triangles with a corner past the guard band are cut at the
  band (they were dropped before 0.5.46), and `GL_ORDER_PARTS_PND` sets how many parts an ordered
  set's cuts may make (0.5.47, default 1024).
- Draws that fill the window in one colour, as SDL2's renderer clears with, are made as clears
  (0.5.45): a fraction of the core's time at large window sizes.
- A long wait for the core costs your program's second CPU less (it polls every 100 us after the
  first 2 ms).
- The profiler (`PND_PROF`) ends cleanly when a program unloads the driver.

## 0.5.44 (2026-11-23)

More of OpenGL, and two extensions for emulators and decompilations that hand the GPU ready-made
screen coordinates and leave the order of translucent polygons to it, as Sega's Dreamcast and
Naomi games do with their PowerVR GPU.

- Driver 0.5.44, core 1.3.0 (`core/Pinedra SDK.rbf`; its analog video lines in the OSD stay
  visible for your port, as before).
- `GL_PND_ordered_translucency`: the driver orders translucent triangles back to front itself, on
  its own thread, and cuts those that reach deep in depth, by 1/w or by keys of your own
  (`GL_ORDER_KEY_ARRAY_PND`). `GL_PND_window_vertices`: x and y in pixels, the depth and 1/w as
  you give them, no matrices or lighting (`GL_WINDOW_VERTICES_PND`, `glWindowOriginPND`). BGRA
  colour arrays (`GL_ARB_vertex_array_bgra`) and a minimum triangle area (`glCullMinAreaPND`).
  [`docs/09-emulators.md`](docs/09-emulators.md) shows how a renderer moves its sorting and vertex conversion there.
- The back buffer kept across a swap when asked (`pnd_gl_preserve`, `PND_PRESERVE`).
- Lines without multisampling by GL's single-sampled rule, so XOR drawing comes out as on a PC.
- Reads of the frame being drawn are exact (`glReadPixels` mid-frame), `glRasterPos`,
  `glWindowPos`, `glPixelZoom`, `glCopyPixels`, and copies from the framebuffer made by the core.
- `glDrawPixels`, `glBitmap`, dashed lines (`glLineStipple`), `glPolygonStipple` and the
  accumulation buffer (`glAccum`).
- Texture uploads while an ordered set is open keep the images the set's triangles were given.
- The guide: which window sizes stay sharp on 1080p and 720p output ([`docs/02-the-gpu.md`](docs/02-the-gpu.md)).
- The tools we use to make games faster: `tools/arm/threads.sh` (every thread's share of a CPU and
  your main thread's time waiting for its core) and `tools/arm/cpuclock`; in [`docs/07-debugging.md`](docs/07-debugging.md)
  how the threads share the two cores, and why `framepace` belongs on the core your program
  needs less (on its core it costs your program time); in [`docs/08-shipping.md`](docs/08-shipping.md) profile-guided
  builds, step by step.

## 0.5.37 (2026-11-21)

The first release for testers.

- Driver 0.5.37, core 1.1.0 (`core/Pinedra SDK.rbf`), SDL2 2.30.9.
- Standalone ports: a port ships its own copy of the core, the driver and the runtime, and needs
  nothing else on the MiSTer ([`docs/08-shipping.md`](docs/08-shipping.md)). `standalone/launcher.sh`, the SDK's daemon,
  starts it, or a daemon of your own does. `standalone/setup.sh` is the player's one-time setup.
- The driver's source in `driver/`, which builds the same `lib/libGL.so.1` and `lib/libGLU.so.1`
  bit for bit. GitHub builds them at every push and checks that (`.github/workflows`).
- The guide (`docs/`), the examples `cube` (SDL2) and `rawgl` (the driver's own calls, paletted
  textures), `make dist` for a standalone port, the tools for the MiSTer and the PC.

For ports: nothing to change, this is the first release.
