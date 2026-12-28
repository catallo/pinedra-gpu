# fpga/own: Pinedra's own framework

What replaces `fpga/sys/`: written from [`doc/FRAMEWORK_INTERFACE.md`](../../doc/FRAMEWORK_INTERFACE.md), Intel's
and the chip makers' documentation and what the device shows (CLAUDE.md in
this folder's root). Nothing here is taken from `fpga/sys/`.

Since release 20261115 (published 2026-11-15) the released cores are built
with this framework. The branch `own-framework` was merged into `main` that
day (commit 8a9fac9), so this file is in main's tree too. The old project
(`fpga/build.sh`, `fpga/files.qip`, `fpga/Pinedra.qsf`, `fpga/sys/`) is still
in the tree, and nothing is released from it. The new one is a project of its
own in this directory (`Pinedra.qsf`, `files.qip`, `Pinedra.sdc`, `build.sh`).
**It has run on the device once** (2026-11-13, with core 0.10.1, seed 5:
`doc/TIMING_LOG.md`, that day's entry, written by the other folder's
session): main finds the core, HDMI locks, the core's scenes and game frames
are bit-exact, nine games run at their old frame rates, sound is read and
keys arrive. **Nobody has looked at its picture yet** (HDMI, the analog
pins, the overlay), nor pressed its buttons: the list at this file's end
still stands for those. Below that, everything is simulation, timing probes
and full compiles: eight seeds of eight meet every clock with core 0.10.1
(six of eight with 0.10.0, `doc/TIMING_LOG.md`, 2026-11-12, both entries).

(Since then: games have been looked at on HDMI and on a VGA CRT fed by
the scaler since 2026-11-13, and since 2026-11-14 the dev card runs
this framework's cores only; the overlay and the LEDs have been seen working;
what a patron's 15 kHz CRT showed is in "Full compiles, the device and a
release" below. Not reported so far: the buttons, direct video.)

**Since that run** (2026-11-14): the output waits for a frame when the core
asks (section 17 of the description; "Waiting for a frame" below), and the
core's PLL is one of Intel's generated blocks like the others
(`ip/core_pll_u.v`: `fpga/rtl/pll/` is no longer in this compile). Section 18
of the description says that this stage ran on a MiSTer the same
day (the other folder's session): the core's refreshes followed a game's
frames, and the plain mode's picture was as before.

**After those runs, and on no device yet** (2026-11-14): the video mode
command (0x20) is answered 1, not 3 (section 18.1; "The answer to the video
mode command" below).

**In simulation and a timing probe only** (2026-11-15): colour for composite
and S-Video screens (section 19; "Colour for composite and S-Video screens"
below): main's command 0x41 and a colour encoder in the analog path of the
core's own video. No full compile has been made with it and no screen has
shown it. (Both followed the same day, the compiles and a patron's composite
screen: "Full compiles, the device and a release" below.)

**In simulation and two timing probes only** (2026-11-15, behind the colour
encoder's round): a framebuffer more than twice as wide as tall has the
picture's ratio of its width to twice its height (section 20; "A framebuffer
of half the lines" below), so that the driver's 640 x 240 for 15 kHz CRTs is
a 4 : 3 picture on HDMI. No full compile has been made with it and no device
has run it. (Both followed the same day: the next paragraph.)

**Full compiles, the device and a release** (2026-11-15, after both rounds):
full compiles on the build server, nine seeds each. With the colour encoder
five of nine met every clock; with the ratio of a framebuffer of half the
lines as well, four of nine (seeds 4, 7, 6 and 3; seed 4 by 0.065 ns). Seed 4
of the latter (`Pinedra.rbf`, md5 `73efb4856f5f7e6718de36c4fc2003ed`, core
0.12.0) and its 24 game cores run on the dev card (games at their
usual frame rates, the HDMI transmitter's check OK) and are the cores of
release 20261115. `Pinedra.qsf` carries seed 4, and the per-game cores are
made here now, by `./build.sh cores` from a finished compile. Seen since, by
a patron on their own CRT with release 20261115 (the player who had reported a
black-and-white picture on a CRT connected by composite): colour on a composite screen, and this framework's 15 kHz
output in general. Not reported seen: S-Video (the report names composite
only), which of NTSC and PAL the patron used (not known), and the shape of a
640 x 240 picture on a real HDMI screen under the rule for half the lines.

**Synthesis only** (2026-11-17): the core's PLL has a third output, 200 MHz
with a rising edge on each of the 100 MHz's, and the top level gives it to
the core's new input `clk_2x` (section 22 of the description; "Twice the
core clock" below). The core uses it only when built with its define
`PND_TEX_DP`, which nothing here sets. No fit has been made with it and no
device has run it.

**In simulation only** (2026-11-21): the menu lines the core hides and the
option bits it sets (section 23 of the description; "Hidden menu lines and
options the core sets" below). Main's 0x2E is answered with the core's mask
(it was 0), and a request of the core's makes the option word's bits 63:0
its own, counted in the answer to 0x29. No timing probe, no full compile
and no device yet.

**In simulation, and one compile that meets timing** (2026-11-24): main's filter tables and
shadow masks on HDMI (section 24 of the description; "Filter tables and
shadow masks" below). 0x2B is answered 0x42, 0x3E 1; the scaler weighs a
picture with main's tables, the HDMI picture has the mask under the menu.
The first round's compiles fit (41,286 of 41,910 ALMs, 553 of 553 memory
blocks, 112 of 112 DSP blocks) but did not meet timing: the core's clock
by -0.80 ns at best, the pixel clock by -0.14 ns at best, in eight finished
compiles ("Filter tables and shadow masks", the compile).
A second round the same day (the overlay's last stage, about 480 ALMs
freed in the framework, pictures smaller across shown with nearest pixels
with a filter too) left no stage failing in every seed, and after main's
core 1.4.0 and section 25 were merged (the core's `vid_retimed` as a new
mode for main) seed 16 of the merged tree meets every clock
(the core's clock +0.021 ns, the
pixel clock +0.130, hold +0.087; "The second round" there). No device has
run it.

**In simulation only** (2026-11-30): "Full screen", the core's `pic_fill`
(section 26 of the description; "Full screen: no aspect ratio reported"
below). While it is 1 main is told no ratio for the picture and the
picture fills the HDMI mode's area; its change is a new mode for main. No
timing probe, no full compile and no device yet.

## What is here

| File | What | Description |
|---|---|---|
| `pinedra_top.sv` | the FPGA's top level: clocks, resets, every block below wired to the core and the pins | 12, 13, 22 |
| `hps_ports.sv` | the HPS as the FPGA sees it, around Intel's generated block (`ip/`) | 13.1 |
| `main_link.sv` | the word bus: OUT through its flip-flops, a strobe a word, the selects, the control transaction's command and word count, IN with the identity word, the answer and the acknowledge, main's reset request | 1 |
| `ctl_system.sv` | the control commands that set the framework: configuration word, HDMI mode and the PLL's writes, LEDs, volume, sizes, the scaler's filter choice and its tables (and their power-up content), main's linear framebuffer, wait for vertical sync, framebuffer info, the colour encoder's settings, the shadow mask, frame counter | 2, 19.1, 24 |
| `ctl_core.sv`, `conf_rom.sv` | the control commands that reach the core: keyboard, mouse, pad 0 and its sticks, the option word both ways (main's writes and the core's requests), the configuration string (one memory block, `cfgstr.mif`), the video measurements, the menu lines the core hides, the fixed answers | 3, 7, 13.4, 13.5, 23 |
| `osd_layer.sv` | main's menu and info boxes over a video signal; one in the HDMI path, one in the analog path. The HDMI one lays the menu over a second picture too, the masked one. Turned by a quarter either way for a screen that stands on its side | 6, 24.5, 31 |
| `mem_guard.sv` | between a memory port and its user: ends a burst that a reset would break off | 13.1 |
| `vid_mode.sv` | the HDMI mode in use, the PLL's writes handed to Intel's PLL Reconfig block, the start at a frame's end | 2.2, 8 |
| `vid_geom.sv` | which framebuffer a frame shows (taken when the front porch before it ends), where and how large (the whole area with free scale or with the core's "Full screen"); and, as a module of its own in that file, `vid_ratio`: the picture's ratio for a framebuffer's size, for the fit and for what main is told | 9.3, 17.3, 20, 26 |
| `vid_fetch.sv` | reads the framebuffer's lines through memory port 0, 2 KB a burst, into five line memories, four lines kept for the taps down the frame, each memory's row offset in its beat given to the scaler | 9.3, 24.4 |
| `vid_scale.sv` | the mode's timing, its front porch longer by whole lines while the core waits for a frame, and the scaler: nearest pixels, main's filter tables (four taps down the frame, then four across), or between two where the picture is smaller | 9.3, 17, 24.4 |
| `vid_mask.sv` | the shadow mask: main's cell in logic memory, where each screen pixel is in it, the three colours dimmed or brightened | 24.5 |
| `vid_meter.sv` | the video measurements for main; the "new mode" from a size's change, the core's `vid_retimed` or a change of its `pic_fill` | 3.1, 13.3, 25, 26 |
| `sync_comp.sv`, `analog_out.sv` | composite sync; the analog pins' stage: which picture, YPbPr, sync polarity | 11 |
| `yc_enc.sv`, `mk_yc_sin.py` | colour for composite and S-Video screens: the encoder between the analog overlay and the path's two outputs (luma, and the colour on a carrier with its burst); the sine's table for its memory block (one, read through both its ports) | 19 |
| `dv_out.sv` | direct video: composite sync on demand, a data enable made for the transmitter; the colour encoder's values as they are | 9.4, 19.3 |
| `snd_ring.sv`, `snd_out.sv` | Linux's sound: the ring read through memory port 2, the SPI messages, rate matching; I2S, S/PDIF, the 1-bit streams | 10 |
| `board_io.sv` | buttons and their debouncing, the I/O expander's I2C, the reset button's order | 12.2 to 12.5 |
| `dc_ram.sv` | a memory block written on one clock and read on another; `lut_ram`, a small memory in logic (MLAB) read without a clock | |
| `ip/` | Intel's blocks, generated for our settings ([`ip/README.md`](ip/README.md)): the HPS's interfaces, the core's PLL (100, 25 and 200 MHz), the HDMI PLL and its reconfiguration, the audio PLL, the clock multiplexer | 8, 13.1, 13.2, 22 |
| `probe_own.sv` | the blocks' Fmax probes ([`doc/TIMING.md`](../../doc/TIMING.md) §5) | |

## Checking it

    make -C sim/own_ctl        # the word bus and both command parts, main played with any timing
    make -C sim/own_osd        # the overlay: every pixel against a reference, 200 x 100 to 1920 x 1080, front porches of any length; then turned both ways
    make -C sim/own_guard      # resets at every point of a write burst and of a read, a strict port
    make -C sim/own_snd        # the ring, the SPI messages, rate matching; I2S and S/PDIF decoded
    make -C sim/own_mode       # the mode change against a model of Intel's PLL Reconfig block
    make -C sim/own_vid        # geometry, reader and scaler: every pixel against a reference, every clock's
                               # de, hs and vs against the mode; waiting for a frame
    make -C sim/own_vid before # with no wait asked: the pins clock for clock as the stage of commit a468af5 had them
                               # (the colours of frames with nearest pixels: a filtered one is section 24's since)
    make -C sim/own_ana        # measurements (with section 25's retimed pulse and section 26's level), composite sync,
                               # direct video, the analog pins
    make -C sim/own_yc         # the colour encoder: the pins read as a TV reads them, the burst, the carrier,
                               # off = the path before it, direct video; and once more with k too large
    make -C sim/own_yc dump    # what the pins carry for two frames of colour bars, a line a video clock
    sim/own_yc/faults.py       # faults put into copies of the sources, one at a time: each bench has to fail
    make -C sim/own_ar         # a framebuffer of half the lines: the picture's stages beside the stages before
                               # the rule and beside a framebuffer of twice the lines; then the whole framework
                               # with main's question about the picture (`vid` and `top` run one of the two);
                               # both with section 26's "Full screen" too
    sim/own_ar/faults.py       # those sections' faults, the same way
    make -C sim/own_flt        # section 24: main's filter tables and the shadow mask, every pixel against a model of
                               # 24.4 and 24.5; with the number 0 and the mask off the pins as before, clock for clock
    sim/own_flt/faults.py      # that section's faults, one at a time: the bench has to fail for each
    make -C sim/own_board      # buttons, an I2C expander, the reset button
    make -C sim/own_top        # the whole framework with stand-ins for Intel's blocks and the core
    make -C sim/own_top lint   # the top level read together with the real core (its files as files.qip here lists them)

    REMOTE_DIR=pinedra-fw tools/probe/fmax_build.sh dut_own_ctl dut_own_osd ...      # timing probes ($PND_BUILD_HOST)
    (on the build box, in ~/pinedra-fw/fpga/own)  ./build.sh asm                      # the core
    (there, from that compile)          ./build.sh cores                              # the games' cores and the compile's archive
    tools/probe/own_sweep.sh 1 2 3 4 5 6 7 8                                          # the core, a seed each

Each bench was also run against faults put into the blocks by hand; what they
did not catch at first is in the benches now.

## Where this differs from what the description says of the old one

Main cannot tell most of these apart from what it knows; they are choices of
this implementation. Those a player can see are marked **(seen)**.

- **The acknowledge comes seven clocks after the clock bit's edge is seen**
  (description: the answer one clock after the strobe), about 110 ns after
  main's write. The answer is on IN one clock before the acknowledge.
- **The reset code counts once two samples running show it**, so that a
  change from code 1 to code 2 cannot look like one by way of 0. Main has to
  keep a code for about 25 ns.
- **The wait for vertical sync (0x30) ends after 84 ms** without a sync.
- **The video mode command (0x20) is answered 1** (the old one: 3; section
  18.1): the output repeats pixels, and it does not do main's own variable
  refresh. Main then sends a mode as it is, with P0's bit 14 clear, also
  when MiSTer.ini switches its variable refresh on ("The answer to the video
  mode command" below).
- **Mouse and keyboard** are given to the core complete, at the toggle. A
  mouse transaction of fewer than three words gives no packet (the old
  framework signals one with the bytes it has; main always sends three).
- **The scaler:** main's filter choice 0 gives nearest pixels (seen), any
  other main's filter tables (0x2A, section 24.4: four framebuffer lines
  down the frame, then four columns across, the tables' places exact),
  where the picture is at least as large as the framebuffer; smaller than
  the source, nearest pixels across and lines weighed from their two
  neighbours down the frame (until 2026-11-24 an upscaled picture's pixel
  was the mean of the source pixels it covered, the scaler's one filter,
  seen, and a smaller one was weighed from two neighbours across too).
  Down the frame a picture may be reduced to a third at most; beyond that
  lines are missing. "Filter tables and shadow masks" below has the rest.
- **Main's linear framebuffer is not shown**, and the core part answers 0 to
  0x2F (section 9.2 allows it; to be confirmed on the device).
- **No audio filter: 0x39 is answered 0** (the old framework 1). Main then
  sends none, shows no menu entry for it and puts the core's volume into the
  volume it sends with 0x26 (section 15, 7). 0x3E is answered 1 since
  2026-11-24 (section 24): the shadow mask is on HDMI (it was 0 before).
- **The overlay (seen):** lit pixels are Pinedra's yellow, the area behind
  them the video at an eighth on dark grey.
- **The frame's values are taken when the front porch ends** (section 17.3,
  which replaces 9.3's "when the address is taken" for this stage): the blank
  level the core gets rises there, where the vertical sync begins, and falls
  with the first active line. The framebuffer's address, size and bytes a
  row, and with them the mode's size and main's settings, are taken 110 to
  120 ns after the rise, all in one clock of the core's: one frame never
  shows two framebuffers.
- **The vertical sync** begins where a line's horizontal sync begins, the
  front porch counted in lines from the last active line's own sync, as the
  video standards count.
- **A mode change that does not end** (the PLL not locking on what main
  sent) resets Intel's block and the PLL after half a second; the next mode
  is taken again.
- **A reset of the core holds its memory port for 16 clocks more** than the
  wish lasts, so that the core's own reset (three flip-flops later) has
  arrived before the port is open again.
- **Sound:** when the ring is fuller the output stays at 48 kHz and the
  frames read faster are laid onto it by interpolating between neighbours;
  at hurry code 0 samples leave unchanged. The read position also jumps to
  the write position when the ring's address or length changes. Messages
  whose numbers cannot be are left alone. The three numbers count with a
  message's 96th bit, whatever follows them (question 1 below).
- **Composite sync** keeps its leading edges a line apart through the
  vertical sync (a gap before each line's sync), not the plain exclusive-or.
- **The analog pins have no registers of their own.** They show the core's
  video on its clock or the HDMI path's picture on the pixel clock, and the
  chip has only one clock multiplexer both PLLs reach, which the HDMI pins
  need for direct video. So each picture has its output stage on its own
  clock and the pins take one of the two; their bits may arrive a
  nanosecond or two apart. The analog pixel clock some boards want is
  chosen the same way.
- **The I/O expander** is set up again when it stops answering, and its
  reset button counts when four reads running show it (a single bad read
  must not reset the HPS).
- **The UART's receive line toward the HPS is held idle (1)**, not at 0 as
  today (a break without end); CTS, DSR and carrier detect at 0 as today.
- **Colour for composite and S-Video screens (seen)** is a sample of the
  carrier every video clock (25 MHz: seven a cycle of NTSC's carrier, 5.6
  of PAL's), with k = 0.75 and bursts of 51 and 55, and with the encoder
  on the analog picture and its syncs leave six video clocks later. Its
  section below has the rest.

## Waiting for a frame (section 17)

The core's `hdmi_wait` holds a frame's front porch, line by line, until the
core lets go; `hdmi_waits` tells it that this output does that (1).

**What the stage does** (`vid_scale.sv`, `vid_geom.sv`, the glue):

- **Where it looks.** At the horizontal sync's first pixel in the front
  porch's last line, which is where this stage begins its vertical sync
  ("the vertical sync" above). The core's level goes through one flip-flop
  in the core's clock (where direct video takes it away) and three in the
  pixel clock; the pixel that leaves the scaler is sixteen clocks behind the
  one it counts, the overlay adds four and the pins' registers three. So
  the level counts as it stood 18 pixel clocks before that pixel leaves the
  scaler, 25 before it is on the HDMI pins, and up to 10 ns more for the
  flip-flop in the core's clock: a wait that has fallen by then ends in this
  line, a later fall a line later.
- **While it waits.** Found 1, the line is followed by one more line of
  front porch (the line's own counting goes on untouched, the line counter
  stands) and the stage looks again at the same pixel of that line. Found 0,
  the vertical sync begins at that pixel, and sync, back porch and picture
  follow as in any frame. The limit counts the mode's own front porch too:
  with 4,095 lines of front porch behind it the frame goes on (4,091 added
  in a mode with four; a mode with 4,095 or more of its own never waits).
- **The blank level and the take.** `hdmi_vbl` rises in the clock in which
  the stage finds 0 (or the limit), 15 pixel clocks before the vertical
  sync's first pixel leaves the scaler, 22 before the pins; it falls 14
  clocks before the picture's first pixel leaves the scaler, as it always
  did. `vid_geom.sv` takes the framebuffer at the twelfth of the core's
  clocks after the rise, 110 to 120 ns after it, with the mode's size and
  main's settings, and has the picture's place less than 2 us after the
  rise. The scaler takes that place a line after it looked, at the same
  pixel (the first line of the sync), and asks for the picture's first
  framebuffer lines 41 clocks later.
- **Too short a sync and back porch.** The reader has the sync and the back
  porch, less one line, for the picture's first lines. Two lines of sync
  and back porch together are what the stage needs for the first lines to
  be asked for in their order, and a line of the mode has to last 1.6 us
  for the place to be worked out in it (the mode of section 17 has lines of
  8.9 us). With a single line of sync and back porch the frame's timing,
  the level and the take are as ever, and the picture's first line may be
  wrong: in simulation it was, in a mode of 160 x 120 with a scaled picture,
  and was not in 1920 x 1080 and the TV's mode with any framebuffer tried,
  a slow memory included. Nothing is done about it, and the framebuffer is
  not taken earlier for it: no mode of main's comes near (section 17.3: 14
  lines at the least).
- **A mode without a front porch.** The stage looks in the last active
  line, and the lines it adds follow that line, blank. After a reset such a
  mode's first frame is black: no front porch has ended before it.
- **Direct video.** The wait is taken away in the glue (`pinedra_top.sv`):
  the pins show the core's own video, and the scaler's frames behind them,
  with the blank level and the frame interrupt, stay the mode's. Main's
  linear framebuffer, the other case section 17.2 names, is not shown by
  this framework at all.
- **Everything else** follows the frame: the overlay takes its settings at
  every vertical sync and counts only active lines, the frame interrupt is
  the vertical sync, the analog pins with the HDMI path's picture
  (`vga_scaler=1`) carry the longer front porch. `vid_mode.sv` starts a
  mode change at HDMI's next vertical sync or after 84 ms, and main's wait
  for a vertical sync (0x30) ends after 84 ms: a wait longer than that (the
  core's longest is 21 ms) would not hold either back.

**What was simulated** (2026-11-14; each point of section 17.4):

- *No wait asked: the mode as before.* `make -C sim/own_vid before` runs
  the stage as it was in commit a468af5 beside the present one in eleven
  modes (the benches', 1280 x 720 and the TV's): 28.7 million clocks from
  the reset's end with the same de, hs and vs, 18.5 million pixels with the
  same colour, the framebuffer changed in the middle of pictures.
  `sim/own_vid` compares every clock's de, hs and vs with the mode counted
  in the bench, in every scene it has.
- *N lines.* The wait held to a chosen pixel of the front porch's last line
  or of the n-th line added: 0, 1, 2, 3, 17, 300 and 2,100 lines (2,060,
  2,049 in other modes; 2,400 in the TV's), the frame longer by exactly
  that from one vertical sync to the next, no line of another length.
- *A fall at any point of a line.* At every pixel of a line of 200: before
  the place the wait ends in that line, behind it a line later, never
  elsewhere; in the two clocks where the level is just changing, either. A
  wait that is over before the stage looks or begins behind it adds
  nothing; one that falls and rises again between two looks goes on.
- *Never falling.* 4,095 lines of front porch, frame after frame, with
  front porches of 3, 1 and 0 lines in the mode.
- *The framebuffer changed while the stage waits:* the frame after the wait
  is of the new one, every pixel. The level rises once a frame and is up
  from the take to the first active line only (checked every clock). For
  99 ns after every rise the blocks are shown another framebuffer than the
  core's, in every frame of the bench: they never take it. A change 35 ns
  after the rise, the latest the core may make, is taken.
- *The overlay:* `sim/own_osd` has front porches of 1 to 60 lines more in
  every scene, of 2,100, 3,000 and 4,091, and the frames after them, every
  pixel against its reference; `sim/own_top` shows the menu on the frame a
  wait lengthened and on the one after.
- *Pixel repetition:* the mode `960,4,22,74,1080,4,5,36` at 119.25 MHz, waits
  of 1 and 2,400 lines, the framebuffer changed in a wait to 1280 x 720 and
  to 1920 x 1080, every pixel compared.
- *The whole framework* (`sim/own_top`, a stand-in for the core): the wait
  reaches the pins as whole lines of 800 clocks, the sync keeps its two
  lines and the picture its distance behind it, the level rises 22 clocks
  before the sync is on the pins and once a frame, the core is told 1; in
  direct video the scaler's frames stay the mode's.

Faults put into copies of the blocks by hand, one at a time, 28 of them;
each makes a bench fail, and the blocks as they are pass all three:

| The fault | Fails |
|---|---|
| the line in which the wait falls cut short there; the frame never going on after such a fall | `own_vid`, `own_top` |
| the vertical sync beginning where the stage first looks, whatever it finds; beginning a line late after a wait | `own_vid`, `own_top` |
| the blank level up for the whole blank, as before, so that the framebuffer is taken at its start; the level raised at the first look, so that it is taken before the wait and not after it | `own_vid`, `own_top` |
| the framebuffer taken 80 to 90 ns after the level's rise; 90 to 100 ns | `own_vid` |
| the level rising at every look of a wait; a line after the front porch's end | `own_vid`, `own_top` |
| the level staying up into the first active line | `own_vid` |
| no limit; the limit at 4,094 lines; counting the added lines only; the count not begun anew with a frame; the limit ending the wait without the take | `own_vid` |
| the stage looking at the line's first pixel; twenty clocks later than it says | `own_vid` |
| the lines added behind a picture without a front porch not blank | `own_vid` |
| the frame's values taken half a line into the blank, as before, ahead of the framebuffer | `own_vid` |
| one line added at most; the front porch a line shorter than the mode's when the wait is up early | `own_vid`, `own_top` |
| the wait obeyed in direct video; obeyed only there; not passed on to the stage; the core told that the output does not wait | `own_top` |
| with no wait asked: the vertical sync a line late in every frame; the picture's place taken before it is worked out | `own_vid before` |

Two things the benches did not have at first and have now: `own_vid` ends a
run whose front porch never ends or that has counted 20,000 errors (a fault
of that kind ran for hours), and `own_top` measures the vertical sync's
length, the picture's distance behind it and the level's lead at the pins
(it took a moving sync and an early take for good frames while it measured
only from one sync to the next).

**The compile** (2026-11-14, seed 5, the core as it stood that day:
its version 11 with the wait's register, the string v0.11.0): 36,202 ALMs
(86 %; 35,931 before, 35,923 with the new PLL block alone), 480 memory
blocks, 87 DSP blocks, every clock met: the core's by 0.584 ns, the pixel
clock's by 0.546 ns of what is asked for 165 MHz, the HPS's by 1.428 ns,
the worst hold 0.078 ns. The clocks and their constraints are the ones of
the compile before, name for name. When this was written its core file had
been loaded nowhere.

**On a device** this folder's session has seen none of it. Section 18 of the
description has the first runs (2026-11-14, the other folder's session):
the core's refreshes followed a game's frames, 78 a second for 78 new
frames, each shown once, and the plain mode's picture was as before; with
MiSTer.ini's variable refresh on the TV showed nothing, which is why the
video mode command is answered 1 now (below). Of these it says nothing:
the picture on a TV with variable refresh while the stage waits (section
17's own trial lengthened the front porch through main, not through this
stage); the analog pins with `vga_scaler=1` while the stage waits; direct
video with the ability on.

## The answer to the video mode command (section 18.1)

The command word of 0x20 is answered **1** (`ctl_system.sv`; 3 until
2026-11-14, as section 2 has it of the old framework). Bit 0 tells main
that the output repeats pixels: main then takes modes wider than 2,048
pixels and halves them. Bit 1 would tell it that the output does main's own
variable refresh, and this one does not: with the bit set and MiSTer.ini's
variable refresh on (`vrr_mode`), main lengthens the front porch itself
until the frame lasts as long as the lowest rate's, sets P0's bit 14 and
expects the output to end that porch early, at the core's vertical sync.
This stage plays a front porch in full and waits only when the core asks
(`hdmi_wait`), so every frame came at the lowest rate, and the TV showed
nothing (section 18.1, from the device). Answered 1, main sends the mode as
it is and leaves the bit clear. P0's bit 14 stays ignored: `ctl_system.sv`
keeps it (`vm_vrr`) and the top level connects it to nothing.

**What was simulated** (2026-11-14): `sim/own_ctl` reads the answer as main
does, before each of eight modes with P0's bit 14 off and on in turn and
once more with a high byte on the command word, twelve seeds;
`sim/own_top` reads it through the whole framework before its mode. Faults
put into copies of `ctl_system.sv`, one at a time:

| The fault | Fails |
|---|---|
| the answer 3, as before | `own_ctl`, `own_top` |
| the answer 0 | `own_ctl`, `own_top` |
| the answer 1 with bit 14 of the mode before in bit 1 | `own_ctl` |

(`own_top` sends one mode, without the bit: the third is not its to find.)

**The compile** (2026-11-14, seed 5, the sources of the compile above
but for this answer): 36,167 ALMs (86 %; 36,202 before), 480 memory blocks,
87 DSP blocks, every clock met, the core's more narrowly than before: by
0.059 ns (0.584 with the same seed before this change), the pixel clock's
by 0.341 ns of what is asked for 165 MHz, the HPS's by 1.435 ns, the worst
hold 0.036 ns (the core's clock; 0.078 before). No other seed was tried.
Its core file was loaded nowhere.

**Not seen on a device:** see this file's end.

## Colour for composite and S-Video screens (section 19)

With `vga_mode=svideo` or `cvbs` in MiSTer.ini main sends command 0x41, and
the analog path of the core's own video puts the colour on a carrier: the
luma on the green pins and the colour signal about 128 on the red ones, or
the mean of the two on green (`yc_enc.sv`; the command in `ctl_system.sv`,
the wiring in `pinedra_top.sv`, direct video in `dv_out.sv`). Nobody here
has such a screen: all of it is simulation and one timing probe. (Since then
a patron's CRT has shown colour on composite: "Full compiles, the device and
a release" at this file's head.)

**The design**

- **Where it is, and on which clock.** Between the analog overlay and the
  path's two outputs (`analog_out.sv` for the pins, `dv_out.sv` for direct
  video), so that both carry the same values. Section 19.7 takes the
  encoder to be in the 100 MHz clock's domain; this framework's analog path
  is on the PLL's 25 MHz clock (`clk_vid`), and the encoder is there too:
  a sample every video clock, the phase on by the whole increment each
  (19.3 allows either). A step of it has 40 ns. Of the 100 MHz clock are
  only the command's registers.
- **The carrier.** A phase of 40 bits that goes on by the increment with
  every video clock, always: with the encoder off, through every sync, in
  any mode. Its top twelve bits are one of 4,096 steps of a cycle. The sine
  is a quarter wave of 1,024 words of 10 bits, word i = round(1023 sin((i +
  1/2) pi / 2048)), in two memory blocks, one read for the sine and one for
  the cosine (the phase's top two bits say which way through the table and
  give the signs). `mk_yc_sin.py` makes the table: `build.sh` writes
  `yc_sin.mif` with it before a compile and fails a compile whose report
  does not show that file read (without it the picture would have no colour
  and nothing else would say so); the benches read the same words as
  `yc_sin.hex` and compare each with the formula. Whoever puts another
  configuration string into a finished compile (`quartus_cdb --update_mif`,
  a core a game) has to leave `yc_sin.mif` where it is, beside
  `cfgstr.mif`: that step reads every memory's file again.
- **The products.** Four DSP blocks, each the sum of two products: Y - G =
  0.299 (R - G) + 0.114 (B - G); k U and k V from the same two differences
  (so a grey has no colour signal at all, to the bit); and the colour
  signal k U sin + k V cos. The constants have 16 bits behind the point.
- **k and the bursts** are the three parameters of `yc_enc`: `K` = 768 (k
  in 1024ths: **0.75**), `BURST_N` = **51**, `BURST_P` = **55**. Everything
  else follows from them (k is in the constants U and V are made with and
  in the bursts'). K = 807 (0.788) is the most that fits about 128; the
  sums hold up to 835.
- **The burst** goes through the same two products as the picture, as a
  colour of its own: U = -51, V = 0 for NTSC (the carrier turned round);
  U = -55 / sqrt 2, V = +55 / sqrt 2 for PAL. PAL's line sign is the
  cosine's sign, turned round with the first clock of every horizontal
  sync, for picture and burst alike: that swings the burst between 135 and
  225 degrees, and goes on through the vertical sync and from field to
  field. The burst is there from START to END video clocks after the
  horizontal sync's end, both counted, the first clock after the sync
  being 0; never where data enable is high; in every line, those of the
  vertical sync too (19.4 allows either).
- **Six clocks**, a step each: (1) the colours, black wherever data enable
  is low, the count of clocks since the sync's end, the line's sign; (2)
  R - G and B - G; (3) the three sums of products; (4) Y, and k U and k V
  of the picture or of the burst, sine and cosine with their signs; (5)
  the colour signal; (6) rounded to the nearest, 128 added, kept within 0
  to 255, composite's mean. The pins' stage adds its seven: **thirteen
  video clocks (520 ns) from the overlay to the analog pins with the
  encoder on, seven as before with it off.** Syncs and data enable wait
  the six clocks with the colours (in the encoder), so that all behind it
  is in step by itself: composite sync, the pins' data enable, direct
  video's made-up data enable.
- **Off, the stage is not there**: its outputs are its inputs with no clock
  between. That costs one choice between two values (a logic cell) in
  front of the first registers of `analog_out.sv` and `dv_out.sv`, in paths
  of the 25 MHz clock; `analog_out.sv` itself is unchanged. The encoder is
  on only while the analog pins show the core's own video (`yc_on` in the
  top level: P0 bit 0 and neither configuration bit 2 nor 12), and YPbPr
  gives way to it (`ypbpr_a`): both are registers of the 100 MHz clock like
  the two beside them.
- **Composite** is the mean of the two S-Video signals before either is
  rounded: blank and black 64, white 192, red and blue at 0.
- **Direct video** (`dv_out.sv`, input `enc`): the encoder's values go
  through as they are, a new one every video clock whatever a pixel lasts
  and through the blank (the burst is there), and as long after they came
  as the syncs: a pixel, which is one clock or two. Syncs and data enable
  are 9.4's. On the HDMI pins the values are two more registers behind, as
  ever. With the encoder off the stage is what it was.
- **The command** (`ctl_system.sv`): each word is taken as it comes into
  61 registers (P0's three bits, 40 of the increment, 17 of the burst's
  place, P6's bit 0); P0 = 0 alone leaves the rest; the unused bits are nothing.
  A reset of the link (the PLL not locked) clears P0. The values go into
  the video clock through one register each in `yc_enc.sv`, from register
  to register with nothing between, as timed paths between the PLL's two
  clocks (the configuration word's bits cross the same way).
- **The measurements' W19 and W20** answered 0 before this round
  (`ctl_core.sv` answers 0 to every word after W18) and still do; nothing
  was changed for it, and the benches hold it now.
- **No smoothing of U and V.** None is built (19.7: not required). Its
  place would be between steps 3 and 4, with Y waiting as long.

**What was simulated** (2026-11-15), by section 19.6's points. `sim/own_yc`
has the encoder with both outputs behind it, wired as the top level wires
them, a video signal as the scanout makes it (colours that are not black
outside the picture included), and a TV in floating point: a carrier of
its own (increment x video clocks / 2^40), every line's burst as a sine
and a cosine part of it (least squares), the carrier's phase and PAL's
sign from this burst and the one before, the colour gain from the bursts'
height; then every sample of the line against the section's formulas, and
every patch of one colour (80 pixels) decoded to R, G, B. Two seeds (the
carrier's phase at the start and every register not reset differ).

- *The decoder* (19.6's first paragraph): 21 runs a seed, of two or four
  fields each: NTSC at 480i and 240p, PAL at 576i and 288p, PAL at 60 Hz
  and PAL-M at 480i, each as S-Video and as composite, with separate and
  with composite sync; the picture's position at both ends; 480p. The
  picture has bars at 100 % and 75 %, a grey stair, red, green, blue, cyan,
  magenta and yellow on black and on white, and the limits' patterns. In
  all, with the runs of the next point: 399,542 patches came back within
  2.6 of 255 (1.0 %; S-Video within 1.1), and 95.2 million samples were
  within 1.0 of 255 of the formulas (the bench's limits: 2 % and 1.5), the
  blank levels, blue and composite's red exact, the mean distance under
  0.005.
- *1, the carrier:* the phase register goes on by exactly the increment in
  every one of 134 million clocks a seed, whatever else happens. At the
  pins, over two frames for each of 19.2's three increments and five
  others, the phase found from the bursts drifts by less than 0.02 degrees
  and the lines' phases lie within 0.4 degrees of each other (in the
  decoder's runs within 0.5 as S-Video and within 1.4 as composite, where
  the burst has half the height: that is what one line's burst measures).
  Through one run of 3,275 lines the phase stays within 0.4 degrees while
  P0 goes from S-Video to composite, to PAL's rules and back, the encoder
  off for 31 ms and on again, and the mode from 480i to 240p, 576i, 288p
  and 480i.
- *2, the burst:* first seen 25 (PAL: 20) clocks after the sync's end and
  last seen at 87 (70) in every run, in both fields; its height 0.744 to
  0.757 times 51 or 55 by single lines (k = 0.75), half that as composite;
  NTSC's bursts within a degree of each other, PAL's 45 degrees to either
  side of the mean of two (within 1.5). With the sync at the far end (the
  position 32 pixels later) NTSC's burst is last seen at 79, the clock
  before the picture (83 at 240p), and the picture's first samples are the
  picture's. At 480p it is cut at 44.
- *3, PAL's line sign:* the other sign on every line of four fields at
  576i (1,534 lines running, the vertical syncs among them) and in every
  other PAL run, the picture decoded with the sign its line's burst shows.
- *4, off:* 28.7 million clocks a seed with every analog pin (colours,
  both syncs, data enable, composite sync) and direct video's stage equal
  to `analog_out.sv` and `dv_out.sv` of commit 89175a2 (taken from the
  repository's history, with `sync_comp.sv`): RGB and YPbPr, separate and
  composite sync, in five modes, with P0's other bits set, and after the
  encoder was on and went off again. In `sim/own_top` the same two stages
  stand beside the whole framework: 1.66 million clocks equal before main
  has said anything, after its short form, with P0 = 5 while the scaler's
  picture is on the analog pins, and after on and off; the pins with the
  scaler's picture are the old stage's for 9 million pixel clocks (as RGB,
  and as YPbPr with composite sync), and the HDMI pins in direct video the
  old stage's two registers on.
- *5, the command* (`sim/own_ctl`, twelve seeds): 19.2's three rows as
  S-Video and as composite arrive whole; any seven to nine words give P0's
  three bits, the increment from P1, P2 and P3's low byte, the place from
  P4 and P5's bit 0, the carrier's bit from P6's bit 0, whatever the other
  bits hold; P0 alone keeps
  the rest; the command with a high byte is taken by its low byte; W19, W20
  and W21 answer 0. `sim/own_top` sends the command through the whole
  framework and reads W19 and W20 there.
- *6, direct video:* 10.7 million clocks a seed with the values the analog
  pins carry, as far behind their own sync, and hs, vs and de the old
  stage's six clocks later (480i, 576i and 480p; S-Video and composite;
  both syncs). In `sim/own_top` the HDMI pins carry the analog pins' values
  for a frame of 240 lines at 15 kHz.
- *7, limits:* the test picture's last lines have full red, cyan, yellow
  and blue as blocks next to each other, in turn from pixel to pixel, in
  pairs, and as single-pixel stripes on black and on white: every sample
  is within the formulas' 1.0, none wraps. A second build of the bench
  with k = 830/1024, more than fits: 19,056 (NTSC) and 23,069 (PAL)
  samples that the formulas put beyond 0 or 255 are at 0 or 255; composite
  has none.
- *The whole framework* (`sim/own_top`, the core's stand-in giving 240
  lines at 15 kHz): with 19.2's numbers sent by 0x41 every line has its
  burst from 25 to 87 (20 to 70), of height 38.1 to 38.3 (NTSC), 19.1 to
  19.3 (composite) and 41.1 to 41.4 (PAL), two lines' bursts the same
  carrier (PAL: a quarter cycle apart); green is Y of the pixel thirteen
  clocks before; blue is 0, and composite's red; with YPbPr set as well the
  pins are the encoder's.
- *The dump* (19.6's last paragraph): `make -C sim/own_yc dump` writes
  four files to `$PND_WORK/tmp/yc_dump/`
  (`480i_ntsc_svideo.txt`, `480i_ntsc_cvbs.txt`, `576i_pal_svideo.txt`,
  `576i_pal_cvbs.txt`): six lines beginning with `#` (the first says that
  a line is a video clock; the others the columns, the mode, command
  0x41's values, k and the bursts, the picture, the number of lines), then
  one line a video clock (40 ns) for two whole frames from the first
  field's first picture clock on: `red green blue hsync vsync de` in
  decimal, the colours' eight bits (the pins carry the top six), the two
  sync pins as they are (low during a sync, separate syncs), the analog
  data enable. The picture is the eight bars at 100 %, 80 pixels each,
  on every active line. `sim/own_yc/dump_check.py` reads the files with
  another decoder (numpy's least squares): every bar within 2.8 of 255.

**Faults** put into copies of the sources, one at a time (19.6, point 8):
`sim/own_yc/faults.py` holds them as pieces of text to replace, builds the
bench named for each against the copy and wants its FAIL. 61 of them, each
caught, on the sources as they are (2026-11-15), on which the benches
pass. "By the pins alone" is the bench with `+pins`, which leaves the
phase register unread.

| The fault | Fails |
|---|---|
| V with the wrong sign | `own_yc` |
| NTSC's burst a quarter cycle off (on the V axis) | `own_yc` |
| PAL's sign changing every second line | `own_yc` |
| the carrier's phase set back at every horizontal sync | `own_yc` |
| the carrier's phase set back at every vertical sync | `own_yc` |
| k for the burst but not for the picture's colour | `own_yc` |
| red and green swapped (S-Video) | `own_yc` |
| NTSC's burst the carrier itself, not turned round | `own_yc` |
| PAL's burst swinging against the line's sign | `own_yc` |
| PAL's burst with NTSC's height | `own_yc` |
| PAL's sign set back at the vertical sync | `own_yc` |
| the burst a clock early (the count from 1) | `own_yc` |
| the burst not cut at the picture | `own_yc` |
| the burst without its end | `own_yc` |
| the burst's first clock taken from the low bits of its place | `own_yc` |
| the increment's low byte left out | `own_yc` |
| the carrier standing while the encoder is off | `own_yc` |
| sine and cosine swapped | `own_yc` |
| the cosine running the wrong way down the table | `own_yc` |
| the sine's sign a clock early | `own_yc` |
| the horizontal sync a clock ahead of the colours | `own_yc` |
| the data enable not waiting with the colours | `own_yc` |
| the luma a clock behind the colour | `own_yc` |
| colours outside the picture not taken for black | `own_yc` |
| composite not halved | `own_yc` |
| composite without the rounding's half | `own_yc` |
| S-Video's colour signal without the rounding's half | `own_yc` |
| S-Video's luma without the rounding's half | `own_yc` |
| composite's red not still | `own_yc` |
| off: the vertical sync still through the encoder's six clocks | `own_yc` |
| off: the colours black outside the picture | `own_yc` |
| on with composite's bit alone (P0 bit 0 clear) | `own_yc` |
| the strongest colours wrapping where k does not fit | `own_yc`, k too large |
| the sine's table without its half step | `own_yc` |
| the carrier's phase set back at every horizontal sync, by the pins alone | `own_yc` by the pins alone |
| the carrier's phase set back at every vertical sync, by the pins alone | `own_yc` by the pins alone |
| the carrier standing while the encoder is off, by the pins alone | `own_yc` by the pins alone |
| the sum of the two products without its sign | `own_yc` |
| off: direct video's colours through the encoder's register | `own_yc` |
| direct video with the encoder on: black where data enable is low | `own_yc` |
| direct video with the encoder on: a sample a pixel | `own_yc` |
| direct video with the encoder on: the colours a clock ahead of the syncs at 15 kHz | `own_yc` |
| 0x41: the increment's top byte from P3's high byte | `own_ctl` |
| 0x41: the increment's two low words the other way round | `own_ctl` |
| 0x41: P0 = 0 clearing the increment | `own_ctl` |
| 0x41: the burst's top bit from P6 | `own_ctl` |
| 0x41: the burst's place only with all of P4 and P5 (P5's high bits not ignored) | `own_ctl` |
| 0x41: P0's bit 3 taken for the encoder's switch | `own_ctl` |
| 0x41: the encoder on after a reset of the link | `own_ctl` |
| 0x41 taken by the whole command word (a high byte: not this command) | `own_ctl` |
| the measurements' W19 and W20 answering the field's time | `own_ctl` |
| the measurements' W19 and W20 answering the field's time (the whole framework) | `own_top` |
| the encoder on while the analog pins show the scaler's picture | `own_top` |
| YPbPr not giving way to the encoder | `own_top` |
| composite's and PAL's bits crossed | `own_top` |
| the increment's top byte not connected | `own_top` |
| the burst's place a bit off | `own_top` |
| direct video not told of the encoder | `own_top` |
| direct video taken ahead of the encoder | `own_top` |
| the analog pins' syncs taken ahead of the encoder | `own_top` |
| the encoder ahead of the overlay (the core's video as it comes) | `own_top` |

What the benches did not have at first and have now: the mean distance of
the pins from the formulas (a sum that only drops its rounding's half
stays within the single samples' limit), the phase judged with the
register unread, and the picture decoded with the carrier followed over
eight lines as a TV's oscillator follows it (by two lines alone composite
came back within 3.0 of 255 instead of 2.6; the limit is 5.1).

**The timing probe** (2026-11-15, Quartus 17.0, each block alone,
`dut_own_yc`, `dut_own_ctl`, `dut_own_misc` of `probe_own.sv`): the
encoder is **136 ALMs, 356 registers, 2 memory blocks (20,480 bits) and 4
DSP blocks** (each a sum of two products, as written), and would run at
183 MHz where its clock has 25 (the longest step: the colour signal's
rounding and limits, 4.9 ns). `yc_sin.mif` is found and read. The command
parts with 0x41's 60 registers: 702 ALMs, 1,642 registers, 178 MHz (714
and 1,581 in the round before: within what a fit varies). Direct video
with the measurements and the board's block: 457 ALMs (447). Analysis and
synthesis of the whole project (`./build.sh syn` in a copy of the tree on
a build box, the core as it stands in this folder): passes, 91 DSP blocks (87 and
the encoder's 4), the encoder in it 337 registers and 20,480 memory bits,
`yc_sin.mif` found beside `cfgstr.mif`. **No full
compile has been made** (the other folder's session makes them): what the
encoder's settings cost as 60 paths from the 100 MHz clock's registers to
the 25 MHz clock's (its switch, two of P0's bits, the increment's 40 and
the burst's 17), across the chip, only that will show. `doc/TIMING_LOG.md`
has the probes' table. (Made since: "Full compiles, the device and a release"
at this file's head.)

**Not shown, and open**

- No screen has shown any of it. k, the bursts' heights, whether a TV
  locks to bursts cut from a carrier of 7 (NTSC) or 5.6 (PAL) samples a
  cycle, what it makes of the core's line lengths: all for the player's TV.
  (Since then a patron's CRT has shown colour on composite: "Full compiles,
  the device and a release" at this file's head.)
- With direct video the transmitter sends data only where its data enable
  is high. 9.4's made-up data enable is high from four pixels after the
  horizontal sync, so the bursts get through; in the lines about the
  vertical sync, where it is low, they do not (the standards have none
  there either). Not tried on a DAC.
- 31 kHz: the encoder runs there as anywhere (the burst cut where the
  picture begins, 45 clocks after the sync); a TV would make nothing of it.
- The benches' TV is a fit of sine and cosine, not a TV's filters: what a
  real chroma filter makes of colour that changes from pixel to pixel, and
  of luma detail near the carrier on composite, they do not say.

## The colour carrier for a board with its own encoder (section 32)

With `vga_mode=subcarrier` main leaves our encoder off and sets command 0x41's P6: the carrier
itself, the top bit of `yc_enc.sv`'s phase, then goes out on the vertical sync pin, which composite
sync leaves high (`sc_out` in `pinedra_top.sv`; the bit in `ctl_system.sv`). The conditions are the
description's 32.2.

`sim/own_ctl` holds the command's bit, `sim/own_top` the pin: the edges in a field against the
increment for NTSC, PAL and PAL-M, every other analog output against the path as it was before the
encoder, and the vertical sync pin too when one of the conditions does not hold. The faults for both
are the last ten of `sim/own_yc/faults.py`.

**The compiles** (2026-12-27, this tree with main's level 11 of the ES2 profile, Quartus 17.0): the ES2
core at 125 MHz does not fit with seed 2, main's seed until now; seeds 4 and 6 fit and meet every clock
(+0.062 and +0.053 ns, 41,050 and 41,091 of 41,910 ALMs). `Pinedra.qsf` carries seed 4. The GL core
(37,705 ALMs) meets every clock with seed 3 (+0.070 ns, the hold of the core's clock at -40 C) and with
none of 4, 9, 12, 13 and 8203 (-0.250 to -9.945 ns); seed 2 does not fit: a GL core of this tree is
compiled with seed 3 set by hand, as the file has one seed line for both. The seed-4 ES2 core ran the ES2
driver's device test on a MiSTer (62 scenes, the same checksums as core 1.1.0), the seed-3 GL core the
driver's texture test and the SDL tests there (31 of 31 accelerated, 7.43 ms a frame of 200 sprites,
7.45 with core 1.7.0). The carrier on the pin itself has been on no board yet.

## A framebuffer of half the lines (section 20)

The driver's 640 x 240 for 15 kHz CRTs holds a picture of 640 x 480, every
line standing for two. A framebuffer more than twice as wide as tall
(`w > 2 * h`) now has the picture's ratio `w : 2 * h` in the two places
that take the ratio: what main is told of the picture (command 0x40) and
the fit of the picture into the HDMI screen (`vid_ratio` and `vid_geom` in
`vid_geom.sv`; the top level's registers in front of `ctl_system.sv`).
Nothing else is changed. All of it is simulation and timing probes of the
two blocks.

**The design**

- **The rule is one small module**, `vid_ratio`, at the end of
  `vid_geom.sv` (no list of files changes for it). For a framebuffer of
  w x h it gives the height `ay` of the ratio `w : ay`: h, or twice h when
  w > 2 * h. A comparison of 13 bits and a choice of two values, without a
  clock. The ratio's width is the framebuffer's either way and is not the
  module's to give. Each of the two places takes `ay` from it into a
  register.
- **The fit** (`vid_geom.sv`, the 100 MHz clock). The frame's set is taken
  as before, all in one clock. In the clock after it, in which the stage
  only waited for its first product (`G_A`), the ratio's height of the set
  just taken goes into a register of its own, `ry`; the fit's two divisions
  (the width ah * w / ay, the height aw * ay / w) and its second product
  take `ry` where they took the framebuffer's height. The place is worked
  out in as many clocks as before. The framebuffer's own height `f_h` is
  still what the reader gets, what the steps down the frame are made of
  and what chooses their kind.
- **Main's answer** (`pinedra_top.sv`, the 100 MHz clock), two registers on
  the way: the core's width and height are copied as they come (`q_w`,
  `q_h`), and from the copies the size and the ratio's height are taken
  together (`i_w`, `i_h`, `i_ay`). `ctl_system.sv` is unchanged and gets
  P0 = P3 = `i_w`, P1 = `i_ay`, P4 = `i_h`: main reads a ratio and a size
  of one clock (its checksum is never made of a new size and an old
  ratio), two clocks after the core's registers changed, where it was
  none. The address and the bytes a row reach it as before. The "new mode"
  toggle is `vid_meter.sv`'s, which is untouched.
- **What it adds to which paths**, all of the 100 MHz clock. In
  `vid_geom.sv`: a new path from the taken width and height through the
  comparison and the choice to `ry` (4.5 to 4.9 ns in the probes), and `ry`
  in the place of the taken height in front of the divider's divisor and
  the multiplier's factor (3.0 to 3.3 ns; the divisor now chooses between
  five sources, not four: the height itself is still one, for the steps
  down). The take itself is as it was. In the top level: from the core's
  registers to `q_w` and `q_h` with nothing between; a new path from those
  through the comparison and the choice to `i_ay` (4.2 to 4.4 ns); and
  `i_w`, `i_h`, `i_ay` in the place of the core's own registers in front of
  `ctl_system.sv`'s answer (2.5 to 3.8 ns) and its checksum. The checksum
  had no logic before (with the ratio the size itself, its terms
  cancelled); now it is the exclusive-or of the height's and the ratio's
  height's bits. No path that begins at a register of the core's has logic
  it did not have, and of the paths from main's words only the answer's
  choice has changed: one value more to choose from.
- **72 registers and two comparators**: 12 and one in `vid_geom.sv`, 60
  and one in the top level (24 of the 60 are the plain copies;
  `vid_meter.sv` keeps the same two values a clock behind the core for its
  toggle, and Quartus may make one of the two pairs).

**What was simulated** (2026-11-15), by section 20.2's points. `sim/own_ar`
has two benches. `tb_own_ar.sv` runs the picture's three stages three times
side by side, on the same clocks and with the same mode and settings: with
`vid_geom.sv` as it stood before the rule (`was`: from the repository's
history, commit 89175a2, whose `vid_geom.sv`, `vid_fetch.sv` and
`vid_scale.sv` are what the working folder had when the rule was written);
as they are (`now`); and as they are with a framebuffer of twice the lines
that holds every line of the first twice (`two`). A scene is a framebuffer
and main's settings, set in a front porch, and the whole frame behind it:
57 frames in three modes. The memory holds no black pixel, so what is not
black on the pins is the picture. `tb_own_ar_top.sv` is the whole framework
with `sim/own_top`'s stand-ins for Intel's blocks and a core's stand-in
whose framebuffer the bench sets, and main asking as main asks.

- *Main's answers* (the whole framework, 21 askings). For 640 x 480, then
  640 x 240, then 640 x 480 again, main reads 640 : 480 each time, the
  size 640 x 480, 640 x 240, 640 x 480 and the checksum 0x56, 0x47, 0x56.
  For 640 x 288, 640 x 319, 640 x 320, 641 x 320, 2048 x 1024, 1280 x 720
  and 1920 x 1080: 640 : 576, 640 : 638, 640 : 320, 641 : 640,
  2048 : 1024, 1280 : 720, 1920 : 1080. Always the "size in pixels" bits
  0, P3 and P4 the framebuffer's real size, P2, the address and the bytes
  a row as ever, the checksum section 2.5's. The "new mode" toggle goes
  once with every change of the size and never without one.
- *The picture's place and size on the HDMI pins* (the stages; the lit
  pixels counted and their bounds, against section 9.3's fit with the
  rule's ratio worked out in the bench, and against the section's table
  where it has the row):

  | Framebuffer | on 1920 x 1080 | on 1280 x 720 | on 960 x 1080, every pixel twice |
  |---|---|---|---|
  | 640 x 240 | 1440 x 1080 at (240, 0) | 960 x 720 at (160, 0) | 720 x 1080 at (120, 0) |
  | 640 x 288 | 1200 x 1080 at (360, 0) | 800 x 720 at (240, 0) | 600 x 1080 at (180, 0) |
  | 640 x 319 | 1083 x 1080 at (418, 0) | 722 x 720 at (279, 0) | 541 x 1080 at (209, 0) |
  | 640 x 320 | 1920 x 960 at (0, 60) | 1280 x 640 at (0, 40) | 960 x 960 at (0, 60) |
  | 641 x 320 (not in the table) | 1081 x 1080 at (419, 0) | 721 x 720 at (279, 0) | 540 x 1080 at (210, 0) |
  | 2048 x 1024 | 1920 x 960 at (0, 60) | 1280 x 640 at (0, 40) | 960 x 960 at (0, 60) |
  | 640 x 480 | 1440 x 1080 at (240, 0) | 960 x 720 at (160, 0) | 720 x 1080 at (120, 0) |
  | 1280 x 720, 1920 x 1080 | the screen | the screen | the screen |

  640 x 240, 640 x 480 and 640 x 240 again follow each other in every
  mode, a frame each. With main's sizes smaller than the mode: 640 x 240
  into 1600 x 900 is 1200 x 900 at (360, 90), into 800 x 900 it is 800 x
  600 at (560, 240), 640 x 288 into 1600 x 900 is 1000 x 900; into 1000 x
  600 of 1280 x 720, 800 x 600; into 800 x 900 of the mode with pixel
  repetition, 600 x 900. With "free scale" 640 x 240 fills the area (1600
  x 900, the whole screen, 1000 x 600, 800 x 900), and those frames are,
  clock for clock, the frames of the stages before the rule. In the whole
  framework, in main's mode of 640 x 480: 640 x 240 fills the screen (640
  x 240 in its middle before the rule), 640 x 288 is 533 x 480 at (53, 0),
  640 x 319 is 481 x 480 at (79, 0), 640 x 320 is 640 x 320 at (0, 80),
  641 x 320 is 480 x 480 at (80, 0); each is also the fit of the ratio
  main had read a moment before.
- *The picture itself, nearest pixels:* in 24 frames (21.4 million picture
  pixels) `now` shows in every clock the colour `two` shows: 640 x 240
  against 640 x 480 with every line twice, 640 x 288 against 640 x 576,
  640 x 319 against 640 x 638, 641 x 320 against 641 x 640, in the three
  modes, with main's sizes and with free scale.
- *The picture itself, filtered:* the memory then holds lines of one colour
  each that say which line they are (three ramps of 32 a line over eight
  lines, each falling back elsewhere), and every picture line's place in
  the framebuffer is read from its colour on the pins. 640 x 240 in the
  1080 lines of its picture: from line 0 to line 239.00, never back, no
  step of more than a line, every line of the framebuffer the nearest of 4
  or 5 picture lines; 640 x 480 in the same picture: to line 479.00, each
  the nearest of 2 or 3. In 720 lines: 3 each against 1 or 2; with pixel
  repetition 4 or 5 again; 640 x 288 in 1080 lines 3 or 4, to line 287.00.
  Smaller than the framebuffer (main's height of 200: 266 x 200, between
  two lines): 238.81 lines in 200 steps, every line in some picture line.
  Across, every one of those lines is one colour on the pins. (Where the
  picture is no smaller than the framebuffer, the filtered frames were
  also `two`'s in every clock: printed, not asked for.)
- *The analog pins with the HDMI path's picture* (the whole framework,
  configuration bit 2): for 640 x 240 and 640 x 288 the pins carry the
  HDMI pins' values of four pixel clocks before through two whole frames
  (840,298 clocks: colours, both syncs, the data enable), and the picture
  is where the analog data enable says the same place is: 640 x 480 at
  (0, 0), 533 x 480 at (53, 0).
- *No more than twice as wide as tall: as it was.* 32 frames, 56.6 million
  clocks with the same de, hs, vs and colour from `was` and `now`: 640 x
  480, 640 x 320, 2048 x 1024, 1280 x 720 and 1920 x 1080 with nearest
  pixels in the three modes; filtered 640 x 480, 1280 x 720, 800 x 600,
  640 x 320, 161 x 97, 320 x 240 into main's 1000 x 700, and 1920 x 1080
  and 1024 x 768 reduced; and the frames with free scale. For each of
  those frames `vid_geom.sv` has the frame's set and the picture's place
  ready in the very clock of the 100 MHz clock in which it had them
  before the rule, every output the same. The 25 frames in which the rule
  applies are not `was`'s (the bench wants that too).
- *The reader:* every read of the memory lies within the framebuffer's own
  lines, the beat its last pixel is in the last (457,098 reads in the
  stages' bench, 8,068 looked at in the whole framework's).

**The existing benches** all pass (`make -C sim/own_ana`, `own_board`,
`own_ctl`, `own_guard`, `own_mode`, `own_osd`, `own_snd`, `own_top`,
`own_vid`, `own_vid before`, `own_yc`, and every `lint`), `own_vid` with
twelve seeds; and the ten faults of `sim/own_yc/faults.py` that go into
copies of the top level (its numbers 52 to 61) are each caught as before.
Section 20.2 expects the benches to pass unchanged; two could not, and a
third thing showed on the way:

- `sim/own_vid/tb_own_vid.sv` has framebuffers more than twice as wide as
  tall (400 x 120, 321 x 120 and 320 x 120 on its screen of 320 x 120 with
  pixel repetition, and sizes it draws by chance), every pixel of which it
  compares with its own reference of section 9.3. The reference has the
  rule now: a few lines of its fit. Unchanged, the bench fails at 400 x
  120 (the picture 100 x 120 where its reference expects 160 x 96).
- `sim/own_vid/tb_own_vid_before.sv` (the stage of commit a468af5 beside
  the present one) had one such framebuffer, 320 x 120 on that screen; it
  is 240 x 120 now, twice as wide as tall and no more.
- `tb_own_vid.sv`'s scene of a framebuffer changed while the stage waits
  let the wait fall at any pixel of the picture's width, and ten of that
  mode's 160 lie behind the place where the stage looks: a line more,
  which the scene took for an error. That was so before this change (the
  bench as it was, on the sources as they were: seeds 1 to 7 pass, 8 and 9
  fail with "3 lines added, expected 2"). With a register more in
  `vid_geom.sv` the simulator's random numbers fall otherwise, and seed 1,
  one of the Makefile's three, found it. The fall is kept in front of the
  look now, as the bench's other scenes keep it.

**Faults** put into copies of the sources, one at a time
(`sim/own_ar/faults.py`, the way of `sim/own_yc/faults.py`; `vid` is the
stages' bench, `top` the whole framework's). 20 runs, each caught, on the
sources as they are, on which both benches pass:

| The fault | Fails |
|---|---|
| the limit one off: the rule from w >= 2 * h on (640 x 320 as 640 : 640) | `vid`, `top` |
| the limit one off: only from w > 2 * h + 1 on (641 x 320 as 641 : 320; the table's 640 x 319 would not show it) | `vid`, `top` |
| the ratio by the rule in main's answer alone, the fit by the framebuffer's own shape | `vid`, `top` |
| the ratio by the rule in the fit alone, main told the framebuffer's own shape | `top` |
| the width doubled instead of the height (1280 : 240), in the fit and in main's answer | `vid`, `top` |
| the reader given the doubled height for the framebuffer's, by the top level's wiring (the picture is right: only the reads show it) | `top` |
| the frame's height itself doubled, for the reader and the steps down | `vid`, `top` |
| the steps down made from the doubled height, the reader with the framebuffer's | `vid` |
| the ratio's height halved where it is to be doubled (640 : 120, the shape of 1280 : 240) | `vid`, `top` |
| twice the height for every framebuffer | `vid`, `top` |
| the fit's ratio taken in the clock of the frame's set, so that it is the frame before's | `vid`, `top` |
| main told the ratio's height as the framebuffer's (P4) | `top` |

**The timing probes** (2026-11-15, Quartus 17.0, each block alone,
the 7 ns constraint, seeds 1, 2 and 3 before the change and with it;
`doc/TIMING_LOG.md` has the table). `dut_own_geom`: 152.2 to 156.5 MHz and
340 to 344 ALMs before, 154.1 to 159.6 MHz and 376 to 378 ALMs with the
rule. `dut_own_ctl`, which now has the top level's five registers in front
of `ctl_system.sv` as the top level has them: 177.8 to 185.6 MHz and 702
to 707 ALMs before, 176.3 to 198.3 MHz and 730 to 740 ALMs with them. The
three longest paths of each of the six builds with the change are the
blocks' old ones (to the dividend of the steps' divisions; from main's
command and the word's number to the answers and the option word), none
to or from a new register; the new registers' own paths are the figures
under "what it adds to which paths". **No full compile has been made**
(the other folder's session makes them). (Made since: "Full compiles, the
device and a release" at this file's head.)

**Not shown, and open**

- No full compile and no device. What the 72 registers and the two
  comparisons do to a fit that meets its clocks by tenths of a nanosecond,
  only a compile shows; a block alone says little about that. (Made since:
  "Full compiles, the device and a release" at this file's head.)
- No TV has shown a framebuffer of 640 x 240 through this framework, on
  HDMI or with `vga_scaler=1`; the overlay over such a picture is as over
  any (it counts the mode's lines, not the picture's) and was not looked
  at again.
- Main's own use of the answer (what it makes of 640 : 480 with a size of
  640 x 240 in its scaling settings, `vscale_mode` and the like) is main's
  and not simulated here.

## Twice the core clock (section 22)

The core asks for a clock of 200 MHz beside its 100 MHz, from the same PLL
and edge on edge, for a texture cache that reads its memory blocks twice in
each of the core's clocks. The framework makes it and hands it over;
nothing of the framework's runs on it. All of it is synthesis, the
synthesized netlist's clocks in Quartus's timing analyser, a lint and the
benches.

**The design**

- **The PLL** (`ip/core_pll_u.v`, made again from `ip/ip_gen.tcl`): a third
  output, `outclk_2`, 200 MHz, phase 0, duty cycle 50 %. Outputs 0 and 1
  are as they were (100 and 25 MHz, phase 0) and feed what they fed. Behind
  them the generator chose other counters ([`ip/README.md`](ip/README.md)): 400 MHz into
  the counters (M 8; the VCO at 800 MHz behind its post-divider of 2),
  divided by 4, 16 and 2, where it had 300 MHz divided by 3 and 12. Every
  counter starts on the same phase of the VCO, so each rising edge of the
  100 MHz is one of the 200 MHz. The PLL's lock covers all three outputs.
- **The top level** (`pinedra_top.sv`): the third output, `clk_2x`, to the
  core's input of that name; nothing else. No reset of its own: the core's
  reset is the 100 MHz one (13.2), and section 22 adds no port for another.
- **Constraints**: nothing new (`Pinedra.sdc`: its comments only).
  `derive_pll_clocks` makes a clock of the third output as of the other
  two, under the same instance name, so the group `u_pll|*` takes it with
  them: the transfers between the 100 and the 200 MHz are timed by their
  edges, and the 200 MHz is asynchronous to the same clocks as the other
  two. The core's own constraints, should it bring any, are to be
  `rtl/core/core.sdc` (section 22); there is none yet, and `files.qip`
  names none.
- **Which core uses it**: the core's define `PND_TEX_DP`, which nothing in
  this project sets (the question below). Without it the 200 MHz has no
  load: Quartus removes the output (a warning, "Synthesized away node
  ...|outclk_wire[2]") and works out the PLL for the two that are left, as
  before (300 MHz into the counters).
- **The benches**: the PLL's stand-in (`sim/own_top/stubs.sv`) has the
  third output, 200 MHz from half periods of 2.5 ns that rise on each rise
  of the 100 MHz (the stand-ins' time unit is a nanosecond: Verilator gives
  a file read before the bench's `timescale` that unit); the core's two
  stand-ins (`sim/own_top/core_stub.sv`, `sim/own_ar/core_stub.sv`) have
  the input and leave it unused.

**What was checked** (2026-11-17)

- The generator, in the build server's container: from the old settings,
  `core_pll_u.v` byte for byte as it was here; from the new ones, the file
  here, which differs in the third output alone (its port, the number of
  clocks, its frequency, the outputs' concatenation). The generated `.qip`
  has the same three assignments for the PLL as `ip/intel.qip`.
- `make -C sim/own_top lint` (the top level with the real core): no
  warning; the same command with `+define+PND_TEX_DP`: no warning.
- `make -C sim/own_top`: PASS, 0 errors; `make -C sim/own_ar top`: PASS,
  0 errors.
- Analysis and synthesis on the build server, with the core's sources as
  they stood that morning: `./build.sh syn` successful, 0 errors, 3 PLLs,
  the 200 MHz removed as above; and with `--verilog_macro=PND_TEX_DP=1` on
  `quartus_map`'s command line (no file changed) successful, 0 errors,
  still 3 PLLs (its resource table has 4 "PLLs" where it had 3: that table
  counts the outputs' counters). The PLL's warnings: its reset input tied
  low, once for each counter (as for the two before; with the define once
  more, for the third), and without the define the output removed; none
  names `clk_2x`.
- The timing analyser on the synthesized netlist with the define (no fit):
  the third output's clock, `u_pll|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk`,
  has a period of 5 ns, rises at 0 and is in `u_pll|*` with the other two;
  the counters' input clock has 2.5 ns (400 MHz), the generator's figure
  (3.333 ns without the define). From the 100 to the 200 MHz a setup
  relationship of 5 ns and a hold relationship of 0, and the same back;
  8,736 paths from the 100 to the 200 MHz, 960 back, and none between the
  200 MHz and a clock outside the group.

**Not shown, and open**

- No fit. Whether the core's paths between the 100 and the 200 MHz close
  in the whole chip is the trial section 22 asks for, and the seed sweeps'
  to show. The new counters also come with other loop settings (a charge
  pump of 20 µA instead of 30, a loop filter resistor of 4,000 Ω instead of
  2,000), and with them perhaps another jitter in every clock's
  uncertainty: a compile that met its clocks by hundredths of a nanosecond
  may notice. Without the define the PLL is the one it was.
- The counters are Quartus's choice when it compiles, not the file's: the
  figures above are the generator's and the synthesized netlist's; a fit
  report's PLL summary says what was built.
- No device has run it.

## Hidden menu lines and options the core sets (section 23)

Core 1.2.0 hides the menu's analog video lines for Pinedra's own games and
keeps their values the same in all of them (Pinedra Config's). The framework
passes two things on.

- **0x2E** (`ctl_core.sv`): each parameter word is answered with the core's
  `osd_hide` as it stands in the word's strobe clock (it was 0); the command
  word with 0. With a high byte the command is not this one, as for the core
  part's other commands.
- **The core's request** (`ctl_core.sv`): `opt_set` for one clock makes the
  option word's bits 63:0 `opt_new`; bits 127:64 keep their value, and the
  4-bit count in the answer to 0x29's command word goes up by one. The port
  takes 64 bits now (it had 128, and nothing drove it): so a word main
  writes into bits 127:64 in the very clock of a request is kept, and in
  bits 63:0 the request wins that clock (23.2 lets it end either way).
  Otherwise whoever writes last wins, word by word.
- **The top level** (`pinedra_top.sv`): `osd_hide`, `opt_set` and `opt_new`
  from `core_top` go through a register each (81 flip-flops), the request
  and its word in the same clock, before the command part takes them: the
  core's registers are only copied, as with the framebuffer's size. Both
  answers are a clock later for it, which nothing can notice (a word of
  main's takes 110 ns; a request comes at most every 41 us). What the core
  gets from the option word follows the register as before.
- **The timing probe** (`probe_own.sv`, `dut_own_ctl`): the same three
  registers in front of `ctl_core.sv`; its inputs and outputs keep their
  widths (`rtl/probe/fmax/duts.txt` unchanged): `d[203:140]` the request's
  word, `d[219:204]` the mask, `d[267:220]` unused now.

**What was simulated** (2026-11-21), by 23.3's points:

- `sim/own_ctl`, twelve seeds: 0x2E with one to three parameter words for
  ten masks (0, 1, FFFF, random), the command word 0; the mask changed
  between W1 and W2 of one transaction, each word answers its own; 0x012E
  and a command without a meaning do not answer it, and 0x2E changes
  nothing. Eighteen requests with random words: bits 63:0 the request's,
  bits 127:64 main's, the count up by one each (round past 15), the word
  read back with 0x29's W1 to W8; main's write after them replaces the word
  and is not counted; a request between main's words of one 0x1E (after its
  first, third, fifth and seventh word): the words main sent after it are
  main's, those before it the request's in bits 63:0 and main's in 127:64.
- `sim/own_top`, the whole framework: the core's stand-in hides lines and
  asks for option bits when the bench says so, its mask a register its
  reset clears. 0x2E answers 0, then the stand-in's masks (also changed
  within one transaction), then 0 after main's reset request has reset the
  core. Main writes the option word and three requests follow: bits 63:0
  the request's, bits 127:64 main's, the count up by one each, main reads
  the word back, and the core's `status` and its four analog video inputs
  follow; main's write afterwards replaces the word and is not counted.
- `sim/own_ar`'s stand-in has the three outputs (0): `make -C sim/own_ar
  top` passes. `make -C sim/own_top lint` with the real core: no warning
  (its list of the core's files is now this framework's `files.qip`, not
  the old project's).
- Faults put into copies by hand, one at a time:

| The fault | Fails |
|---|---|
| 0x2E answered 0, as before | `own_ctl` |
| the mask not connected in the top level (0x2E answers 0) | `own_top` |
| 0x2E answered to W1 alone | `own_ctl` |
| 0x2E answered to the command word as well | `own_ctl` |
| the request not connected in the top level, as before | `own_top` |
| the request clearing bits 127:64 | `own_ctl`, `own_top` |
| the request not counted | `own_ctl` |

**Not shown, and open:** no timing probe, no full compile, no device. That
main hides the `H0` lines while the mask's bit 0 is 1, shows the `h0` lines
while it is 0 and redraws its open menu when the answer changes is main's,
and when the core asks is the core's; neither is simulated here.

## Filter tables and shadow masks (section 24)

Players choose the picture looks MiSTer's main program offers on HDMI:
its filter files (sharp, soft, scanlines) and its shadow masks. The
scaler takes main's two filter tables and weighs a picture with them, and
a shadow mask lies over the HDMI picture under the menu. 0x2B is answered
0x42 (it was 0x46) and 0x3E 1 (it was 0). The analog output and direct
video are as they were.

**The design**

- **The answers** (`ctl_core.sv`, its parameters set in the top level):
  0x2B 0x42 (table as address and value pairs, 64 phases in 128ths, no
  scanline setting, a framebuffer), 0x3E 1. `ANS_SCALER`'s default is
  0x42 now as well.
- **0x2A** (`ctl_system.sv`): the parameter words in pairs, the odd one an
  address, the even one behind it its value, each pair one write of the
  tables (`t_we` for a clock with `t_wa`, `t_wd`: address bits 8:0,
  value bits 9:0); an address of 512 or more is no write, nor is a last
  address without its value. When `rst` ends (the core's PLL locked: at
  power-up) a walker writes both tables with the nearest-pixel weights of
  24.3, one entry a clock, 512 clocks; main's writes in those 5 us would
  be dropped (main says nothing that early).
- **The tables** (`vid_scale.sv`): eight logic memories (`lut_ram` in
  `dc_ram.sv`, MLABs), a tap each of the two tables, 64 phases of 10 bits,
  written on main's clock and read without one on the pixel clock: across
  at a pixel's phase, all four taps at once; down a tap a clock, for the
  line to come. A write takes effect at once (24.3 allows a frame of mixed
  weights). The weights are used doubled, in 256ths, so that every sum
  here is rounded the one way: 128 added, shifted right by 8 keeping the
  sign, kept within 0 to 255 (which is 24.4's add 64, shift by 7).
- **The places** (24.4's u, exact): `vid_geom.sv` hands on, for a
  direction with the table, 64 S / D as a whole part `a` and a remainder
  `ra` in the 26 bits of `g_*step` (its divider makes both in the
  division it made before; nothing takes longer). From them the scaler
  works out b = 2 ra and the first pixel's place (64 (u + 1) as a whole
  part and a remainder in 2D-ths, from a and ra alone), and steps a pixel
  (across) or a line (down) by adding a to the phase and b to the
  remainder, one carry between them. k moves on by one at most, the
  phase is u's to the bit; the bench checks it against the plain formula.
  Nearest pixels and "between two" keep the steps they had (20 bits behind
  the point), so the number 0 gives today's picture to the bit.
- **Which rule where.** Number 0: nearest pixels both ways, as before.
  Any other number: the table in a direction where the picture is no
  smaller than the framebuffer. Where it is smaller (24.4 leaves that
  direction to the framework): across, nearest pixels; down the frame the
  old "between two" lines down to half the size, nearest lines below that.
  `g_*mode` says which: 0 nearest, 2 between two (down the frame only), 3
  the table. (Until the second round of 2026-11-24 a smaller picture was
  "between two" across as well, on four of the five memories with a second
  sum down the frame for the right-hand column; that path is gone: see
  "The second round" below.)
- **Down the frame first** (24.4). A picture pixel is made from up to five
  products down the frame at a framebuffer column, rounded and kept within
  0 to 255, then four across from four such columns. With the table across,
  a column is added a clock to a window of four (`win`) where the place has
  moved on to the next framebuffer pixel; a line is begun two clocks early
  for it (the first fills the window with column 0, the second adds column
  k0 + 1, the picture's first pixel k0 + 2), in the line before where the
  picture begins at the screen's left edge, so four clocks of back porch
  are the least then (main's modes have 20 and more). Columns beyond the
  right edge are the last. Without the table across (nearest) the window's
  first place takes the pixel's own column and the weights across are 256,
  0, 0, 0. Down the frame every stepping takes four lines: with nearest and
  between two the place's line and the three after it, weighed 256 - w, w,
  0, 0 (the reader reads a line's taps in order, so the ones with a weight
  come first: taken the other way round, a picture reduced to a third
  needed two new lines a line and came too late, `own_vid`). The pipeline is as long as before: the
  pixel leaves sixteen clocks behind the one counted, every timing of
  section 17 is as it was.
- **Five line memories.** Four taps down the frame need four lines at once
  and a fifth being read for the next picture line (at S = D every line
  needs a new one): five memories of 512 words of four pixels (96 bits),
  five memory blocks each, written a beat at a time and read a pixel at a
  time (a memory block's ports may differ in width by a power of two), so
  that choosing a pixel in a word is the blocks' and costs no logic. The
  beats are written as they come (before the second round the reader took
  the row's offset in its beat out, through 96 bits of choice and a beat
  held back); the reader gives each memory its row's offset (`lb_off`),
  and the scaler reads each memory at the column plus it. The reader counts lines from two above the framebuffer
  (line n is row n - 2, kept within it), keeps the wanted line and the
  three after it, line n in memory n mod 5, and the scaler gives each
  memory the weight of the tap whose line it holds (the edge's lines stand
  where the taps reach beyond the framebuffer, so nothing is added up for
  them). That is 25 memory blocks where the scaler had 24 (`vid_scale.sv`'s
  4 x 6): the colour encoder's sine, which was two blocks of one read each,
  is one block read through its two ports now (`yc_enc.sv`), so the design
  has as many blocks as before.
- **The products.** Five a colour down the frame and four across, as
  sums of two (Quartus's 18 x 18 "sum of two" in a DSP block) and one
  alone, 15 DSP blocks where the scaler had 9. A copy of the scaler's
  output register feeds the mask (`rgb_m`), so that each is placed by its
  own load.
- **The mask** (`vid_mask.sv`, `ctl_system.sv`). 0x3E's words by bits
  15:13 (24.5); entries counted from 0 in each transaction, written at
  their number (row n / 16, column n mod 16) into a logic memory of 256 x
  11 bits on main's clock, the 257th and later nowhere. The settings and
  the sizes are registers there; the video's side takes them through two
  flip-flops each and uses them from a frame's start (vs rising), so a
  frame is masked by one set. Two counters, across the line modulo the
  width (turned: the height) and down the frame modulo the height (turned:
  the width), each moving every second pixel or line when doubled. They
  run on the scaler's de and vs a clock early (`de_e`, `vs_e`), so that a
  pixel's entry has been read from the cell in a clock of its own when the
  pixel comes; it is made into a factor a colour (16 + A for a passing
  colour, B for a blocked one) in that clock, the three products follow
  in the next (8 x 5 bits, DSP blocks), divided by 16 and kept within 255
  in the third. Off, every factor is 16: the picture as it came.
- **Under the menu.** The HDMI overlay (`osd_layer.sv`) lays the menu over
  a second picture too: the masked one comes in where the overlay has the
  same pixel in its third register, and leaves with the first (`o_rgbx`).
  The menu's picture is written a byte at a time and read a bit at a time
  (`dc_ram_r1`, one memory block with ports of two widths, as many blocks
  as before), so that the bit that says "lit" comes straight from the
  block's register into both lanes' last choice, and each lane has a copy
  of its own of the window flag (the first compiles failed the pixel clock
  there: a choice of eight bits behind the memory, driving 48).
  The HDMI pins take that lane; the analog pins with the HDMI path's
  picture (`vga_scaler=1`) the other, unmasked. So the menu is never
  masked, and the video under it is masked and then dimmed, as 24.5 has
  it, with no clock more on the way to the pins.

**What was simulated** (2026-11-24), by 24.6's points. `make -C sim/own_flt`
(`tb_own_flt.sv`, the model in `model24.svh`; two seeds) has the HDMI path
as the top level wires it, from `ctl_system.sv` (main's 0x2A, 0x2B and
0x3E as main_link hands them over, and the tables' power-up content) to
the overlay, with a framebuffer in a memory, and beside it, on the same
clocks, the path of commit 3c21d2f (before this section) with its own
reader and memory. The model is written from 24.4 and 24.5: the table's
place by exact integers ((2i + 1) S - D over 2D), every tap looked up and
multiplied out, down the frame first, each pass rounded and kept within 0
to 255; the mask by the screen pixel's place.

- *The tables:* the power-up content (nearest pixels; written by
  `ctl_system.sv` when `rst` ends, before anything else), a sharp table
  with strong negative side lobes and two phases with weights at the ends
  of their range (-512, 511, 511, -382 and 511, -512, 511, -382), a soft
  one, and scanlines down the frame alone (the soft table across). Each
  sent through 0x2A in pairs, in transactions of 37, 64 and 256 pairs; and
  three pairs with addresses of 512, 700 and 1,023, which change nothing.
- *The sizes,* on a mode of 1920 x 1080 at 148.5 MHz: 640 x 480 (a picture
  of 1440 x 1080, 2.25 times), 1280 x 720 (1.5), 1024 x 768 (1440 x 1080,
  1.40625), 1920 x 1080 (1) and 640 x 240 (1440 x 1080: 2.25 across, 4.5
  down), each with every table, every pixel of each whole frame against
  the model, the picture's edges and the black around it among them. On
  1280 x 720 the pictures smaller than the framebuffer: 1920 x 1080 and
  1024 x 768 (smaller both ways), 1920 x 480 (1280 x 640: smaller across,
  larger down), and 640 x 480 (larger both ways), with the sharp tables.
  A run: 157 frames, 49,856,000 picture pixels against the model, 21.2
  million of their colours at 0 and 21.1 million at 255 (the clamps).
- *The power-up tables* with the number 1: the model's picture to the bit;
  against the old path with its number 0, 316,057 pixels of the frame of
  640 x 480 differ, all of them in columns and lines where two framebuffer
  pixels are equally near (326,400 such places: where the two neighbours
  have one colour nothing shows), and exactly as many as the model counts
  (question 2 below).
- *The number 0 and the mask off:* the HDMI pins' values (the overlay's
  second lane) those of the path before section 24 in every clock of five
  frames on 1920 x 1080 (640 x 480, 1280 x 720, 1024 x 768, 1920 x 1080,
  640 x 240), two on 1280 x 720 (1920 x 1080, 1024 x 768) and one on 640 x
  480: 15,270,000 clocks. With any setting, de, hs and vs of both paths
  alike in every clock of the run.
- *The mask* on 640 x 480 (a picture of 320 x 240 doubled, the whole screen
  masked): off; on with cells of 1 x 1 and 16 x 16 and six of random sizes,
  plain, turned, doubled, turned and doubled; five more from 2 x 15 to 14 x
  3; all levels at their ends (passing at 31/16, most of them at 255, and
  blocked at 0 and 15/16; every pass pattern); a settings word of 0 at the
  end (off); and the mask with the number 0. 8,832,000 masked pixels against
  the model, 8.23 million of them changed by the mask.
- *The menu over a masked picture:* the menu's picture written and shown
  over a turned 5 x 4 mask for two frames: every pixel of both lanes is the
  overlay over its own picture: lit pixels Pinedra's yellow in both (never
  masked), the menu's area the picture dimmed (the masked one in the HDMI
  lane). The two lanes compared in 11,715,000 clocks, about 32,000 lit and
  33,000 dimmed pixels of the menu among them.
- `sim/own_ctl` (twelve seeds' worth of runs, three here): 0x2B answers
  0x42; the power-up walker's 512 writes, in order, before anything else;
  0x2A in six transactions of 1 to 300 random pairs (a fifth of the
  addresses 512 or more, half the transactions with an address left
  without its value): exactly the writes the pairs give, in order; 0x3E in
  twelve transactions of 1 to 320 random words, most of them entries: the
  entries numbered from 0 in each, none after the 256th, the last settings
  and sizes standing; as main sends it, then a settings word of 0 alone
  (off); the command answered 1, the parameters 0; and 0x2A and 0x3E are no
  longer among the commands without a meaning.
- `sim/own_top`, the whole framework: 0x2B answers 0x42 and 0x3E 1 as main
  reads them; the tables' power-up content in the scaler's memories; main's
  pairs there (an address of 600 nowhere); the number taken; the mask (a
  cell of one entry, every colour at 8/16) on the HDMI picture for two
  frames, the menu over it unmasked; with the mask on, the analog pins with
  the HDMI path's picture and direct video are what they were (the
  existing checks run with it on); off again, the two lanes alike.
- `sim/own_osd`: the overlay's second lane, every pixel of every scene,
  the same overlay over another picture.
- `sim/own_vid`: its reference is the model now (with the power-up
  tables, which the bench writes as `ctl_system.sv` does), every pixel of
  its scenes; the model's table places against the plain formula in
  floating point (8,728 pixels of eight sizes). `make -C sim/own_vid
  before` (the stage of commit a468af5 beside this one): de, hs, vs in
  every clock, colours in the frames with nearest pixels (the first three
  framebuffers of each mode; the fourth is filtered, its timing alone
  compared).
- `sim/own_ar`: its `was` is the present `vid_geom.sv` with the rule
  taken out (the Makefile makes it), no longer the file of commit 89175a2,
  whose steps for a filtered picture are not section 24's.
- `sim/own_yc`: the one sine block read at two places; every other check
  as before.
- **All the benches pass** on the sources as committed: `own_flt` (seeds 1
  and 2), `own_ctl` (three seeds), `own_osd` (four), `own_vid` (three),
  `own_vid before`, `own_ar` (both), `own_top`, `own_yc`, `own_ana`,
  `own_guard`, `own_mode`, `own_snd`, `own_board`, and the lints (`own_vid`,
  `own_ar`, `own_flt`, `own_top` with the real core: no warning). After the
  second round (its commit): `own_osd`, `own_vid`, `own_flt`, `own_vid
  before`, `own_ar` (both) and `own_top` again, whose sources it changed,
  and the lints of the probes; the others' sources are as they were.

**Faults** put into copies of the sources, one at a time (`sim/own_flt/faults.py`,
the way of `sim/own_ar/faults.py`; the bench with one seed, ending at its
first error; the three marked (osd) with `sim/own_osd`'s bench, which
checks the menu's pixels, where `own_flt` checks the two lanes against
each other). 25 of them since the second round, each caught, on the
sources as they are, on which the benches pass:

| The fault | Caught by |
|---|---|
| the table across read a phase on | the picture (sharp table) |
| the weights across taken from the table a clock early (not from its register) | the picture (power-up tables) |
| down the frame not kept within 0 to 255 before across | the picture (sharp table) |
| the rounding's half left out | the picture (sharp table) |
| the place across without the remainder's carry | the picture (power-up tables) |
| columns beyond the right edge not kept at the last | the picture's last pixels |
| the window not filled at a line's start | the picture's first pixels |
| down the frame: a frame's first weights begun a clock before their line's memory is known | number 0, a frame's first line |
| the five memories' weights one memory round | number 0 |
| between two down the frame: the two lines' weights the other way round | number 0 |
| nearest and between two down the frame: the weights' memories counted from the line before the place | number 0 |
| the menu's bits read the other way round in their byte (osd) | the menu's pixels |
| the menu's memory read at the pixel counter, not at its next value (osd) | the menu's pixels |
| the second lane's lit bit a clock late (osd) | the menu's pixels over the second picture |
| the second lane's window flag a pixel early | the overlay's lanes |
| the reader: the row's offset not given | a row beginning inside a beat |
| the scaler: one memory's row offset taken for all | a row beginning inside a beat |
| the reader: the lines not counted from two above | number 0 |
| the tables' power-up content: taps 1 and 2 the other way round | the picture (power-up tables) |
| 0x2A: the address's bits one off | the picture (sharp table) |
| 0x3E: the entries not counted from 0 in each transaction | the mask |
| the mask turned the other way | the mask |
| the mask doubled down the frame only | the mask |
| the mask rounding up | the mask |
| the menu over the masked picture: the picture itself in the second lane | the overlay's lanes |

A fault that `own_flt` does not see, on purpose: the reader told the
line before the place for nearest and between two (`uj` + 1) keeps the
lines with a weight all the same and only reads one more a line; the
picture reduced to a third in `own_vid` comes too late with it (that is
how the tap order was found).

**The compile** (2026-11-24, Quartus 17.0, the core of this tree):
**it fits, and it does not meet timing.**

| Compile | ALMs | Memory blocks | DSP blocks | Core clock setup | Pixel clock setup | Worst hold |
|---|---|---|---|---|---|---|
| The release, core 1.3.0, seed 8 | 40,977 | 553 of 553 | 103 | +0.193 | +0.365 | +0.079 |
| This tree without section 24, seed 3 (`base/s3`) | 40,878 | 553 | 103 | +0.346 | +0.292 | -0.031 |
| The first, seed 8 (`c1`) | 41,282 | 553 | 112 of 112 | -2.313 | -1.857 | -0.070 |
| After the changes below, seed 3 (`seeds/s3`) | 41,477 | 553 | 112 | -0.804 | -0.160 | -0.581 |
| **The sources as committed, seed 3 (`final`)** | **41,286** | **553** | **112** | **-0.805** | **-0.865** | **-0.072** |

- *The first* (`c1/`, seed 8, the release's seed): the fitter could not route
  one signal at its first attempt and routed again with more effort; the
  core's clock failed by 2.313 ns in the GPU's own paths (the tile renderer,
  the texture cache), the pixel clock by 1.857 ns (the HDMI overlay's last
  stage, which met by 0.365 ns in the release), then the tables' and the
  mask's logic memories into their registers (0.95 ns), the line memories'
  words into the products' pixels and the early picture flag (0.7 to 0.8 ns).
- *What was done about it* (the sources as committed): the mask's counters
  run a clock early so that its cell is read in a clock of its own; the
  table down the frame read into a register before its weight is written;
  the pixel place each product down the frame takes, a register each
  (`dont_merge`); the early picture flag from limits worked out beforehand;
  the reader's clamp of the lines and its alignment of the beats made
  cheaper; the rounding's increment eight bits wide. Tried and dropped:
  letting the DSP blocks add the four products (Quartus 17 gave the scaler
  18 blocks for it, 115 in all, more than the chip has); byte-enabled logic
  memories to pack the tables two taps a word (Quartus does not infer them
  for MLABs).
- *Seeds 1 to 8* (`seeds/s1` to `s8`) with those changes, all but the
  rounding's increment: none met. The core's clock by -0.804 (seed 3),
  -1.142 (6), -1.165 (4), -1.319 (7), -3.435 (2), -7.218 ns (5), the pixel
  clock by -0.136 to -0.822 ns; seeds 1 and 8 were still in the fitter
  when this was written (seed 1's routing took 47 minutes, the others' 6
  to 23: the router's congestion warnings). 41,381 to
  41,477 ALMs. The worst paths of seed 3: the core's (texture cache,
  tile renderer); on the pixel clock the mask's products into its result
  (-0.160), the line memories' words into the products' pixels (-0.143),
  the weights across into their products (-0.135).
- *The tree without section 24* (commit 3c21d2f, `base/s3`, `base/s4`),
  to tell the core's own state from what section 24 adds: seed 3 meets
  setup (the core's clock +0.346, the pixel clock +0.292 ns, 40,878 ALMs;
  a hold of -0.031 ns in one corner), seed 4 does not (-0.592, +0.201;
  38,545): the release's sweep's figures for those seeds. With section 24 seed 3 loses 1.15 ns on the core's
  clock and 0.45 ns on the pixel clock.
- *The final sources* (`final/`, seed 3, `final/fpga/own/output_files`):
  the core's clock -0.805 ns (the texture cache's, the quad stepper's and
  the tile lanes' own paths), the pixel clock -0.865 ns (the HDMI overlay's
  last stage: its memory's lit bit now chooses 48 colour bits, both lanes'
  where it chose 24; then the scaler's picture into the mask's first
  register, -0.534), the HPS user clock +1.160, the core's 25 MHz +2.700,
  the HPS SPI +1.255, the board's 50 MHz +4.862, the audio PLL's +25.0; the
  worst hold -0.057 (slow model) and -0.072 / -0.013 (the core's clock,
  other corners), every other clock's hold +0.12 or more. build.sh
  stopped at "timing failed": the .rbf is there and is no core to load.

Per entity (the fitter's table, the final compile): `vid_scale.sv` 1,383
ALMs (160 of them the tables' 16 MLABs), 25 memory blocks, 15 DSP blocks;
`vid_mask.sv` 147 ALMs (80 of them its cell's 8 MLABs), 3 DSP blocks;
`vid_fetch.sv` 424 (265 in the release);
`ctl_system.sv` 184 (161); `vid_geom.sv` 237 (272); the HDMI overlay
216 (212); `yc_enc.sv` 131 and one memory block (two). In all section 24 adds about
800 ALMs to the framework's blocks, of which about 275 are the logic
memories (16 MLABs for the two tables, 8 for the mask's cell: Quartus
builds a 64 x 10 memory from two 32 x 20 MLABs, half of each unused).

**What that means.** With section 24 the chip is 99 % full (the release
had 40,977 ALMs, 97.8 %), and at that fill the fitter places the GPU
core's paths worse: the failing paths of every seed are mostly the core's
(texture cache, tile renderer) and a few tenths of a nanosecond on the
pixel clock in the overlay's and the scaler's paths. No
released core comes from such a compile (build.sh's check fails them).
For comparison, the release's own sweep (eight
seeds of core 1.3.0 at 38,543 to 41,065 ALMs): four met; the core's clock
from -1.703 to +0.346 ns, the pixel clock from +0.104 to +0.365 ns in
every seed. The ways on from here, one to choose: a longer seed
sweep, or room: less of the section (the mask's cell smaller than 16 x 16,
no filtering where the picture is smaller than the framebuffer), or ALMs
freed elsewhere in the framework.

**The second round** (2026-11-24, later the same day): the pixel clock
to pass by design, not by a seed's luck, and as much room as the
framework can give.

- *The overlay's lit bit* (`osd_layer.sv`). The menu's picture is one
  memory written a byte at a time and read a bit at a time (`dc_ram_nw` in
  `dc_ram.sv`: an altsyncram with ports of two widths, four blocks as
  before), its address taken from the overlay pixel counter's next value
  (`ox_n`, the state `ox` takes in the same clock), so that the bit is
  there a clock earlier than before; it goes into a register for each
  lane (`lit`, `litx`), each lane with its own window flag (`w2`, `w2x`),
  and decides 24 output bits from there. The video leaves four pixels
  later as before; `own_osd` checks both pictures bit for bit. Before, an
  eight-way choice behind the block's register (then four blocks' choice)
  drove all 48 output bits of both lanes: the failing path of every seed.
- *The scaler's output* (`vid_scale.sv`): a second output register for
  the mask (`rgb_m`), and whether a pixel is shown (in the picture, not
  black) decided a clock ahead, a register for each output (`show`,
  `show_m`), so that no flag drives 48 bits.
- *Pictures smaller across: nearest pixels* (24.4 lets the framework
  choose; question 3). The old "between two" across needed the pixel's
  column and its right neighbour down the frame in the same clock: the
  five memories in two blocks each with their own address, a second sum
  down the frame, the even and odd lines' memories chosen anew a pixel
  (`sel_e`, `sel_o`), the right neighbour's place (`o3`, `o4`) and the
  weights across from its fraction (`p_w`). All of that is gone.
- *Down the frame, five memories in every stepping*: nearest and between
  two take a weight per memory as the table does (the place's line and the
  three after it, 256 - w, w, 0, 0), so the reader keeps the wanted line
  and the three after it in every mode (its four-memory way, `ring5`, is
  gone) and the weights' loop serves all three steppings.
- *The line memories read a pixel at a time*: each memory is one
  `dc_ram_nw`, written 96 bits (a beat of four pixels) and read 24 (five
  blocks, as before: Quartus builds 512 x 96 / 2,048 x 24 from five blocks
  of 512 x 20 / 2,048 x 5), so the choice of a pixel in a word (five times
  24 bits of four-way choice and its place's copies, `r5`) is the blocks'.
- *The reader writes the beats as they come* (`vid_fetch.sv`): no
  alignment of the row's offset (96 bits of four-way choice and a beat
  held back, `keep`), no last word after the last beat. Each memory's row
  offset in its first beat goes to the scaler (`lb_off`, two bits a
  memory, set as its line is begun and standing while it is shown), which
  reads each memory at the column plus it (five 11-bit sums).
- *Paths the round's compiles showed* (`r2` to `r4`). The line's
  memory mod 5 for nearest and between two (the sum of the place's nibbles
  and the remainder by 5 in one clock) failed the pixel clock by 6.8 ns
  and drew the fitter's effort away from the clock's other paths; in two
  registered clocks (`uj5s`, then the remainder of six bits) it still
  failed by 2.5 ns, because Quartus builds a divider for `%` even of six
  bits: the remainder is a table now (`rem5`, in `vid_fetch.sv`'s `mod5`
  too), and both modules tell Quartus not to make memories of tables
  (`AUTO_ROM_RECOGNITION OFF`: the memory blocks are all taken). The
  frame's first weights begin a clock later (`fw_n` 5). Then, each by a
  register: the table across is read a clock earlier into a register
  (`hph8`, `htr`), the weights' memories' output no longer goes through
  the weights' choice in the same clock; the table down the frame read
  into a register before its weight is made (`vtr`, the loop a clock
  longer); `want`'s toggle decided a clock ahead (`want_go`); the
  overlay's centred place (`cx`, `cy`) a register before it is chosen.
- *Looked at and left*: the PLL's reconfiguration block (`ip/pll_cfg.v`,
  Intel's, 1,078 ALMs: the framework's largest by far, but a replacement
  would have to drive the PLL's configuration port itself, which Intel
  documents only through that block; since 2026-12-23 it is Intel's still,
  but without the copies of 18 C counters, `ip/pll_one.sh`, and
  `vid_mode.sv` writes only the registers in use: 655 to 683 ALMs in the
  ES2 core instead of 970 to 1,030); the nearest steps across (`hu`) by
  the table's exact stepper (some 40 ALMs, but number 0's picture would
  change where two pixels are equally near); the tables two taps a word
  (Quartus infers no byte-enabled MLABs, and main's single writes need
  them).

Per block, the fitter's ALMs needed (before: the first round's final
compile, seed 3; after: the second round's `r5/s7`, Quartus 17.0, the
same core 1.3.0); memory blocks and DSP blocks are the same before and
after (the scaler 25 and 15, the mask 0 and 3, each overlay 4):

| Block | Before | After |
|---|---|---|
| `vid_scale.sv` (with its 16 MLABs, 160 ALMs) | 1,382.5 | 987.3 |
| `vid_fetch.sv` | 424.4 | 279.2 |
| `osd_layer.sv`, HDMI | 216.2 | 223.9 |
| `osd_layer.sv`, analog | 213.3 | 212.4 |
| `vid_mask.sv` (with its 8 MLABs, 80 ALMs) | 146.7 | 146.0 |
| `vid_geom.sv` | 236.8 | 253.3 |
| `ctl_system.sv` | 183.8 | 196.4 |
| `yc_enc.sv` | 130.7 | 121.8 |
| the framework in all (the design less the core; with the HDMI PLL's reconfiguration block, 1,078 and 1,100) | 6,097 | 5,616 |

About 480 ALMs fewer in the framework (the scaler 395, the reader 145; the
rest is the fitter's packing, which moves by 10 or 20 a block from
compile to compile). The chip does not look emptier for it: the fitter
packs the core less densely where there is room (the core's ALMs needed
35,189 in the first round's final compile, 35,310 to 35,618 in the second
round's), and the design's total stays at 40,900 to 41,200 of 41,910.

Compiles of the second round (`r2` to `r5`, core
1.3.0; the worst of all corners):

| Compile | Core clock setup | Pixel clock setup | Worst hold | ALMs |
|---|---|---|---|---|
| `r2/s8` (the mod 5 in one clock) | -0.125 | -7.835 | +0.033 | 41,261 |
| `r3/s3`, `s5`, `s7`, `s8` (pixels read a pixel at a time, beats as they come) | -0.099 to -0.735 | -6.9 to -7.3 | -0.40 to -0.63 | 40,977 to 41,098 |
| `r4/s3`, `s5`, `s7` (the mod 5 in two clocks, weighted lines first) | -0.572 to +0.284 | -2.66 to -3.13 | -0.079 to +0.090 | 40,970 to 41,111 |
| `r5/s1`, `s2`, `s5`, `s7` (the table reads registered, the mod 5 a table) | -1.749, -0.602, -0.356, -0.384 | -0.353, -0.687, -0.816, -0.185 | see below | 40,884 to 41,162 |

In `r5` the pixel clock's worst paths are no longer one stage that fails
in every seed but a different one in each: the weights down the frame
into their copies at the DSP blocks (`ws` to `wv`, seeds 2 and 5), the
overlay's picture into its output (seed 5), the sum across (`hB` to
`sH`, seed 1), the HDMI pins' last register (seed 7).

**The merged tree** (main merged at c8c679c: core 1.4.0, section 25; the
compiles from here on are of it). Besides section 25 (below) two more
changes went in: the weights down the frame reach their copies at the DSP
blocks through a stage of their own (`ws1`, and `wv_ld` a register that
says when; `ws` stands still for a line before `wv` takes it), and two
exceptions in `Pinedra.sdc`:

- *Main's settings into the core's video clock.* The 25 MHz clock and the
  core's 100 MHz are of one PLL and timed together. Main's settings cross
  from the one into the other where they stand still (the colour
  encoder's from `ctl_system.sv`, the analog overlay's copies of main's
  commands, the top level's `yc_on`, `ypbpr_a`, `dv`), and at this fill
  the fitter left the hold of one of them at -0.4 to -0.6 ns in five of
  the first eleven compiles of the merged tree (the encoder's `yc_inc`
  into `inc_r` in `f1/s4`, `f2/s4`, `f2/s8`, `f2/s9`; once that was cut,
  the overlay's `c_h` into `v_h` in `f3/s4`): a false path from those
  registers to that clock now, the core's own video into it still timed.
  On `f2/s4` and `f3/s4`'s fits the timing analyzer with the exception
  gives that clock's hold +0.09 and +0.26 ns.

Compiles of the merged tree (`f1` to `f4`, seeds 9
and 10 on a second build box; the worst of all corners; "failed" is the fitter's
"Can't fit design in device" after its routing gave up on congestion):

| Compile | Core clock setup | Pixel clock setup | Worst hold | ALMs |
|---|---|---|---|---|
| `f1` (section 25 with a once-a-field toggle; s3, s5, s8 stopped) | s1 -1.011, s2 -0.184, s4 -0.326, s6 -0.177, s7 -0.263 | -0.152, -0.217, -0.077, +0.112, -0.128 | -0.041, +0.077, -0.506, +0.079, -0.014 | 41,058 to 41,191 |
| `f2` (its own bit, `ws1`; no exception) | s1 -0.290, s3 -0.535, s4 +0.077, s8 -0.122, s9 -0.619, s10 -0.367 | +0.196, -0.618, +0.088, +0.116, -0.488, -0.195 | +0.018, +0.028, -0.579, -0.498, -0.622, -0.056 | 40,997 to 41,270; s5, s6 failed |
| `f3` (the encoder's settings cut) | s1 -0.574, s2 -4.720, s3 -1.174, s4 -0.195 | +0.251, -1.479, -0.740, -0.280 | +0.048, -0.254, +0.066, -0.491 | 40,999 to 41,337; s5, s6 failed |
| `f4` (main's settings into the 25 MHz clock cut: this tree as committed) | s1 -0.913, s2 -0.520, s3 -3.328, s4 -0.321, s8 -0.375, s9 -0.897, s10 -0.293, s13 -0.006, s14 -0.916, s15 -0.810, **s16 +0.021** | +0.046, -0.182, -0.276, +0.122, +0.123, -0.509, +0.038, -0.086, -0.096, +0.060, **+0.130** | -0.200, -0.071, -0.249, +0.036, +0.069, +0.033, +0.058, +0.039, +0.100, +0.034, **+0.087** | 41,048 to 41,316; s5, s6, s7, s11 failed; s12, s17 to s20 stopped once s16 had met |

In `f4` the failing paths of both clocks' setup and hold are the GPU
core's own (the tile renderer: its register file into the lanes' memories,
the quad stepper, the record preparation's hold at -40 C); the pixel
clock passes in seeds 1 and 4 and misses by 0.18 and 0.28 ns in 2 and 3,
each time in short paths, a different one in each (the mask's product
into its result, the overlay's choice of its four memory blocks, the
pins' last register, the overlay's output into the analog stage, the
scaler's mode flag into the weights' copies). A seed is a matter of
placement at 98 % of the chip from here on, the core's above all.

**Seed 16 of `f4` meets every clock** (`f4/seeds/s16/fpga/own/output_files/Pinedra.rbf`,
4,633,260 bytes, md5 9d9e81095f3eaf957230119e86f382ea; build.sh: "Timing
clean: no negative slack", all 120 slacks of the summary positive): the
core's clock +0.021 ns (main's word into its LED request), the pixel
clock +0.130 (the table across into the weights' copies), the worst hold
+0.087; 41,216 ALMs, 553 of 553 memory blocks, 112 of 112 DSP blocks. Its
blocks: `vid_scale.sv` 1,004 ALMs (160 of them its 16 MLABs), 25 memory
blocks, 15 DSP; `vid_fetch.sv` 287; `vid_mask.sv` 145 (80 MLAB), 3 DSP;
the overlays 230 (HDMI) and 209 (analog), 4 memory blocks each;
`vid_geom.sv` 247, 1 DSP; `ctl_system.sv` 199; `yc_enc.sv` 126, 1 memory
block, 4 DSP; `vid_meter.sv` 220. Eleven of seventeen finished compiles
of this tree routed (four failed on congestion); one met every clock. It
is the framework's; whether it becomes a release is decided apart.

## The core's video retimed (section 25)

Since core 1.4.0 a program may set the analog output's refresh, and HDMI is
to follow it (with `vsync_adjust`); main sets the HDMI clock from the
measurements' W8/W9, but reads them only when W1's counter goes up.
`core_top` has a new output, `vid_retimed`, a clock's pulse in the core's
clock when the next field's line or field length differs.

- **What it does here** (`vid_meter.sv`, wired in `pinedra_top.sv`): the
  pulse toggles the measurements' "new mode" (`nm`) as a change of the
  framebuffer's width or height does (13.3), so W1's counter goes up once
  the video has then stayed the same for 15 fields. Both are in the core's
  clock, so the pulse is taken as it is.
- **Its own bit.** The "new mode" here is a change of the meter's key
  from one field's end to the next; the size's toggle (`nm`) is in it as
  before, and the pulse toggles a bit of its own (`rt`) beside it, so that
  a size change and a pulse in the same field (a program's start may bring
  both) cannot cancel, as two toggles of one bit would. The size's toggle
  is exactly as it was (`sim/own_ar`'s top bench looks at it directly).
- **Benches.** `sim/own_ana` (the meter alone): no change for 20 fields
  without a pulse; a pulse alone, the counter unchanged 14 fields after
  it and up by one 17 fields after it, and not again in the 20 after;
  a pulse and a size change in one field, one count; pulses in two fields
  in a row, one count. `sim/own_top` (the whole framework, the core's stub
  giving the pulse at a field's end of active lines when the bench asks):
  W1's counter as main reads it with 0x23, the same for 20 fields without
  a pulse, up once 15 fields after one, not again after. The stubs of
  `sim/own_ar` and `sim/own_top` have the new output (`own_ar`'s at 0).
  Faults, each caught by `own_ana`: the pulse not taken; the pulse
  toggling the size's bit instead of its own (a pulse and a size change in
  one field then give no count).

## Full screen: no aspect ratio reported (section 26)

Core 1.5.0 has "Full screen" on its OSD's Video page (option bit 7); the
core decides it and tells the framework by a level, `core_top`'s new output
`pic_fill`, a register of the core's clock, 0 after reset. The framework
does not look at bit 7 itself.

- **One copy, three takers** (`pinedra_top.sv`). The level is copied into
  a register of its own at the core's edge (`q_fill`), as the
  framebuffer's size is (`q_w`, `q_h`), and nothing else takes the core's
  register. Everything that takes the copy is in the same 100 MHz clock as
  the core, the word bus and both command parts: no clock domain is
  crossed here. The HDMI scaler (pixel clock) and the framebuffer's reader
  (the HPS's clock) see it only through what `vid_geom.sv` hands on for a
  frame, which they took across before (section 9.3, `f_*` and `g_*`).
- **What main is told** (2.5): the ratio's two registers `i_ax` and
  `i_ay` (P0, P1) are 0 while the copy is 1, the "size in pixels" bit stays
  0, and P3, P4 (`i_w`, `i_h`) are the framebuffer's size as ever. The
  checksum in `ctl_system.sv` was already made of the values answered, so
  it changes with them. P0 had been `i_w` itself; it is a register of its
  own now (twelve flip-flops more), so that the size and the ratio stay of
  one clock.
- **The fit** (9.3, `vid_geom.sv`): a new input `fill`, taken with the
  frame's set as main's free scale is (`fr <= free_scale | fill`), so the
  picture fills `aw x ah`, the mode's size or main's set sizes, centred,
  with pixel repetition as free scale has it. The fit here does not read
  the ratio main is told; it makes the ratio from the framebuffer
  (`vid_ratio`), so section 9.3's "when the core gives no aspect ratio" had
  to be wired, it did not follow from P0 and P1 being 0.
- **The new mode** (3.1, `vid_meter.sv`): a third bit of the meter's key,
  `pf`, the level itself a clock late. It changes, either way, exactly when
  a toggle on each change would, and like `rt` it cannot cancel the size's
  toggle when both change in one field. A level that goes on and off again
  within one field is no change at the field's end, as two toggles of one
  bit would not be either.
- **Benches.** `sim/own_ar`'s stage bench (`tb_own_ar.sv`): with "Full
  screen" 640 x 480 and 640 x 240 fill 1920 x 1080, 640 x 240 fills main's
  1600 x 900 at (160, 90), 640 x 480 filtered fills 1920 x 1080, 640 x 240
  fills 1280 x 720, 640 x 480 fills the 960 x 1080 of 1080p with pixel
  repetition; the frame after the first four has the ratio again; `was`
  (the stages without section 20's rule) shows those frames clock for clock
  as `now`. `sim/own_ar`'s whole-framework bench (`tb_own_ar_top.sv`): 0x40
  with the level on answers P0 = P1 = 0 with bit 12 clear, P2 to P7 word
  for word as with it off (on and off for one framebuffer), the checksum of
  2.5 over the values answered (640 x 480: 0x56 off, 0x35 on),
  the meter's `pf` follows each change and only those; on the HDMI pins in
  640 x 480 a 640 x 320 framebuffer fills the mode and the frame after has
  640 x 320 again, and 640 x 288 fills the analog pins with the HDMI path's
  picture. `sim/own_ana`: the level on, then off, each a count of W1 once,
  not 14 fields after the change and once 17 fields after it, not again in
  the 20 after; with a size change in the same field, and with a retimed
  pulse, one count; no change, no count. `sim/own_top`: the same through
  main's 0x23 with the core's stub giving the level, and 0x40's P0 and P1
  read as 0 : 0 with it on and 640 : 480 with it off. Both core stubs have
  the new output. Faults in `sim/own_ar/faults.py`, numbers 21 to 29, each
  caught (2026-11-30), as are 7 to 9, whose text in `pinedra_top.sv` moved
  with `i_ax`. (`sim/own_ana` and `sim/own_top` run longer now: their
  timeouts are 8 s and 4 s of simulated time.)

## Questions for the description

**On section 24** (2026-11-24), each decided here by the smallest reading
and open until the description says otherwise:

1. **Five line memories, 25 memory blocks for the scaler** (24.6: "the
   scaler's own line memory stays as it is"). Four taps down the frame need
   four lines at one column and a fifth being read for the next picture line
   (at S = D every picture line needs a new framebuffer line, and the
   horizontal blank is far too short to read one); four memories cannot do
   that. The scaler's five memories take 25 blocks (24 before), and the
   colour encoder's sine, two blocks read once each, is one block read
   through its two ports: the design has as many blocks as before (the
   compile below: 553 of 553). Is that acceptable, or is another block to
   be found elsewhere?
2. **The power-up tables and today's nearest picture** (24.6: "the power-up
   table gives today's nearest picture"). By 24.4's exact u the power-up
   table gives the pixel at floor((i + 1/2) S / D), rounded half up: where
   (i + 1/2) S / D is a whole number (two pixels equally near) it takes the
   right one, where the steps of number 0, rounded down to 20 bits behind
   the point, take the left one. Elsewhere the two are the same. At 2.25
   times that is every ninth column and line (160 of 1,440 columns and 120
   of 1,080 lines: 326,400 of 1,555,200 pixels a frame), at 1.5 times every
   third column, at 1.40625 one column in 45; at 1 never. The bench counts
   them and finds no other. Number 0 keeps the old steps (bit for bit
   today's). As meant?
3. **Pictures smaller than the framebuffer** (24.4: "today's rule or the
   table"; since the second round neither across). Across: nearest pixels,
   with a filter too. The table there would need four framebuffer columns
   a clock that may lie anywhere (each a sum of four lines), and today's
   "between two" two of them, which the line memories give only with a
   second sum down the frame and the even and odd lines' memories chosen
   anew a pixel: about 150 ALMs that the chip did not have (the second
   round's compile). Down the frame: today's places and weights, between
   two lines down to half the size, nearest lines below that (on the five
   memories as 256 - w, w, 0, 0, nearly for nothing). A filtered picture
   smaller than the framebuffer across is sharper than before (columns are
   left out where it is reduced) and not bit for bit what it was. Acceptable,
   or should the room be found?
4. **Smaller across, no smaller down the frame** (a framebuffer more than
   twice as wide as tall shown narrower than it is, e.g. 1,920 x 480 in
   1,280 x 720): the table down the frame, nearest pixels across (as 3).
5. **The filter's number:** any number but 0 uses the tables (main sends 1).
6. **0x2A's words** are taken as pairs from the first parameter on; an
   address of 512 or more writes nothing (24.3), and neither does an address
   left without its value at the transaction's end. A table written while a
   frame goes out takes effect at once (24.3 allows the mixed frame).
7. **0x3E:** the settings, sizes and entries are taken as they come; the
   video's side uses settings and sizes from the next frame's start (vs), so
   a frame is masked by one set of them, and entries at once. An entry word
   after the 256th of a transaction is not written. A transaction without
   entries leaves the cell as it was.
8. **The mask on the analog pins with the HDMI path's picture**
   (`vga_scaler=1`): none, by 24.5's "the analog output ... get(s) no mask";
   the HDMI overlay's second lane gives the pins the masked picture and the
   analog pins the other.
9. **A picture at the screen's left edge with the table across** is begun
   two clocks before the line's first pixel, in the line before: four
   clocks of back porch are the least then (main's modes have 20 or more).
10. **DSP blocks: all 112.** The scaler takes 15 (9 before) and the mask 3
    (Quartus gave each of its three 8 x 5 products a block): the 9 that
    were free.


**On section 22** (2026-11-17), decided here by the smallest reading and
open until the description says otherwise:

1. **Who sets `PND_TEX_DP`.** Section 22 has the core use the clock only
   when built with that define and does not say who sets it; this project
   does not. It can reach Quartus on `quartus_map`'s command line
   (`--verilog_macro=PND_TEX_DP=1`, as in the synthesis above) or as a line
   of this framework's `Pinedra.qsf`
   (`set_global_assignment -name VERILOG_MACRO "PND_TEX_DP=1"`), which
   `build.sh` and the seed sweeps would then build every time. Which, and
   for which builds?

**On section 20** (2026-11-15), each decided here by the smallest reading
and open until the description says otherwise:

1. **One rule, taken twice.** Section 20.1 has both places "take the same
   one", and 20.3 puts the comparison "where the ratio is taken for a
   frame". Here the fit takes it there, of the size taken for the frame;
   main's answer is made a second time, in the top level, of the core's
   size as it stands (as before the rule: the answer follows the core
   also when no frame of HDMI is taken, and the size beside it is the
   core's). Both by the one module. One register read by both would have
   put the ratio a clock behind the frame's set, or main's answer a frame
   behind the core. As meant?
2. **Main's answer is two clocks behind the core's registers** (the size
   and the ratio together; the address and the bytes a row as they come),
   where it was none. No matter to main, as far as section 2.5 says?
3. **The existing benches do not all pass unchanged** (20.2): `own_vid`
   and `own_vid before` have framebuffers more than twice as wide as tall.
   The first's reference has the rule now, the second's one such
   framebuffer is another; and a scene of `own_vid` that failed by chance
   before this change (two seeds of nine) is mended ("The existing
   benches" above).
4. **641 x 320** is shown beside the table's rows: a limit of "only from
   w > 2 * h + 1 on" needs a framebuffer one pixel over twice its height,
   and the table's 640 x 319 is two over.
5. **"The width doubled instead of the height".** The rule here gives the
   ratio's height alone (its width is the framebuffer's either way), so no
   one slip makes that fault: it was put into the fit's two divisions and
   into main's answer by hand, and once more as the slip this design does
   invite, the height halved (the same shape).
6. **"The fetch taking the doubled height"** was put in two ways: by the
   top level's wiring (the reader alone: the picture stays right and only
   reads beyond the last line show it, so both benches look at every
   read's address), and as the frame's height itself doubled.
7. **A framebuffer of no lines** (h = 0, which the core shows black): main
   reads w : 0 as before; the fit takes 1 for 0 as before, and so w : 2
   where it was w : 1. No picture either way.
8. **The filters.** 20.2 asks for the same picture as the framebuffer of
   twice the lines with nearest pixels only, and only that is required in
   the bench; the lines' pace is read from the pins instead ("What was
   simulated").

**On section 19** (2026-11-15), each decided here by the smallest reading
and open until the description says otherwise:

1. **The encoder's clock.** 19.7 has the encoder in the 100 MHz clock's
   domain, a sample due every fourth clock. This framework's analog path
   is on the PLL's 25 MHz clock, and the encoder is there: one sample a
   video clock, which 19.3 allows. Is that wanted, or the finer wave at
   100 MHz (the pins would then need registers of the 100 MHz clock, which
   they do not have)?
2. **Command 0x41's words are taken as they come**, not together when the
   transaction ends: between P1 and P3 of a new increment the carrier has a
   mix of the old and the new one for some microseconds, and P0 acts
   before the words behind it. As meant ("a new increment takes effect at
   once")?
3. **Direct video while the analog pins show the scaler's picture**
   (configuration bits 10 and 2 both set): the encoder is off then, as
   19.3's "only for the core's own video" says, and the HDMI pins carry R,
   G, B. Or should direct video be encoded whatever the analog pins show?
4. **The burst's place** is taken to the clock: 0 is the first video clock
   in which the sync pin is back, START and END are both in it (63 clocks
   for 25 and 87). 19.4 says a clock either way does not matter; the bench
   holds this one. In the lines of the vertical sync the burst stays.
5. **PAL's line sign turns with the horizontal sync's first clock**, so a
   line's burst and picture have one sign. Any other place in the blank
   would do.
6. **19.2's END for PAL** is 70; START (3.7 cycles: 20.86, so 20) and nine
   cycles more (50.75) would give 71 by the sum and 70 by the parts. Taken
   as it comes, either way.
7. **Composite's mean** is made of the two signals before they are rounded
   and limited: white is 192. Where a k too large for 19.3 limits the
   colour signal, composite is the mean of the unlimited one (no matter at
   any k that fits).
8. **Direct video and the burst.** The transmitter carries data only where
   data enable is high: with 9.4's made-up data enable no burst (and no
   blank level) reaches a DAC in the lines about the vertical sync, three
   before it to the first after it. Enough for a TV?
9. **The limit of a line.** The count of clocks behind the sync stops at
   2,047; an END up to 1,023 is kept. No mode of the core's comes near.

Section 18 of the description answered the last eight before these, and
its one change to the code, the answer to the video mode command, is made
(above).

**On section 17** (2026-11-14), each decided here by the simplest reading
(section 18.2 of the description has since answered all eight: the first
seven stay as chosen, the eighth was the description's to correct; no code
changed for them):

1. **The place where the stage looks** is the vertical sync's first pixel
   as this stage makes it (the horizontal sync's first pixel in the front
   porch's last line), and the level counts as it stood 25 pixel clocks and
   up to 10 ns before that pixel is on the pins. Is a fixed lead like that
   what the core's side expects of "the point where the vertical sync's
   first line would begin"? *Answered: fine as it is. The core takes the
   blank level's rising edge as the take and counts the refresh there;
   nothing depends on how long before the sync it comes.*
2. **A wait at the first front porch after a mode change** is obeyed like
   any other. Section 17 says the TV wants plain frames first and leaves
   that to the core and the ARM side; should the stage itself refuse for
   some frames after a mode change? *Answered: keep it so. The ARM side
   asks only after the mode has run plain for some seconds; the stage
   refuses nothing.*
3. **A mode change while the stage waits** begins at the next vertical
   sync, which the wait holds off, or after 84 ms (`vid_mode.sv`). Should a
   mode change end the wait at once? *Answered: fine as it is.*
4. **The time of an HDMI frame for main** (3.1, W12 and W13) is measured
   from one vertical sync to the next and now changes with every wait. What
   does main make of it? *Answered: no effect. Main reads the video
   measurements only when the core's "new mode" count changes, and uses the
   HDMI frame time for nothing but the base rate of one of its own
   packets.*
5. **A mode without a front porch** (P5 = 0): the lines added follow the
   last active line. As meant? *Answered: as meant.*
6. **Direct video:** "ignored" is taken as: the scaler's frames, which the
   pins do not show there, keep the mode's length, and so do the blank
   level and the frame interrupt. As meant? *Answered: as meant.*
7. **`hdmi_vbl` falls** where it always fell, 14 pixel clocks before the
   picture's first pixel leaves the scaler (21 before the pins). Section
   17.3 says "with the first active line"; is the lead of no matter?
   *Answered: of none. From the fall on the core may change the address
   again, and the stage took it long before.*
8. **Section 13.2** named `fpga/rtl/pll/` as the core's PLL; this compile's
   is `ip/core_pll_u.v` (the same two clocks). *Answered: corrected there
   (the old framework's build keeps `fpga/rtl/pll/`).*

The first seventeen of the earlier ones are answered in
[`doc/FRAMEWORK_INTERFACE.md`](../../doc/FRAMEWORK_INTERFACE.md) section 15 (2026-11-12), and the code follows
the answers: the reset request stands
from the load until main has shown code 0 and then 2; Print Screen's
release and Pause as the programs get them today; 0x39 and 0x3E answered
0; with pixel repetition the timing is main's as it is and only the fit of
the picture counts the screen twice as wide; the PLL block's mode register
written before main's writes of a mode; without an expander the user LED's
pin is the LED, with one the pixel clock; sync on green's levels on both
generations of boards; W18 counted from the vertical sync's end; the UART.

What the answers left open, decided here by the reading that seemed
safest (section 16 of the description has since confirmed all five as
chosen):

1. **The sound driver's SPI messages.** Section 10.3: one message of 128
   bits, the numbers taken with the 128th. Section 15, 11: the driver
   writes its twelve bytes in a message of their own and reads the position
   in another of four. Here the numbers count with a message's 96th bit:
   right for twelve bytes alone and for sixteen in one. If the old
   framework counts its 128 bits across messages, which bytes are the
   numbers then?
2. **The user LED's pin without an expander.** Section 12.3 says it
   carries the analog pixel clock; section 15, 14 says it is the LED there
   (low while lit, released otherwise) and a clock only with an expander.
   Here: section 15.
3. **W18 when the horizontal sync ends on the very clock the vertical sync
   ends:** counted or not? Here not (the count starts at 0 behind it).
4. **Pixel repetition and a width main has set (0x37):** is that width in
   the mode's pixels or the screen's? Here the mode's (doubled with the
   mode's width for the fit).
5. **Main's start within the first 20 ms** after the load: the request is
   released whenever main shows 0 and then 2, also while the start-up reset
   still lasts, and the core then starts when that is over. As the old one?

## For the first device session

Nothing here has run on a MiSTer. In the order in which a failure would
show: the core file loads and main finds the identity word; the menu
appears (both overlays); HDMI shows the mode main sets, and
`tools/core/hdmi_check.py` reads the refresh rate it asked for; a game
runs (the memory port, the inputs, the vertical sync's count); the menu's
video options and a change of resolution; sound; the analog output at
15 and 31 kHz, composite sync, YPbPr, `vga_scaler=1`; direct video; the
I/O board's buttons and LEDs on both generations, sync on green; the reset
button with the core drawing; a key's press and release, Print Screen and
Pause, in a game; and that a mode change takes main's six writes to the
PLL as section 15 lists them.

For waiting for a frame (section 17), after those: the mode as before with
the ability off (`hdmi_check.py`, the frames' periods of a game); the
display word's bit 17 (the output waits); the ability on, on the TV and the
mode of section 17, a game at 48 to 100 frames a second; the menu over it;
the refresh count; direct video and the analog pins with the ability on.
(Section 18 of the description has the first of these runs.)

For colour on composite and S-Video screens (section 19), none of it seen
on a device: with `vga_mode=svideo` and with `cvbs` a TV shows the picture
in colour through the players' adapters, at 480i, 240p, 576i and 288p, with
`ntsc_mode` 0, 1 and 2; the colours right (bars), steady from line to line
and over minutes; the OSD in colour over it; with composite sync and
without; the picture's position at both ends (the burst cut at the far
one); `direct_video=1` with such a DAC; and with any other `vga_mode` the
picture on RGB, YPbPr and VGA screens as before. Then k and the bursts'
heights (`yc_enc.sv`'s three parameters), by what the TV shows.

For a framebuffer of half the lines (section 20), none of it seen on a
device: with the driver's 640 x 240 (Pinedra Config's Resolution row) the
picture on HDMI is as large as the same game's at 640 x 480, in 1920 x 1080
and in another mode, with main's own scaling settings (`vscale_mode`) too;
the same on the analog pins with `vga_scaler=1`; the OSD over it; from
640 x 480 to 640 x 240 and back in a running game; and 640 x 480, 1280 x
720 and 1920 x 1080 as before.

For the answer 1 to the video mode command (section 18.1): with MiSTer.ini's
variable refresh on (`vrr_mode`), the mode arrives with the front porch it
has and P0's bit 14 clear, and the TV shows the picture, plain and with the
ability on; a mode with pixel repetition (the mode of section 17) is taken
as before.
