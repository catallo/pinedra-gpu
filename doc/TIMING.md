# Design for 100 MHz

Pinedra's core clock is 100 MHz by decision (SPEC D16). This document is
the engineering side of that decision: what 100 MHz means on the target
chip, the rules every RTL module follows so that closure is a property of
the design rather than of a fitter seed, how the pipeline of SPEC §9 maps
onto stages at that clock, and the workflow that proves each piece before
it is integrated. It is informative; the spec stays the contract.

Why it is hard: the predecessor core on the same chip shipped at 62.5 MHz
and even that was a lottery. Its timing lore (recorded in the predecessor
project's notes) boils down to four facts: (1) a single-cycle combiner
cone of mux → subtract → 10×10 multiply → add → second multiply → clamp
was over 16 ns raw and was closed only by Quartus register retiming
spreading it over the neighbouring stage; (2) with retiming off, four of
four seeds collapsed, so retiming had become the load-bearing wall; (3)
every netlist change rerolled the seed lottery, with 8 to 83 seeds burned
per net; (4) Quartus 17 does not infer asynchronous MLAB RAMs from
SystemVerilog arrays and silently builds register banks instead. At
100 MHz the period is 10 ns, so none of those cones could exist in the
first place. The whole design has to be honest pipelining.

## 1. The target chip at 10 ns

Device: Cyclone V SE 5CSEBA6U23I7 (DE10-Nano), speed grade 7, the slowest
grade of the family. Toolchain: Quartus 17.0 Lite in the MiSTer docker
image on a build box (`PND_BUILD_HOST`), never a local full build.

Measured figures for one 10 ns period (probes 2 to 4, `TIMING_LOG.md`
2026-10-25, each block built alone at the slow 100 °C corner; a full,
congested core adds routing, so the rules keep a margin):

| Element | Measured, alone | Consequence for a 10 ns stage |
|---|---|---|
| LUT level incl. local routing | ≈ 0.7 ns (six levels = 4.3 ns) | ≤ 6 levels between registers; fewer where routing is long (crossbars, wide muxes) |
| Carry chain add, 32 / 48 / 64 bits | 3.2 / 3.9 / 5.0 ns | up to 48 bits may share a stage with a mux and a compare (4.1 ns measured); 64 bits alone |
| 32-bit compare | 3.8 ns | one compare plus a few levels per stage |
| DSP 27×27, registered in and out | 4.4 ns (226 MHz) | the product goes into a register and nothing else; ALM arithmetic behind it in the same stage fails (8 to 9 ns) |
| DSP 18×18 / 9×9 | 4.1 / 3.6 ns | one inferred product per block whatever its width: Quartus 17 does not pack the 9×9 mode (measured, probes 3 and 8); 8-bit color math goes into ALMs |
| 32×32 product | 3 DSP blocks; 6.4 ns in one stage, 5.0 with a pipeline register | avoided: SPEC D17 keeps every product at 27 × 27 |
| 8×8 product in ALMs | 5.5 ns, 35 ALMs | an ALM mul8 is two stages, ≈ 40 ALMs; lerp8 is three stages |
| M10K registered read | 2.4 ns; 4096×64 bank 3.8 ns; block limit 240 MHz | address registered, data registered: a read is a 2-cycle operation |
| M10K RMW loop with one-register bypass and 32-bit add | 4.2 ns (183 MHz) | the tile-buffer loop of §3.7 closes as designed |
| 8-bank M10K crossbar, 8 × 8 × 32 bits | 4.4 ns (176 MHz), 495 ALMs | the texture cache crossbar of §3.6 closes as designed |
| MLAB (LUTRAM), synchronous read, `ramstyle` attribute | 2.7 ns, inferred | asynchronous reads are the trap, not MLABs as such |
| Global clock skew and register overhead | ≈ 1 ns | subtract from every stage before counting levels |

Resource envelope: 41,910 ALMs, 553 M10K (5.57 Mbit), 112 DSP blocks.
The MiSTer framework (scaler, HDMI, OSD, HPS bridges) takes 7,006 ALMs,
32 DSPs and 38 M10K before the core starts (measured, probe-1 build,
`TIMING_LOG.md`), so Pinedra plans for ≤ 25,000 ALMs, ≤ 400 M10K and
≤ 80 DSPs, which is every DSP the framework leaves; the fitter needs
room to place at 100 MHz. A design that fills the chip does not
close; the predecessor placed at 83 % and paid for it.

(This paragraph and the framework's figures above are the old project's,
on MiSTer's framework: `fpga/Pinedra.qsf`, `fpga/sys/`. Since 2026-11-15
every core is built with Pinedra's own framework, `fpga/own`, which has
none of these macros or local additions: its README, and DISTRIBUTION.md,
"Which framework".) The framework is trimmed where Pinedra cannot use it, by macros in
`fpga/Pinedra.qsf`: `MISTER_DISABLE_ADAPTIVE` (upstream; no adaptive
polyphase), `MISTER_SMALL_SCALER` (no bicubic interpolator, no
downscaling of the core's own video) and `MISTER_DISABLE_CORE_AUDIO` (no
IIR filter and DC blockers for core sound; Linux audio still reaches the
mixer and every output). The last two are local additions to `sys/`
(`sys_top.v`, `audio_out.v`, marked as such) and must be carried across
upstream merges, as must a third: `hps_io.sv`'s `confstr_rom` reads the
core's name and OSD lines from `cfgstr.mif` through an `altsyncram`
(upstream: `$readmemh`, fixed at synthesis), so that one compile gives a
core per game (DISTRIBUTION.md, "One compile, many cores"). Without it
every game's core would carry the same string; `build.sh` fails such a
compile (the ROM's MIF in the synthesis report) and `build.sh confstr` a
swap that did not read `cfgstr.mif`. A fourth (2026-11-07, `sys_top.v`, marked
"(Pinedra)"): the reset button resets the core first and the HPS 1 ms later.
Upstream it goes straight to the HPS's cold reset, which cut a write burst of
the core's in the middle and left the f2sdram port giving every later write
another write's data until the power was cut (seen on the device; only a core
reset lets `f2sdram_safe_terminator.sv` finish the burst). Linux sound is on (no `MISTER_DISABLE_ALSA`): the
kernel's MrAudio driver hands ALSA's default device to `alsa.sv`, which
reads it over the framework's own second SDRAM port, not the core's.
Analog video is the core's own scanout (`rtl/core/scanout.sv`, CORE.md
§7: 31 kHz 480p or 15 kHz 480i/240p/576i/288p from the framebuffer)
through the framework's native analog chain (its OSD, output stage,
composite sync); HDMI shows the framebuffer through the scaler as
before. `vga_scaler=1` in MiSTer.ini still mirrors HDMI on the analog
port instead.

## 2. Design rules

Hard rules; a module that breaks one is not integrated.

1. **One clock domain for the core.** Everything in SPEC §9 runs on the
   100 MHz `clk_core`. The framework's video and audio clocks and the
   HPS bridges are crossed only through dual-clock FIFOs (M10K based) or
   two-flop synchronizers for single bits. The DDR port runs on
   `clk_core` as well (the framework lets the core supply `DDRAM_CLK`).
   One exception: the video clock `CLK_VIDEO` (25 MHz) is a second
   output of the core PLL, phase-aligned at a quarter of `clk_core`, so
   the scanout runs in `clk_core` and its output registers (changing
   every 4th or 8th clock) reach the framework's video path as ordinary
   timed paths, both clocks in one SDC clock group.
2. **Registered module boundaries.** Every module output is a register;
   every input is consumed by logic that ends in a register inside the
   same module. No combinational path crosses a module boundary. Each
   module is therefore its own timing probe (§5). Quartus may pack the
   shift registers of different modules into one RAM, which ties them
   together again; the project forbids that
   (`ALLOW_SHIFT_REGISTER_MERGING_ACROSS_HIERARCHIES OFF`, 2026-10-28).
3. **No retiming dependence.** `PHYSICAL_SYNTHESIS_REGISTER_RETIMING` is
   OFF for all probe builds and for the acceptance build. It may be
   switched on at the very end as a bonus, never to make a build close.
4. **Multipliers only in DSP blocks, and a product lands in a register
   and nothing else.** No adder, mux or compare behind a product in the
   same stage (measured: 118 MHz for a MAC, 106 for a lerp8 done that
   way; 207 and 182 once the product is registered). 32×32 products
   are three DSP blocks and two stages; 8-bit color math uses the 9×9
   and 18×18 modes, or two ALM stages where the DSP budget says so.
5. **Adders up to 48 bits may share a stage with a mux and a compare;
   64-bit adders stand alone.** Measured: 48-bit add plus sign test plus
   select 4.1 ns, 64-bit add 5.0 ns. The 48-bit edge functions and plane
   evaluations step incrementally (SPEC D4) and may take their sign
   test in the same stage.
6. **Memories read in two cycles.** Address register, M10K, data
   register. Nothing is computed from a memory output in the cycle it
   appears. Tile buffer, texture cache, bin FIFOs and the reciprocal
   table all follow this.
7. **No asynchronous RAM reads.** LUTRAM (MLAB) is fine and Quartus 17
   infers it from an SV array with `ramstyle = "MLAB"` as long as the
   read is synchronous (measured, 310 MHz); an asynchronous read is
   what turns into register banks (the predecessor's trap).
8. **Handshakes with registered ready.** Every stage-to-stage interface
   is valid/ready with a two-entry skid buffer, so `ready` never
   propagates combinationally backwards through more than one stage.
   Stalls are local; a global stall net is forbidden.
9. **Fan-out ≤ 32 per register for control signals;** anything wider is
   duplicated by hand (`dont_merge`). A single enable driving a tile
   buffer's write ports is the classic path that fails; the quad walker's
   first build lost 1.8 ns on a state bit selecting 1,152 mux inputs.
10. **Resets are synchronous and sparse.** Only FSM state and valid bits
    are reset; datapath registers are not. No global asynchronous reset
    net (it is a fan-out and a recovery-time problem at once). The reset
    comes last in its block (`body; if (rst) begin ... end`), never as
    `if (rst) ... else body`: the else form holds every register of the
    body during reset, which puts the reset into all their enables (as
    built 2026-10-26: about 950 ALMs and a −1.1 ns path).
11. **FSMs one-hot, ≤ 16 states, outputs registered.** Big sequencers
    (setup, tile walker, DDR arbiter) are microcoded with a registered
    instruction word rather than written as a decoded FSM.
12. **Multicycle paths only for per-primitive constants**, declared in the
    SDC with the SPEC section that proves the value is stable, and
    probed (§5) like any other path. Nothing else is ever relaxed.
13. **Width discipline.** Signals carry exactly the width the spec
    gives; no 64-bit intermediate because it was convenient. The model's
    integer widths (46-bit edge functions, 48-bit planes, S1.31
    mantissas) are the RTL's widths.
14. **Verilator before Quartus.** A module is bit-exact against the
    model's stage traces before its first timing probe; a module that is
    being redesigned for timing re-runs the same traces.

## 3. Stage plan

How the pipeline of SPEC §9 maps onto 100 MHz stages. Depths are design
estimates to be confirmed by the probes; what matters now is that every
step is a legal stage under §2.

### 3.1 Command processor and vertex fetch (§9.1, §9.2)

**Built** (`rtl/core/cmd_proc.sv`, `rtl/core/vtx_fetch.sv`, 2026-10-25).
The ring reader fetches up to 14 words per burst into a beat FIFO; packets
are decoded one word per two clocks, which no workload notices (a Quake II
frame is a few thousand packets). The register file is one M10K (24 × 64,
byte-enabled writes) that streams straight into a 32-beat state snapshot.
Vertex fetch issues one burst per vertex (4 to 6 beats, vertices are only
4-byte aligned) ahead of use while the beat FIFO has room, and reads
indices eight beats (32 indices) at a time. The DDR port is shared by
`rtl/core/ddr_arb.sv`: round-robin per command, a write burst keeps the
grant, reads from all masters may be in flight and are routed back by tag
(32 tags; every master waits while 30 are taken, a register compare, so the
port never takes a read it has no tag for: 2026-10-28, when the vertex fetch
first read beside the renderer).
The f2sdram interface sits at one place on the die and the masters all
over it, so neither direction crosses the die in one clock
(`TIMING_LOG.md`, 2026-10-27): the arbiter drives the port from a
two-entry command queue, so a master's address and the port's
waitrequest never share a path, and the read data is registered once at
the port and then copied once per reader (renderer, texture cache,
command processor, vertex fetch, scanout; `dont_merge`, which the fitter
places next to its reader). The renderer covers so much of the die that it
takes four copies, one per group of registers the data is loaded into:
record words (the record reader's, §3.4), sequencer (descriptor), state
snapshot, tile load. Commands reach the port one clock later, read data
the readers two clocks later.

### 3.2 Triangle setup (§9.3)

**Built** (`rtl/setup/`, 2026-10-25): 130 MHz alone, 2,539 ALMs, 42 M10K,
2 DSP. Two parts:

- **Integer front end** (`setup_int.sv`): receives the vertex words,
  converts z, fog and the colors to binary32 on the way into the register
  bank, applies flat shading, computes A2, culling, the box, the edge
  functions and the correctly rounded 1/area (restoring division, one bit
  per clock), and writes the record's header words. One DSP product per
  clock serves A2 and the six edge products. About 100 clocks per
  triangle, overlapped with the previous triangle's program.
- **Binary32 program unit** (`setup_fp.sv`, 150 MHz alone, 831 ALMs):
  one multiplier (5 stages), one adder (7 stages), an auxiliary unit
  (group exponent, exact power-of-two scaling, magnitude maximum) and a
  float-to-integer quantizer that writes plane coefficients straight into
  the record buffer. `setup_ucode.py` schedules the SPEC's operations
  statically for the eight program variants (texture stages, polygon
  offset) and allocates the register-file entries; there is no interlock.
  Each read port has its own M10K copy of each bank it reads. Programs
  take 130 clocks untextured and 177 with two texture stages: 770 k and
  565 k triangles/s, against the 453 k/s peak of Quake II (culled
  triangles leave after the integer front end).

The generator's cycle-accurate executor checks every program against
`model/pinedra/setup.py` in Python before the RTL runs it
(`tests/test_setup_ucode.py`).

### 3.3 Binning (§9.4)

**Built** (`rtl/core/binner.sv`, 2026-10-25). The per-tile list state
(first chunk, current chunk, entries used) is one M10K table of 40-bit
entries in 64-byte lines relative to the heap base, up to 2,048 tiles
(1920 × 1080 has 2,040). A record costs its 32 to 48 beats once; a tile
reference costs a read-modify-write of the table (four clocks) and one
masked write beat, or eight beats when a chunk is opened. All writes pass
one FIFO and a burst starts only when all its beats are in it, so the
shared port is never held by a stalled burst. At `FRAME_END` the table is
written in 32-beat bursts and cleared on the way.

### 3.4 Tile walker and rasterizer (§9.5)

The walker streams one tile's records from DDR into a 2-record skid
buffer (lists are of arbitrary length, never held on chip). Per record,
the rasterizer walks the tile in quads.

**Record reader** (`rtl/core/rec_fetch.sv`, 2026-10-28, change E of
`BUDGET.md`): a DDR master of its own (arbiter master 7) walks the tile
table and the list chunks and reads every record in one burst (the list
entry carries its length, [`CORE.md`](CORE.md) §2) into a 256-word FIFO, as long as
the whole record fits and fewer than two of its reads are out; a command
FIFO tells the sequencer tile, record, tile end and frame end. A record
then costs the sequencer its words, one a clock, not two memory latencies
(the first line, then the rest once the header gave the length). Two reads
out are enough to hide the latency; more only lengthen the queue that a
state snapshot or a texture fill waits behind. The snapshot of a record
with a new state is read as soon as its header is in, behind the record's
other words (the sequencer's own port is free then, and nothing reads its
copy of the registers before the record ends). Alone: 849 ALMs, 2 M10K,
150.6 MHz once the chunk entry is registered before the room check (108.9
with the 16:1 entry select in front of the reserved-words adder).

The ES2 profile's reader (`rtl/es2/tile_fetch.sv`, 2026-12-22) reads ahead of
the tile too. With one table entry and one chunk at a time each of the 2,040
tiles of a 1080p picture waited twice for the memory, 23 % of a frame of 3,500
small triangles. The table now comes in bursts of eight beats into a FIFO, and
the lists' first chunks into four places, each for a tile; the records' walk
finds the oldest place full. Records may follow while fewer than four reads are
out (small triangles take fewer clocks than the memory needs to answer, and the
textures have a port of their own), the table's and the lists' reads while fewer
than eight are. The beats of an entry's record are registered before the room
check.

Groups and snapshots ahead (2026-11-03, `BUDGET.md`): the stepper waited
on the sequencer for 21 to 26 % of a game frame, and almost never for the
memory: the record's words were in, the sequencer took one a clock, the
line padding included (a record is read in whole lines). The reader now
drops the padding as it arrives (the header beat gives the length) and
keeps the words in groups of three, which the sequencer takes one a clock
(a record's header is two groups, the edges' slopes a group of three
clocks, one item each, then a plane a group: 16 clocks for a two-stage
triangle instead of 48). With the records that fast the snapshot read,
issued at the header, came too late; the reader now reads the snapshots
ahead itself, as soon as the header of a record whose index differs from
the record's before it arrives (the sequencer's own rule, in the same
order; the testbench checks every one), into a FIFO of four snapshots,
and the sequencer takes their groups beside the record's. The slopes'
copy for the 22 plane registers is kept three times, one per group of
planes, and the walker tells the stepper a row's first quad (a register
instead of a 12-bit compare in front of the stepper's accumulators): its
own flag beside the column, set at a record's and a row's first quad, and
one copy per plane at the output (`dont_merge`), as a single register
steering the 1,430 bits of the planes' accumulators failed by 1.1 and 2.1
ns in two seeds of 15 (one adder per plane with operands picked by the
flag, tried for area, took about 250 ALMs more than the two: the choice
in front of the carry chain does not fit into the adder's ALMs). With
four state slots ([`CORE.md`](CORE.md) §4) the texture unit's configuration is
indexed by {slot, stage} out of eight; its pass issue, which had read a
pass's size and format through that mux behind the row FIFO, takes them
from the quad instead (22 bits written beside it at the FIFO's input).

Area of the walker and the stepper (2026-11-04, `TIMING_LOG.md`): at 90
to 91 % of the ALMs one seed of 18 met every clock, so the two were
trimmed, each step bit-exact against the model and the whole core the
same to the clock in all 23 game frames:
- The stepper's accumulators hold each quad's first pixel center instead
  of its corner: `record_prep` evaluates the planes 8/16 px further on
  (z with its rounding constant 128), so the two derived constants per
  plane, 8 (C1 + C2) and 8 (C1 + 3 C2), and their adders at the record
  switch are gone (1,188 registers); the lower pixels' offset is 16 C2, a
  shift. The walker's depth bound subtracts the 8 (C1 + C2) again.
  `record_prep` adds the 128 at its input, so its constant's delay stays a
  plain shift register (in M10K).
- The walker's pixel offsets 8 dEdx and 8 dEdy are the walking record's
  slopes shifted (they had a copy in each offset bank), 8 (dEdx + dEdy)
  is loaded with them, and of the slopes' multiples ×3, ×5 and ×7 are
  registered (×1 and ×4 are the slope).
- The 24 sample adds are 30 bits instead of 43: only the sign and the
  zero test count, and the pixel value's high part enters through its
  compares with -1, 0 and 1, which the pixel's samples share.
- The walk is 40 bits instead of 48: inside a tile every value the walker
  forms differs from the record's origin value by at most 2^37, so an
  origin value clamped into [-2^38, 2^38) leaves every sign and every
  zero as it was.
The stepper went from 4,409 to 3,499 ALMs (6,741 to 4,946 ALUTs, 9,737 to
8,730 registers), the walker from 3,255 to 2,772; the chip from 37,725 to
36,939 to 37,164 ALMs (88 to 89 %), and 8 seeds of 10 met every clock.

**Built and measured** (`rtl/raster/quad_coverage.sv`, `TIMING_LOG.md`
2026-10-25: 138 MHz alone, bit-exact against the model): per record, a
9-clock setup builds the 48 per-sample edge offsets (dEdx · ox + dEdy ·
oy, every ox and oy a multiple of 32, so shifted copies and adders
only) into one of two offset banks while the previous record walks; the
walk itself is one quad per two clocks through three stages: offset
select by a phase register, 24 adders of 43 bits with sign and zero
tests, then the three-edge AND and the bounding-box mask. The per-record
flags travel with the quad, so record switches never touch a quad in
flight. Cost: 4,000 ALMs and 7,200 registers, most of them the two
offset banks and the multiples table; trimming is possible later.
Trimmed 2026-11-04 (area pass below): the pixel offsets come from the
walking record's slopes, the multiples table keeps ×3, ×5 and ×7, the
walk is 40 bits wide and the 24 adders are 30 bits.

Empty quads (2026-10-26, measured on Quake II frame 150, where 71 % of
the quads in the clipped boxes cover no sample): beside each origin
value the walker steps the edge's largest value over the quad, and a
quad outside an edge takes one clock with mask 0. If that edge does not
rise to the right, the rest of the row is outside it as well and the row
ends there; the stepper notices the next row by its first column. Quads
walked 1,370,660 -> 951,632; the 522,002 rejected quads left of the
triangle on their rows remained.

Rows outside the triangle (2026-10-27, change B of `BUDGET.md`): those
quads were 94 % of the empty quads on every game frame, and most of them
lie on rows the triangle misses altogether (Descent 9500: 167,000 of
207,000 rows walked): the box of a large triangle clipped to the tile
covers whole rows of the tile it does not reach. A row of the box that
the triangle misses lies wholly outside one edge (the box is inside the
triangle's bounding box, so only the three edges can separate them), and
that edge's largest quad value over the row is the one at the box's last
column if it rises to the right, at its first column if not. The walker
steps that value per edge from row to row (the last column's value comes
from `ncol · dEdx`, shifts and adds in the record's setup); a negative one
ends the row with its first quad (outside the edge as well; the next row
begins at the first column again, so the stepper needs nothing), and if
the edge does not rise downwards (dEdy ≤ 0) the record ends there. Empty quads per heavy frame fell from
0.31 to 0.74 M to 0.05 to 0.21 M.

Built and measured first, then dropped: rows that begin below the start
of the row above and move left or right to their own start, the stepper
following the walker's moves. Alone it removed 0.3 to 1.3 % of a frame
(the rows the triangle misses have no start to pass on); on top of the
row test 0.1 to 0.5 %, for 268 ALMs and the only new path near
the limit (the column compare that decides the move into the row
registers, −0.54 ns on one seed of 16).

Still to build around it: the coarse 8 × 8 rejection (three 48-bit adds
from the block's reference, sign check next stage).

Early depth rejection (2026-10-29, change J of `BUDGET.md`; SPEC
§9.10.8): measured first in `tb_core_ring`, which tests every emitted
quad against the lanes' depth. The plan above (16 sample depths per quad
against the depth banks, a look-ahead FIFO after the walker) would have
saved the stepper's emissions but not the walker's two clocks per covered
quad, and a FIFO between walker and stepper adds its latency wherever the
stream runs dry, once per record in the worst case. Built instead:
- `rtl/tile/depth_copy.sv`: per pixel the deepest sample (sample 0
  without MSAA) and the generation, mirrored from each lane's bank write
  (pixel, load, clear, invalidation) three clocks after it; four banks
  (lane × row parity, 512 × 34, 8 M10K) so a quad's four pixels are one
  read. Old data on a read of the entry being written.
- One bound per record instead of per sample: the depth plane's minimum
  over the record's box in the tile, `z(corner) + min(0, 32 (ncol + 1) C1)
  + min(0, 32 (nrow + 1) C2)`, saturated like a sample's depth (since
  2026-11-04 `record_prep`'s z is at the first pixel's center, + 128, so
  the box term also subtracts 8 (C1 + C2)). The box
  term is five stages in the renderer from the record registers (written
  at words 2 and 11 of at least 30), the sum and saturation two of the
  walker's setup clocks. Measured against the exact per-sample test: 0.3
  to 4.4 % fewer quads on the heavy Quake II frames.
- The walker reads the copy for the next quad of the row while it holds
  the current one: the address is that quad's from the generator's next
  state (each candidate's column + 1 from registers), the entries come
  back in the next clock, and the decision (every pixel fails, from the
  entry or from the start depth where the entry is another tile's) is
  registered as the quad enters: `zr`, one more input of the edge
  rejection, so such a quad takes one clock and leaves with mask 0. The
  first quad of a row or record is never rejected (6.7 to 9.4 % and 1 to
  2.3 % of the rejectable ones).
- Safety: the copy lags the pixels in flight, which is harmless while
  every write it misses can only lower the depth. So only LESS and
  LEQUAL, stencil off or KEEP on both failures (SPEC D20), and per tile
  buffer a flag that turns it off for the rest of the tile once a record
  with depth writes and a function from GREATER up loads. A record does
  not load while a direct write is on its way into the copy (`dpend`).
- Probes: `dut_quad_coverage` with the copy 122.3 MHz (128.8 without),
  worst path the copy's read data into `zr`, next the walker's own
  `inside_a`; the deepest-sample maximum had to split into two stages
  (113.2 MHz in one). `dut_tile_renderer` 116.2 MHz.

Rasterizer throughput: one quad per two clocks, 200 M pixels/s.

### 3.5 Interpolation and perspective division (§9.6, §9.7)

Per pixel: 1/w, s/w, t/w (×2 stages), five color/fog planes, all as
S1.31 block-floating mantissas from the plane evaluation (48-bit adds,
one each per stage, four pixels per two clocks). The reciprocal of 1/w
is the §9.7.1 table plus two Newton steps per pixel: at two pixels per
clock this is two reciprocal pipelines, each a 14-stage chain of M10K
read and four two-stage DSP products. Then nine 32×32 products per
pixel for the attribute divisions (four texture coordinates, four color
channels, fog): 18 per clock at two pixels per clock. A full-precision
32×32 product is two 27×27 DSP blocks (or one plus ALM correction
terms), so this stage alone is 36 to 54 blocks, the largest DSP consumer
of the design.

DSP tally at two pixels per clock, with the 27-bit arithmetic of SPEC
D17 and the measured rule that an inferred product takes one block
whatever its width: interpolation 18 products = 18 blocks, reciprocals
8, setup FPU 4 (one per multiplier of the shared unit), LOD and misc 2:
**32 blocks of the 80 the framework leaves.** The 8-bit color math is in
ALMs: the bilinear filter at two pixels per clock measured 1,491 ALMs
(§3.6), the blender's 64 mul8 per clock is estimated at 2,500 (§3.7).
Before D17 the same tally was 94 blocks without the blender; the probe
campaign earned its keep here twice.

**As built (2026-10-25).** The stepper hands over each plane's 27-bit
mantissa (SATS_28(P >> 5) as sign and magnitude) instead of P, and
texture stage 1 shares the texture-coordinate path of stage 0: the
stepper emits a two-stage row twice (stage 0's s, t, then stage 1's), so
each of the two dividers carries W, one s, t pair and five colors
(17 clocks, 10 to 11 DSP blocks) and one `tex_lod` serves both stages. A
two-stage quad takes four clocks in the stepper and its texture passes
take as long; what it costs is the partly covered quads at triangle
edges (+2.6 % cycles on `blend_alpha_multitex`).

**Changed (2026-11-17: D28 and two stages a clock, `BUDGET.md`).** The
stepper emits a row once, with both stages' s, t (ten slots); the
divider carries W, both stages' s, t and the fog (the colors are no
longer divided, D28), and `tex_lod` gives stage 1's level a clock after
stage 0's. The texture unit passes both stages in the same clock (§3.6,
"Two stages a clock").

### 3.6 Texture unit (§9.8)

- LOD and level selection: **built** (`rtl/texture/tex_lod.sv`, 9 stages,
  one quad per clock, bit-exact).
- Tap addressing: **built** (`rtl/texture/tex_tap.sv`, 6 stages per pixel:
  level shift, index and weight, neighbours, wrap, block index, level
  base; bit-exact). One LOD unit and two tap units measured 140 MHz and
  2,120 ALMs together.
- Cache, **sized by measurement** (`model/pinedra/texcache.py`, game
  frames at 1024 × 768, `TIMING_LOG.md`): a quad touches 1.1 to 1.8
  distinct 64-byte lines per stage, four or fewer in over 99.9 % of quads,
  and the line miss rate is 1 to 4 % for any cache from 16 to 64 KB
  (64 KB saves a quarter of the misses of 16 KB; most misses are the
  first touch of a texture line in the frame). Design: **16 KB, 4-way,
  64-byte lines** (one §8.2 block per line).
  - Data: four banks keyed by texel parity (i & 1, j & 1). The four taps
    of a bilinear footprint either fall into four different banks or
    coincide on the same texel after wrapping (one-texel levels, clamp at
    an edge, the mirror seam), so one footprint is one read per bank and
    never conflicts. Every bank holds 16 bytes of every line in all three
    texel sizes. Two pixels per clock: two copies of the four banks, each
    simple dual-port (one read, one fill write), 32 M10K in all (56
    since the cache is in order: two slots per way, below).
  - Tags: two lookups per clock (a quad needs at most four lines in its
    two clocks in more than 99.9 % of cases; more lines stall the quad).
  - Latency hiding: a blocking cache would stall about 0.03 to 0.09 misses
    × 22 clocks per quad, up to a whole quad slot (measured on a Quake II
    frame: 2.6 M clocks of 5.2 M, see below). The plan was a delay FIFO
    with per-line reference counts; eight lookups per clock make those
    counters cost thousands of ALMs, so the cache is non-blocking instead
    (as built below). Since 2026-10-29 it is in order after all, without
    reference counts (below). DDR traffic: 25 to 150 MB/s at 60 fps.
- Format decode: §8.3 expansion of each tap's texel after the bank read
  (eight decoders per clock, and the P8 palette as an M10K lookup).
- Filter: bilinear is three lerp8 per channel, four channels, two pixels
  per clock: 24 lerp8 per clock, each a three-stage pipeline (magnitude
  of the difference, 8×8 unsigned product in ALMs, rounding and add).
  **Built and measured** (`rtl/texture/bilinear.sv`, `TIMING_LOG.md`):
  152 MHz, 1,491 ALMs, no DSP, bit-exact. Trilinear is the same hardware
  twice (quad per 4 clocks).
- Second stage is the same unit time-multiplexed (SPEC D10).

Texture throughput: one quad per two clocks single-stage, 200 M pixels/s.

**Built and integrated (2026-10-25)**, `rtl/texture/tex_unit.sv` between
the perspective dividers and fog, all golden scenes bit-exact:

- Quad rows from the stepper (helper rows too: the LOD needs all four
  pixels) are paired into quads, a two-stage row's two emissions merged;
  one `tex_lod` gives each stage's levels in turn; the quad waits in a
  RAM FIFO (the renderer stalls when it is nearly full: per-lane credits
  alone would let twice its depth in).
- A pass generator issues, per row with a covered pixel, one pass per
  enabled stage and level (two for trilinear) through two `tex_tap`
  units into the cache; a row without texturing takes one empty pass,
  so every pixel keeps its order through one path.
- **Cache, non-blocking** (`tex_cache.sv`, 2026-10-26; 118.8 MHz alone,
  3,368 ALMs, 98 M10K; the first, blocking version was 126 MHz, 2,264
  ALMs, 67 M10K). Every tap looks its line up in its own copy of the tags
  (eight copies, each one RAM per way so a fill writes only its way).
  A pair whose taps all hit reads its texels at once into a 64-pair
  reorder buffer that hands them on in order. A pair with a miss takes
  one of four miss entries: each missing line is either already being
  filled (a fill table of eight lines in flight), completed in the last
  few clocks (a history of four), or gets a way by round robin that
  skips ways being filled and ways a miss entry still reads (the only
  references kept, since hits read at once). Fills go out back to back,
  up to four at a time, into one line buffer that the bank writes empty
  before the next line's beats need its slots. The lookup buffer holds
  eight pairs (its lines and offsets in two RAM copies read a clock
  ahead). On Quake II frame 150 at 1024 × 768 the frame went from
  5,236,405 clocks to 3,901,478 (−25 %), 48,578 line fills of 33 clocks
  each; `sim/tex_cache` `make check` drives the rare paths (sets fought
  over by eight textures, long DDR latency, a stalled output).
- **Pending lines, sixteen miss entries** (2026-10-28, change H of
  `BUDGET.md`). The cache refused 0.3 to 1.3 M pairs a heavy frame, and
  most missing pairs missed on a line already being filled (Quake II 620:
  107,000 miss decisions, 52,000 lines allocated; fills take 39 to 45
  clocks from allocation to completion): each such pair still took the
  miss steps (pick, check, hand-over: three to four clocks) and dropped
  the lookups behind it (four more). Now an allocation writes the new
  line into the tags at once, marked pending with its fill table slot
  (the tag word grows from 21 to 25 bits, still one M10K per way and
  copy); the fill's tag write clears the mark. L3 checks, per way beside
  the tag compare, whether a pending line's slot is still outstanding; a
  pair whose taps all hit, some on such lines, takes a miss entry at L4
  waiting for those slots, the tags do not change and the lookups behind
  it go on. Only true misses take the miss steps.
  - The miss entries were then the limit (pending lines alone: frames
    −0.8 to −4.7 %; 8 entries −1.9 to −11.3 %, 16 −3.8 to −15.9 %), and
    an entry cost 200 to 260 ALMs: 112 bits of read addresses behind an
    NM:1 read mux, eight 8-bit compares per completion, two write
    sources. Now an entry waits for a mask of fill slots (a completion
    clears its slot in every entry: no compares), its read addresses
    wait in a 16 × 126 MLAB read a clock ahead at the entry chosen next,
    and only the sets and ways it reads (which no allocation may take)
    stay in registers. Alone: 4 entries 3,262 ALMs, 16 entries 4,439
    (5,754 as first built), 106 to 110 MHz, the worst paths the miss
    steps' own (`m_line` into the way choice), as before.
  - The fill table's "outstanding" vector took the slot's distance from
    the head through a 4-bit size cast, `4'(3'(f) − head)`, which
    evaluates the difference at 4 bits: past the wrap at slot 7 the
    slots read as not outstanding. It had only fed the way protection
    and the in-flight check (which the miss entries' own protection
    covered); the waits by slot rely on it, so it is a 3-bit variable
    now.
  - Two traps found on the way. An entry made at L4 in the clock a fill
    completes must leave that slot out itself: the completion's release
    and the entry's write are two nonblocking writes to the same element,
    and the release is kept to entries in use. And a stale `m_wait` of
    the previous miss may not be released at M_IDLE, where the decision
    writes it anew.
  - Closure (2026-10-28, after H's sweep: 4 of 16 seeds clean, the miss
    steps among the failing paths). A missing line is never being filled
    or just made valid any more: allocated before the lookup, the lookup
    found it pending; allocated after, the lookup was dropped (epoch). So
    `M_CHK` no longer compares `m_line` with the fill table and a history
    of four completions (a Verilator check keeps the fill table part),
    and reads the set's round-robin pointer for `M_ALLOC` (no 64:1 mux
    behind `m_line` in the way choice). A completing fill's tag write goes
    into the per-way write registers instead of through a mux in front of
    the 32 tag RAMs. The next miss entry to read is found with and without
    the one chosen now; the hit decision at L4 only selects between them,
    instead of running through the priority encoder into the MLAB's read
    address. Every clock as before. Alone at 16 entries: 4,152 ALMs at
    121.2 MHz (4,439 at 105.7 before), the worst path `m_line` into the
    way protection `m_prot`.
- **In order** (2026-10-29, change I of `BUDGET.md`; the design of
  Igehy, Eldridge and Proudfoot, "Prefetching in a Texture Cache
  Architecture", 1998, without their reference counts). After H the cache
  still refused pairs 0.47 to 0.74 M clocks a heavy frame, about 14
  clocks per missing line: the miss steps stopped the lookups, the lookups
  in flight were dropped and issued again, the miss entries took read
  clocks and filled up; fills take 64 clocks on average on the shared
  port, 10 % over 128. Now:
  - Lookups in order, never dropped: L0 issue, L1 tag RAM, L2 tag data,
    L3 compare, L4 decide, and the pipeline holds while L4 has a pair
    with a missing line. There L4 picks the first missing tap's line
    (S_LOOK), a way (S_PREP: round robin over the ways the pair does not
    read itself and that are not busy; the pair's taps on the line), and
    takes it (S_FIRE): the tag is written straight from these registers
    `{valid, slot, tag}`, the fill goes into the fill table (32 lines, 8
    reads out), and the pair goes on into the queue with every tap's slot
    once no line is missing. A pair never needs more than four lines of
    one set (a pixel's footprint has at most two: two block rows of one
    block column, `texel_address`), so such a way always exists.
  - Snoop instead of replay: the lookups at L1 to L3 read the tags before
    an allocation in flight. Each tap keeps, beside the RAM's view, "my
    line was allocated, in way w, slot g" and a mask of ways whose line
    changed since its read; L3 combines them with the tag compare. A
    lookup's read in the clock of an allocation sees the old tags (M10K
    mixed-port "old data", which Quartus confirms) and snoops it; one read
    after it sees the new tag. The lookups are held in the clock before
    every allocation, so the taps' compares with the allocated line are
    registered a clock ahead.
  - Two slots per way in the banks: a new line goes into the slot its
    way's old line does not use, so the pairs in the queue that hit the
    old line still read it. The way is busy until the allocating pair
    reaches the queue's head (every pair that can read the old line has
    read it then); an allocation never takes a busy way. A FIFO of the
    taken ways, in order, releases them as the pairs pass the head.
  - The queue: 512 pairs from core 0.10.1 on, 256 before (6 M10K then;
    the 64-pair reorder buffer, its ready bits and the miss entries are
    gone). With it the row side FIFO of `tex_unit` holds 256 rows (64
    before), the lanes' FIFOs 512 pixels and the renderer's credits 496 a
    lane (256 and 240): 13 M10K more and no logic to speak of, 0.8 to
    9.1 % of a game frame (`BUDGET.md`, "Deeper buffers, built"). Lines complete in allocation
    order, so the head only compares the completed-lines count with the
    allocation count its pair saw; two head registers after the queue's
    RAM, so the read never waits for the decision.
  - Alone: 2,930 ALMs (4,152 before), 117 M10K (105), 140.8 MHz (121.2).
    On the way from 93 MHz: the tap mask at L4 read through a RAM's
    output register (`b_use`, absorbed into an MLAB: now `ramstyle
    "logic"` and a register), the line RAM's output into the way choice,
    the queue's RAM output into the pop. With the line RAM of the pair
    buffer as an MLAB Quartus built it from 2,048 registers (3,854 ALMs);
    once everything that reads it at L1 was registered, an M10K.
  - Verilator checks: an allocation of a line already in its set's tags,
    of a busy way, and a pair that reads all four ways of a set and
    misses a fifth line. `sim/tex_cache` `make check` adds pairs with
    four lines in one set and uneven fill latency (`+jit`).
- **Two stages a clock** (2026-11-17, `BUDGET.md`, "Two textures a
  clock"). The pass generator issues a row's passes on two paths at
  once, path 0 stage 0's (an empty pass for a row without stage 0, so
  every row goes through it in order) and path 1 stage 1's, one a clock
  on each (a trilinear stage takes two). Each path has its own tap
  units, decoders and filters, and a join FIFO of 64 rows in front of
  the texture environments. Two builds, both bit-exact:
  - two caches (the default): a `tex_cache` per path (queues of 512 and
    256 pairs), both at the core's clock; their fills share the unit's
    memory port, taken in turn, the beats sent back by a FIFO of
    one-bit names;
  - one cache read twice a clock (`PND_TEX_DP`, `tex_cache_dp`): groups
    of both paths' passes, sixteen taps, sixteen copies of the tags,
    one set of data banks read at clk_2x (200 MHz, `tex_ram_dp`: half A
    in the first half of the core's clock, half B in the second). A
    group whose halves read a common set goes in as two, so a set never
    needs more than four lines of a group.

- Texels: `tex_decode` (eight per clock; P8 palettes not loaded yet),
  `bilinear` (nearest has zero weights), a trilinear lerp every pass
  takes (weight 0 without a second level), then `texenv` per lane and
  stage (146 MHz, 521 ALMs and 5 DSP each). Two lerps with the same
  weight share one DSP block (`lerp8x2.sv`: (|d1| << 16 | |d0|) × f,
  each half below 2^16): six blocks per bilinear filter, four for the
  trilinear lerps of both lanes.

### 3.7 Texture environment, fog, alpha test, tile buffer (§9.9, §9.10)

TexEnv is a table-driven combine of mul8 and lerp8 (3 stages), fog a
lerp8 (2 stages), alpha test a compare. The tile buffer holds 32 × 32 × 4
samples × 64 bits (color + Z/stencil) = 32 KB, double-buffered, in M10K.

**Organization decided by measurement (2026-10-25, `TIMING_LOG.md`).**
The first design had eight sample lanes, each a complete per-sample
read-modify-write pipeline with its own blender (`rtl/tile/tile_lane.sv`,
bit-exact, 140 MHz, about 1,050 ALMs per lane, so 8,400 ALMs for eight).
The model then measured, at 1024 × 768: written pixels carry 3.85 to 3.98
covered samples each, and of all pixel writes only 0 to 1.3 % are
blended pixels whose covered samples hold different stored colors. So
the tile buffer is built as **two pixel lanes**, one per pixel of a
clock (x parity), each holding 512 pixels × 4 samples in one wide bank
pair (2 samples since SPEC D29, 2026-11-17):

- the stencil and depth tests run on the samples in parallel
  (cheap: two compares and three candidate stencil results each);
- the blend datapath (factors, the equation, divide by 255, select,
  color mask) runs once per pixel and its result is written to every
  covered sample that passed; the equation's sign goes onto the factors,
  so each channel is one sum of two products, src × fs + dst × fd, in
  one DSP block (first built with eight 8×8 products in ALMs);
- a pixel whose covered samples hold different colors is detected after
  the read and expanded into one blend job per sample; the input stalls
  for the extra cycles (measured cost: at most 3 × 1.3 % of the lane's
  cycles);
- a pixel read again within the loop latency waits at the head of the
  input queue (the hazard check of the sample lane, per pixel).

Load at 60 fps and 100 MHz: 0.86 to 1.28 pixel writes per clock against
two lanes (43 to 64 %), the same headroom the eight sample lanes had.
**Built and measured** (`rtl/tile/tile_pixel_lane.sv`): 143 MHz, about
2,180 ALMs and 26 M10K per lane, bit-exact; two lanes 4,360 ALMs instead
of 8,400. The per-sample code of
`tile_lane.sv` (tests, blend arithmetic, queue, slot table) carries
over.

### 3.8 Resolve and load (§9.12, §4.3)

Two pixels per clock: 8 samples read from the color banks, two 4-sample
averages (three adds and a shift each), one 64-bit write beat. Load is
the inverse. Both run on the second tile buffer while the first is
being rendered.

**As built** (2026-10-26): two tile buffers ([`CORE.md`](CORE.md) §4), no sweep.
The banks of each lane are 1,024 entries deep, address bit 9 picks the
buffer, and a third RAM of 1,024 × 10 bits per lane holds each entry's
generation, compared before the data register; an older generation reads
as the buffer's start value. A tile's end costs nothing, and its start
costs nothing in the lanes. The resolve takes the bank's read port for a
clock between pixels (both lanes together, not while either lane's
expander holds now or in the next clock) and averages the entry two clocks
later. It starts once the stepper holds none of the tile's records, every
pixel of the tile is written and the write engine is free. Quake II frame
150 at 1024 × 768: 3,901,478 -> 3,357,139 clocks, the golden scenes 16 to
31 % fewer clocks; the state-slot waits that the tile-end drains used to
hide are now the largest idle time of the front end.

Which clocks the resolve takes (2026-10-28, change F of `BUDGET.md`): it
used to read one entry a clock from start to end, 512 clocks of a whole
tile in which neither lane takes a pixel; behind them the lane FIFOs fill
and the stepper stalls on credits. It now reads where a lane clock costs
nothing: always when neither lane has a pixel, and otherwise unless the
lanes are behind (32 pixels in a lane FIFO) or the sequencer waits for the
last pixels of a state slot. It does not yield at all when something waits
for it (the next tile's buffer, a load or clear sweep, the frame's end).
The decision is a register, from the lanes' registered head flags and the
FIFO counts. Yielding to every pixel instead helped Descent as much but
cost Quake II up to 0.8 %: there the lanes have room, and a resolve kept
waiting became urgent and blocked them all at once. Most credit stalls are
not the lanes' at all: the credits are held in the texture path ahead of
the lane FIFOs, behind the texture cache (Quake II 620: 175 k of 178 k
clocks).

**Before** (2026-10-25): one tile buffer, swept once per tile. At a
tile's end the renderer only drains; the tile waits in the lanes while
the next tile's table entry, first record and state snapshot are read.
If the next tile needs no load (its first record is a color clear of the
whole tile with a full color mask, or the frame carries `DISCARD`, SPEC
§4.3, D18), one sweep over the 512 entries reads each entry for the
resolve and then writes the new tile's start value, which is the same
in every entry: the fresh tile (color 0, depth 0xFFFFFF, stencil 0)
merged with that clear. Otherwise the resolve runs alone and the tile is
loaded. The resolve streams into a 512-entry FIFO that a write engine of
its own (DDR arbiter master 6) empties a row burst at a time while the
sequencer goes on; the next sweep waits for it (the FIFO holds one
tile; up to 2.5 % of a golden scene's frame). What stays in series per
tile: the drain at its end and the sweep (528 clocks for 32 × 32). The
game traces decide how far this reaches: Descent clears color every
frame (17,213 of 17,213 frames), Yamagi Quake II only depth (2,623 of
2,623 frames, `gl_clear` 0), which `DISCARD` covers: its depth clear
starts the tile in the same sweep.

## 4. The DDR port

The MiSTer framework exposes one 64-bit Avalon burst port to the core,
clocked by the core, plus the scaler's own ports. **Measured on the
device with probe 1 (`TIMING_LOG.md`, 2026-10-25):** the port is full
duplex. At 100 MHz it sustains 784 MB/s of sequential writes, 796 MB/s
of reads with four bursts in flight, and both together, 1,065 MB/s
combined with alternating 32-beat bursts. The idle read latency is 13 to
14 clocks. Random 32-beat reads run as fast as sequential ones. The
scaler reading a 1080p framebuffer on its own port and the ARM running
change the figures by under 1 %.

Pinedra's traffic per frame at 60 Hz against that:

| Stream | direction | 1024 × 768 | 1920 × 1080 |
|---|---|---|---|
| resolve write | W | 190 MB/s | 500 MB/s |
| tile color load (skipped after a full clear) | R | 0 to 190 MB/s | 0 to 500 MB/s |
| bin records write + read (Quake II, ≈ 10 k × 200 B) | W + R | ≈ 125 + 125 MB/s | ≈ 125 + 125 MB/s |
| vertex ring read (Quake II peak 750 kB) | R | 45 MB/s | 45 MB/s |
| texture misses (16 KB cache, measured 2026-10-25) | R | 25 to 150 MB/s | 50 to 300 MB/s (estimate) |
| analog scanout (CORE.md §7: 640 pixels per line, 15 or 31 kHz) | R | 40 to 80 MB/s | 40 to 80 MB/s |
| **write side / read side** | | **≈ 315 / 260 to 590 MB/s** | **≈ 625 / 310 to 1,050 MB/s** |

1024 × 768 uses under half of the write side and at most three quarters
of the read side. 1080p60 with the tile load skipped uses 80 % of the
write side and up to 65 % of the read side, so it fits one port too;
only a 1080p frame that loads its tiles would saturate the read side;
with `DISCARD` after every swap (§3.8) no game frame loads. The decisions this
settles:

- **One port.** No second port; the framework's DDR plumbing stays as
  upstream has it. (The ES2 profile's core has a second one for its texture
  reads, `core_top`'s `TEXPORT`.)
- **Bin records keep the model's 200-byte layout** (SPEC §9.4); the
  triangle-table variant is not needed for bandwidth.
- **The DDR arbiter keeps at least four read bursts in flight** and
  issues record reads as 32-beat bursts: one burst at a time is
  latency-bound (275 MB/s at 8 beats, 645 at 64). Resolve writes go out
  as 32-beat bursts; 64-beat alternation gains 1.5 % and costs 26 %
  waitrequest.
- **A texture miss costs about 22 clocks** for a 64-byte block (14 of
  latency plus 8 beats), which sizes the texture pipe's miss queue.

## 5. Closure workflow

The predecessor's lesson is that the 20,000-path flood report proves
nothing and that a seed can hide a structural problem for one build.
The workflow therefore proves modules in isolation first.

**Probe harness.** `rtl/probe/fmax/probe_harness.sv` wraps any module
with registered inputs fed from an LFSR and an XOR-reduced output, so
the fitter cannot sweep logic away; `tools/probe/fmax_build.sh` builds
the DUTs of `rtl/probe/fmax/duts.txt` alone on a build box (eight in parallel,
7 ns constraint, retiming off) and `tools/probe/fmax_summary.py`
tabulates Fmax, the worst path's logic levels and cell/route split, and
the ALM/DSP/M10K/MLAB count. A module passes when Fmax ≥
120 MHz on seed 1 (20 % margin for the integration penalty) and no
path has more than 6 logic levels. Results are logged in
`doc/TIMING_LOG.md` with the commit hash, so a regression is visible.

**Speed first.** Making the GPU as fast as possible weighs more than the 20 % a block alone is
asked for, and finding a working seed may take whole nights. So the 20 % is a warning, not a gate: a block that makes the GPU faster may go in with less margin
alone when the integration build closes, with seed sweeps over whole nights if need be. What
cannot be swept away stays: a block's own limit (an M10K's 240 MHz, a DSP's 226 MHz), and a
path that fails by more than seeds move (TIMING_LOG.md has the spread a seed gives).

**Probe campaign, before the stage RTL is frozen** (the first RTL work
items of the project, in order):

1. The DDR port — **done 2026-10-25, `TIMING_LOG.md`**: a traffic
   generator (`rtl/probe/ddr_probe.sv`) in a minimal MiSTer core
   (`fpga/`), measured on the device under sequential, alternating and
   random traffic at 8 to 64 beats with the scaler at four framebuffer
   sizes. Result: full duplex, ≈ 785 MB/s per direction, 14 clocks
   latency; one port suffices (§4). The framework glue it produced is
   the core's real DDR interface.
2. Carry chains — **done 2026-10-25** (`TIMING_LOG.md`, `rtl/probe/fmax/`):
   adders up to 64 bits, compares, mux-plus-add, six LUT levels; §1
   carries the numbers.
3. DSP shapes — **done 2026-10-25**: 27×27, 18×18, 3 × 9×9, 32×32 with
   and without pipeline register, MAC, mul8, lerp8. Learned rule 4: a
   product lands in a register and nothing else.
4. M10K — **done 2026-10-25**: registered reads, the 4096×64 bank, the
   RMW loop with bypass, the 8-bank crossbar, MLAB inference.
5. The binary32 unit — **done 2026-10-25**: `rtl/setup/f32_mul.sv` 180 MHz,
   `f32_add.sv` 154 MHz, both bit-exact.
6. The reciprocal pipeline — **done 2026-10-25**: `rtl/interp/recip27.sv`,
   143 MHz, bit-exact (`TIMING_LOG.md`).
7. The quad walker — **done 2026-10-25**: `rtl/raster/quad_coverage.sv`,
   138 MHz after three builds, bit-exact; the two failed builds became
   the fan-out and setup-pipelining lessons in the log.
8. The bilinear filter — **done 2026-10-25**: `rtl/texture/bilinear.sv`,
   152 MHz, 1,491 ALMs and no DSP (one inferred product per block is the
   rule, so color math lives in ALMs), bit-exact.

**The campaign is complete.** Every stage of §3 now rests on a measured
number, and four modules exist as bit-exact RTL. Integration starts with
the interpolators (§3.5) around the reciprocal, then the tile buffer
(§3.7) and the texture cache (§3.6) around the filter.

**Integration.** Stages are integrated in pipeline order, each
integration build probed the same way; the acceptance criterion for the
whole core is **Fmax ≥ 100 MHz with zero live negative paths on at most
three seeds**, where "live" is classified per endpoint as the
predecessor's `sta_probe` did (dead classes are documented in the QSF
with their proof, as there). If a build needs more than three seeds, the
worst cone is redesigned; seeds are not a tool for closing timing.

**Device acceptance** stays what the predecessor learned the hard way:
STA-clean is not enough. Every build with a new placement is run on the
DE10-Nano through the golden scenes and the 19 game frames (BUDGET.md,
the memory model; about five minutes for all), and its HDMI output is
checked: the framework's video PLL reconfiguration is untimed upstream
and failed on marginal placements in the predecessor (the right timing
at a wrong pixel clock, which the LG C1 refused as "Invalid Format").
`tools/core/device_session.sh` runs `tools/core/hdmi_check.py` after
every load: it reads the ADV7513 transmitter over I2C (TMDS PLL lock) and
measures the refresh rate it sends against the HPS clock; a rate outside
23 to 76 Hz fails the session. Until 2026-10-28 the check was a look at
the C1 for every build, pre-filtered by a `pll_hdmi` setup margin of at
least 0.41 ns. That margin does not predict the failure here: seeds at
−0.201 and +0.338 ns showed the picture (the predecessor failed at
+0.238 and +0.382), and none of 16 seeds of one sweep failed. Among the
seeds that pass every clock the one with the larger `pll_hdmi` margin is
still preferred. The device tooling (golden suite, fbshot, sta_probe,
psweep lanes) moves into this repository with the RTL.

## 6. What this costs and what it buys

Honest pipelining at 100 MHz costs registers: a rough count over §3 is
3,000 to 4,000 pipeline registers more than a 62.5 MHz design, about
1,000 ALMs, and one more M10K bank set for the depth look-ahead. It buys
a 60 % higher clock on the same rasterizer and texture unit, which is the
difference between 800 × 600 and 1024 × 768 at 60 fps for both games
(SPEC §10), and it buys predictability: a core whose closure does not
depend on a seed can be changed without a sweep, which the predecessor
could not.
