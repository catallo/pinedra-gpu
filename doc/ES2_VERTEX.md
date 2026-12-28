# Vertex programs on the ES2 core

Built: in the models, in RTL (core level 11) and in the driver, where the path is on by default. Not in a release yet. §1 to §6 were
written before the RTL: what it is for, what it changes, what it may cost and what had to hold. §7 has the steps, §8 to §11 the results.
Measured 2026-12-23 on a DE10-Nano with the released core (level 10, 125 MHz) unless another source is named.

## 1. Why

The driver computes vertices and culls triangles on one ARM core. The GPU is idle for most of the frame.

| | Frame | GPU draws | Driver time in draws the GPU could take | Frame without those draws |
|---|---|---|---|---|
| Celeste, title | 26.4 ms | 6.2 ms | 22.1 of 25.0 ms | 16.7 ms (the game's 60 Hz) |
| Celeste, chapter select | 30 ms | 5.7 ms | 15.8 of 28.8 ms | 16.7 ms (the same) |
| Neverball, first level | 14.9 ms | 8.9 ms | about 12.5 of 15 ms | 5.8 ms |
| Celeste, six rooms of chapters 1 and 3 | | | none of 1.6 to 3.2 ms | |

"Could take" means: vertex and index buffers unchanged for two pictures, and no triangle that needs clipping. The last
column leaves out all draws with unchanged buffers, clipped ones too: a limit, not a forecast. Games that write their
vertices anew each frame (Celeste's rooms, most 2D) gain nothing.

What does not work, measured before: the GPU culling triangles whose vertices the ARM still computes (1 to 2 ms slower), and
smaller pieces of a draw on the ARM (5 to 9 ms slower).

## 2. What changes for a program

Nothing. The driver takes this path for a draw if all of these hold, and the old one otherwise:

- a core of level 11 or later;
- vertex and index buffers with the same generation for two pictures (`mf_store.gen`; in larger buffers that of the 4 KB pages the draw
  reads, so a change elsewhere in the buffer does not count);
- a vertex program that fits §3, whose clip position is a matrix times at most 8 components of attributes plus a constant. The
  compiler finds this out from the program (`affine()` in `mf_compile.c`);
- a box around the positions that is inside all clip planes, or the guard band at the sides. From the clip positions of the box's
  middle and one more point for each component come the slopes of each plane, and from them the least and the most in each box.
  Boxes that are wholly beyond a plane are left out.

Boxes are kept with the buffers. Share of the triangles with unchanged buffers whose box passes:

| One box for | Title | Chapter select | Neverball |
|---|---|---|---|
| the draw | 100 % | 0 to 13 % | 87 % |
| 1,024 triangles | 100 % | 54 to 63 % | 87 % |
| 256 triangles | 100 % | 72 % | 87 % |
| 64 triangles | 100 % | 87 % | 87 % |

So 256 triangles a box, and neighbours that pass go as one draw. Where a box fails, the ARM draws those 256, in their place in
the order. It takes the whole draw if more than half of the boxes fail, and strips and fans if one does. The two paths
round differently, so an edge between them can differ by 1/256 pixel or so (§6).

## 3. The packet and the program

[`SPEC_ES2.md`](SPEC_ES2.md) §4.1 has the packet `VERTS`. `vtx_fetch`, `setup_unit` and `binner` stay as they are: a `DRAW` reads the result as it
reads the ARM's vertices today.

The driver (`mf_verts.c`) copies an unchanged buffer into the GPU's memory once, each vertex once and only the components that
the program reads, as f24: so the core needs no vertex formats. `mf_compile.c` makes the program from the vertex shader for the
varyings of one fragment program, and adds the division by w and the viewport.

Celeste's vertex programs have 9 or 10 TGSI instructions; written by hand for this core about 16, with division and viewport.

## 4. In the core

The vertex unit takes the whole shader core between two records of a tile, or while no frame is drawn: the renderer finishes the
quads it has, hands over, forgets what the program banks hold and goes on after the batch. This costs the programs' reload, once or
twice a frame for each `VERTS`. The alternative, a fifth state slot beside the pixels', touches the slot number everywhere and shares
the banks.

As built (`rtl/es2/vert_unit.sv`, states `S_VWAIT` and `S_VRUN` of `rtl/es2/tile_renderer.sv`):

- `vert_in` asks for four vertices in one burst and makes a register of every one or two words. They go through the queue of
  `quad_inputs`, each for one pixel of a row. So an input register begins with 8 bytes, which the packet says ([`SPEC_ES2.md`](SPEC_ES2.md) §4.1).
- The program is loaded by the loader of the pixels' programs, at the start of the banks, up to 1,024 instructions.
- `vert_out` keeps the results by quad, output and row, converts two components a clock and writes through the FIFO and the write
  engine of the tile's resolve.
- `cmd_proc` goes on behind a `VERTS`. A `DRAW`, a `FENCE`, a frame's end and the words of the next `VERTS` wait until it is done.

| Block | What | ALMs (estimate) |
|---|---|---|
| `cmd_proc` | the packet and its registers | 120 |
| `vert_in` | a linear burst reader, four vertices turned into rows of a quad | 200 |
| `sh_core`'s input | a choice between `quad_inputs` and `vert_in`, 192 bits | 110 |
| handover | drain, hand over, load program and uniforms, forget the banks | 240 |
| `vert_out` | results by quad and output in 5 memory blocks, the writer | 250 |
| conversion | f24 to S14.8, U24 and binary32, one component a clock | 130 |
| **All** | | **1,050 (900 to 1,400)** |

These are estimates from the sizes of like modules (`vtx_fetch` 296, `tile_fetch` 592, `sh_banks` 110 each), not from
synthesis. No DSP blocks. Memory blocks: 536 of 553 are in use, so 5 fit.

(A seed that "meets 125 MHz" in this document meets every corner of an analysis that takes the core clock as 100 MHz, as `Pinedra.sdc`
does for `PND_CLK125`.)

Room: with the smaller PLL block (`fpga/own/ip/pll_one.sh`) five seeds take 38,862 to 40,983 of 41,910 ALMs, and three of the
five meet 125 MHz, the best by 0.080 ns. Without it four of five did, the best by 0.082 ns. The device has the ALMs; whether it
still meets 125 MHz only a build can say.

## 5. Time

The title's frame, 31,900 triangles and 38,500 vertices, in the simulation of the whole core (`sim/es2_top`, 125 MHz, one frame
after the other), and the vertex programs by calculation:

| | All triangles sent | The same, varyings read only for those that are drawn |
|---|---|---|
| Vertex programs: 9,640 quads of 16 instructions, two clocks each (calculated) | 2.5 ms | 2.5 ms |
| Fetch, setup, culling and binning (simulated) | 12.7 ms | 9.4 ms (lower bound: vertices of 16 bytes) |
| Together, beside the drawing of the frame before | **15.2 ms** | **11.9 ms** |

Measured with the unit in RTL (step 2 of §7), each vertex 40 bytes in, 32 out, 16 instructions: 13.6 ms for the front end, vertex
programs included; 13.8 ms from one frame to the next with the drawing of the frame before beside it. The vertex programs take the 2.6 ms
above. The rest is 1.8 ms shorter than in the table: `vtx_fetch` read the next 32 indices only when all vertex reads had come back, and
now asks for them behind those reads.

The two large draws of the frame do not overlap yet: a draw of 57 indices between them waits for `vtx_fetch`, and the second
`VERTS` stands behind it. Up to 1.9 ms more could be had there.

Before that, by calculation: Drawing takes 4 to 6 ms and gives up the shader core for the 2.5 ms: no limit here. The front end is. 15.2 ms leaves 1.5 ms of a
60 Hz frame, too little to rely on. The second column needs a change in `vtx_fetch` and `setup_unit` (read x, y, z first, the
varyings when the triangle has passed), which is not in §4's estimate. A cheaper help: the driver leaves out boxes that are
outside the view or whose triangles all face away.

Memory traffic for that frame: 1.5 MB read and 1.2 MB written by the vertex unit, 3.2 MB read by `vtx_fetch`: 5.9 MB, 350 MB/s at
60 frames a second.

## 6. Precision

The shader core has 17 significant bits. Against the driver's binary32:

- Celeste's vertices on a 320 x 180 screen: 99.95 % within 1/256 pixel, the worst 0.016 pixel off; depth 2 to 7 millionths of the
  range off on average, the worst 0.00011.
- The driver's 62 scenes with vertex programs in 17 bits: none visibly different; `cube` has 0.02 % of its pixels more than 16
  levels off.
- Three game frames with that error added to every vertex: 0.02 to 0.05 % of the pixels more than 16 levels off, 0.07 to 0.15 %
  with four times the error.
- Not looked at: screens wider than 640. At x = 1,920 an f24 has steps of 1/64 pixel.

A draw that must match another's depth exactly (`GL_EQUAL`, several passes) has to take the same path as the other. The driver notes
which bytes of the vertex buffers each draw that writes depth reads (`mf_equal_note()`). A draw with `GL_EQUAL` is the ARM's and marks its
own bytes, and draws that read marked bytes are the ARM's from then on; the others stay with the GPU. The frame of the first such draw can
be wrong. If no draw of that picture wrote depth from the same bytes, nothing says which draws have to agree, and all of the context's
vertices are the ARM's from there on, until no such draw has come for 240 pictures (twice as many each time it happens again). Several passes with `GL_LEQUAL` are not looked for.

Several passes over a level are the exception (`PND_ES2_PASSES`, on by default): its vertices stay the same, its list of triangles is
new in every picture, and later passes want the depth of the first. The ARM calculates the positions once and leaves out the triangles
that reach no pixel. For each pass it copies the remaining vertices' attributes behind these positions, and a program without the
position's instructions makes the varyings. All passes, and draws that stay with the ARM, have the same numbers, so `GL_EQUAL` holds
between them.

The depths keep their 24 bits, though the shader core has 17: each vertex gets how far it is behind the draw's nearest one, and that
one's depth is the draw's polygon offset, which the core adds in binary32. Up to 2^17 steps apart, that is exact. Draws that reach
further, or have a polygon offset of their own, stay with the ARM in all passes. (Rounded depths, tried first, were wrong in either
direction: OpenCE's level is within the last 4,000 of the 2^24 steps, and a step of 17 bits is 128 there.) The core's setup takes about
160 clocks more for a triangle with an offset. In two pictures of OpenCE at 640 x 480, simulated with offsets on 7,200 and 7,500
triangles, a picture took 0.2 % longer, as the setup of one runs while the one before is drawn. x and y are rounded to 17 bits, which
changes them only from 512 pixels on.

The driver on the C model, with this path against without:

- the 62 scenes, drawn from buffer objects: 55 have draws with the GPU's vertices, 789 in all. The most pixels off by more than 16
  levels has `cube`, 0.02 %;
- 36 pictures of a landscape with a moving camera, where draws are shared between the GPU and the ARM (`tests/verts.c`): at most
  0.02 %.

Lost on this path at first: fragment programs chosen by the values of a draw's vertices, for white sprites, coordinates that stay inside
a texture, and areas of one colour (§9 has what the driver does about it now). Those draws took the general program, with more work for each pixel. On the DE10-Nano, with the
vertex programs computed by the C model on the ARM and everything else drawn by the core of level 10, that is 0.3 to 0.4 ms of the GPU's
time a frame (title 6.4 against 6.0 ms, chapter select 6.0 against 5.7, Neverball 9.3 against 8.9), and Neverball's picture looks the same.

## 7. The order of work, and when to stop

1. *Done, and within the limits (§8):* the packet in the Python and the C model, the path in the driver. The 62 scenes must stay within §6. On the
   DE10-Nano, with the vertices left out as in §1's last column, the driver's own part (boxes, packets) must stay under 2 ms.
2. *Done, and within the limit (§5):* the vertex unit in RTL against the model, and the title's frame in `sim/es2_top`: at most 14 ms for the front end. If it takes
   longer, the change to `vtx_fetch` comes first.
3. *Done, and within the limits (§9):* synthesis: at most 1,400 ALMs more. Five seeds: at least two meet 125 MHz.
4. *Done, and within the limits (§9), but Neverball is slower:* on the DE10-Nano: the title in at most 18 ms a frame, and no picture that
   differs beyond §6. (Neverball since: §9.)

If a step fails and has no cheap repair, the work stops there.

## 8. The driver's part on the DE10-Nano

2026-12-23, core of level 10, a driver that does all of the path's work and then leaves the packets `VERTS` and their `DRAW` out. So the
frame times have the driver's cost in them, but not what the GPU would need for these vertices and triangles (§5): a limit, not a
forecast. "Own" is the look-up of programs and buffers, the boxes, uniforms and packets, for all draws, also those it then refuses.

| | Own, mean (most over 32 pictures) | Frame, path off | Frame, packets left out |
|---|---|---|---|
| Celeste, title | 0.71 ms (0.91) | 26.9 ms | 16.7 ms (the game's 60 Hz) |
| Celeste, chapter select | 0.75 ms (0.96) | 30.4 ms | 18.0 ms |
| Neverball, 640 x 480 | 1.47 ms (1.76) | 17.0 ms | 12.6 ms |

- Copies are made while a scene loads, none in the title or the chapter select once they stand. The longest took 60 ms, once.
- At 1,024 x 768 Neverball gains little: the GPU's drawing, 20.4 ms, is the limit there.
- Chapter select keeps one draw of 10,595 triangles on the ARM, 10 ms, because over half of its boxes are across a plane. Giving the
  GPU the other boxes of it is slower: 19.4 ms a frame. So the limit of one half stays.
- Neverball (an older build than §1's) keeps 41 draws of 2,320 triangles on the ARM, 5 ms: their programs read 5 input registers, and the
  packet had room for 4 then. It has room for 8 now.

## 9. The core of level 11: synthesis and the DE10-Nano

2026-12-23. Synthesis, worst slack at 125 MHz and ALMs of 41,910:

| Seed | Vertex unit alone | With `tex_cache` and `cmd_proc` made smaller | And `tex_request` |
|---|---|---|---|
| 11 | +0.053 ns, 41,320 | -0.128 ns, 38,597 | -0.294 ns, 38,516 |
| 6 | -0.094 ns, 41,376 | +0.013 ns, 38,652 | +0.056 ns, 38,539 |
| 9 | -0.132 ns, 41,361 | +0.082 ns, 38,589 | -0.029 ns, 38,522 |
| 3 | -0.401 ns, 41,404 | -0.140 ns, 38,640 | +0.058 ns, 38,551 |
| 4 | stopped after an hour in routing | -0.106 ns, 38,693 | +0.087 ns, 38,540 |

The rest is measured with the second column's seed 9.

Pictures: the 62 scenes and 33 of the 36 with the camera equal the C model's in every byte with `PND_ES2_VERTS=2`. The other three are one
level off in one to three pixels, and just as much with the path off. Against the ARM's vertices at most 0.021 % of a picture's pixels are
more than 16 levels off.

Time for a frame, one run each, the mean:

| | Path off | `PND_ES2_VERTS=1` |
|---|---|---|
| Celeste, title | 26.9 ms | 17.6 ms |
| Celeste, chapter select | 29.8 ms | 19.0 ms |
| Neverball, 640 x 480 | 15.7 ms (GPU 9.0) | 16.2 ms (GPU 16.2) |
| Neverball, 1,024 x 768 | 20.6 ms (GPU 20.4) | 34.7 ms (GPU 34.7) |

Neverball lost in the pixels, not in the vertices. One frame of each kind in `sim/es2_top`, one frame after the other: 1.51 and 2.68
million clocks for about the same quads (195,900 and 197,400 in two frames), of which the vertex programs have 0.1 million. The draws'
pixel programs are the general ones: 36 draws of 2,300 triangles send 4 varyings instead of 2, and the core's pixel side is full five
times as long. `mf_context.c` takes lighter programs where the vertices' values allow it (a colour that is white all over, coordinates
that need no wrapping, a texture that is one colour where it is read), and the values of vertices that the GPU makes it does not see.

*Done since:* `mf_still_reach()` bounds a varying that is a matrix times inputs plus a constant, as `mf_still_ways()` bounds the position:
from the least and the most of each input in the draw, without looking at a vertex. Where q is 1, or s and t stay within the texture, the
draw gets the lighter program. A draw of up to 256 triangles whose texture is one colour in places stays with the ARM, which can tell the
triangles that need not read it. With the same core, one run each:

| | Path off | `PND_ES2_VERTS=1` |
|---|---|---|
| Neverball, 640 x 480 | 15.7 ms (GPU 8.9) | 13.9 ms (GPU 10.1) |
| Neverball, 1,024 x 768 | 20.4 ms (GPU 20.4) | 21.5 ms (GPU 21.5) |

Pictures: the 62 scenes equal the C model's in every byte, 51 of 60 with the camera, the others one level off in at most 17 pixels, with the
path off as well.

glmark2-es2's score (32 scenes, no vertical sync, driver thread on, 2 or 3 s a scene) does not change:

| | Path off | `PND_ES2_VERTS=1` |
|---|---|---|
| 640 x 480 | 222 | 222 |
| 800 x 600 | 171 | 170 |
| 1,920 x 1,080 | 76 | 76 |

The path is used there (`build`, `shading`, `bump high-poly`: nearly every draw), and it moves the limit without gaining time: with it off
the GPU is never waited for, with it on the program waits for nearly the whole frame. 640 x 480, 125 MHz:

| | Path off, each vertex shaded as often as it comes (`PND_ES2_DEDUP=0`) | Path off | Path on, of which waited for the GPU |
|---|---|---|---|
| `build`, vertex buffers | 10.3 ms | 2.9 ms | 2.7 ms, 2.4 ms |
| `shading`, gouraud | 19.8 ms | 5.6 ms | 5.6 ms, 5.3 ms |
| `bump`, high-poly | 53.7 ms | 14.4 ms | 15.9 ms, 15.5 ms |

glmark2 draws without indices, and since #46 the driver shades each different vertex once: that took most of the vertices' time already.
What is left on the ARM takes about as long as the GPU's front end needs to fetch, set up and cull all triangles.
The core of level 10 has 76 at 1,920 x 1,080 too; without the driver thread both have 79.

*The path is on by default* (decided 2026-12-23) with a core of level 11, in pictures of less than 1,024 x 768 pixels (since 2026-12-24).
`PND_ES2_VERTS=0` turns it off, 1 turns it on in pictures of any size. In large pictures the pixels take the GPU the whole frame and its work
on vertices comes on top. The size is that of the last picture shown.

Until 2026-12-24 the path ran only with `PND_ES2_STATS=1`: the driver counted its pictures in the statistics' code alone, and the path waits
for a buffer to stay unchanged for two pictures. Times above that were measured without the statistics are times without the path.
`PND_ES2_SCALER=1`, with which Celeste is started, turned the path off as well; the two work together now.

Measured after these fixes, the build of seed 4, 125 MHz. "Release" is the core of level 10 with its driver. Neverball: without statistics,
20 s a run. Celeste: `PND_ES2_SCALER=1`, the statistics summed by a filter and not written to a disk; two DE10-Nanos, the release on one:

| | Release | Path off | Default |
|---|---|---|---|
| Celeste, title | 26.4 ms | 26.4, 26.2 ms | 16.7, 16.7 ms (the game's 60 Hz) |
| Celeste, chapter select | 30.1 ms | 29.8, 29.7 ms | 18.4, 19.4 ms |
| Neverball, 640 x 480 | 14.5 ms | 14.1 ms | 13.5 ms |
| Neverball, 1,024 x 768 | 20.5 ms | 19.3 ms | 19.3 ms (the path is off) |
| glmark2, 640 x 480 | 225 | 231 | 229 |
| glmark2, 800 x 600 | 173 | 178 | 177 |
| glmark2, 1,920 x 1,080 | 78 | 82 | the path is off; with it 81 |

glmark2 ran its 32 default scenes for 3 s each, one run a size; the path does not move its score. At 1,024 x 768 Neverball with
`PND_ES2_VERTS=1` took 20.5 ms where the default took 19.4 (the other DE10-Nano).

A program may also end with a selection on its own w, `w != 0 ? position : vec4(0, 0, 0, -1)`, as OpenCE's do (`mf_prog.guard`). Inside all
planes w is more than 0, so the selection takes the position there and the boxes hold. Of the 29 vertex programs of two of OpenCE's scenes
this lets the 16 without indexed constants through; the other 13 are the skinned models'.

## 10. Triangles that are not seen

One frame of each game, dumped on the DE10-Nano, the vertices shaded by the model (Celeste's title without its draw of 10,595 triangles):

| Of the triangles sent | Facing away | Outside the screen | Between pixel centres | Left |
|---|---|---|---|---|
| Celeste, title (20,596) | 46 % | 29 % | 19 % | 6 % |
| Neverball (8,618) | 48 % | 1 % | 10 % | 41 % |

*Done:* `mf_still_ways()` leaves out boxes beyond a side of the viewport; before, only those beyond the guard band. By calculation 52 % of the
title's triangles above. On the DE10-Nano the title takes 16.7 ms (the game's 60 Hz) instead of 17.6 and no longer waits for the GPU (7.9 ms
before), chapter select 18.5 instead of 19.0; Neverball stays at 34.7. The 62 scenes and the camera are within §6.

*Not worth it:* boxes whose triangles all face away (a cone round their normals). In the draw's order 1 % of the title's and 6 % of Neverball's
triangles; sorted by their normals 12 % of the title's, but then the boxes are large and the test against the screen finds 15 % instead of 52 %.

## 11. Tried and left out: triangles dropped before their vertices are read

A fetch unit that read x and y of every corner first, 8 bytes each, and whole vertices only of the triangles that are drawn. In
`sim/es2_top` glmark2's `build` and `bump` high-poly took 19 % and 29 % less time. On the DE10-Nano, 640 x 480, the score was 222 against
226 without the unit:

| | Without | With |
|---|---|---|
| `build`, vertex buffers | 2.98 ms | 2.94 ms |
| `shading`, gouraud | 5.54 ms | 5.79 ms |
| `bump`, high-poly | 15.19 ms | 14.76 ms |

The bench took one clock for a read command. If a command costs 8 to 10 clocks (`+cmd=`), it gives about the device's times for both cores: a
short read then costs as much as a whole vertex, and the first pass saves nothing. That cost is inferred from these times, not measured at the
port. Two of the five seeds were 1.1 and 3.5 ns short of 125 MHz, one met it by 0.016 ns, at 41,100 to 41,200 ALMs.

What would be needed is fewer commands: with 16 lines of four vertices kept, 8 to 23 % of the corners would need a read. Not built: only
scenes that wait for the front end gain, and the device is nearly full.

## 12. Clears behind the draw's registers

The core reads a draw's state, 57 words, again in a tile whenever the state changes there. A clear had a state of its own, so a scene of one
draw had two for each tile. The driver now keeps a clear back until the next draw's registers are written (`put_clear()` in `mf_context.c`);
where they suit it both have one state, and two clears of the same area become one. A target without alpha keeps two: its draws may not
write alpha, its clears do. On the DE10-Nano at 1,920 x 1,080, two runs each:

| | Before | After |
|---|---|---|
| `build`, vertex buffers | 3.55, 3.48 ms | 3.40, 3.42 ms |
| `shading`, gouraud | 6.79, 6.77 ms | 6.66, 6.63 ms |
| `texture`, linear | 4.75, 4.76 ms | 4.45, 4.41 ms |
| `conditionals`, 0 steps | 6.00, 6.01 ms | 5.87, 5.83 ms |

Neverball stays within the spread of its runs. Its frame at 1,024 x 768 reads a state about 2,500 times, 18 % of the frame in the simulation.
Two ways to save them were measured and left out:

- Draws in another order: a tile sees nearly each of its states once already. With all draws that write depth sorted by state, 3,847 changes over
  all tiles would remain of 3,886.
- Snapshots without texture units 2 to 7, 30 words for 57: 2.2 % for Neverball at most, nothing for the others.

## 13. Records with planes of two words

A plane was three words of 48 bits, made from three binary32. The record now keeps the binary32, two words a plane with the exponent, and
`coef_fix` in front of the renderer makes the fixed point (SPEC_ES2 §4). The zero word 2 is gone too: 12 + 2n words for n components in place
of 15 + 3n, for two components 16, two lines in place of three. No bit of a picture changes, and the driver does not see it.

`sim/es2_top`, frames that overlap, `+busy=10 +lat=14 +tlat=14 +cmd=8`, the mean without the first two and the last:

| Frame | Before | After | |
|---|---|---|---|
| Neverball, 1,024 x 768 | 21.18 ms | 20.28 ms | -4.2 % |
| glmark2 `build`, 1,920 x 1,080 | 2.47 ms | 2.34 ms | -5.2 % |
| `shading`, 1,920 x 1,080 | 4.73 ms | 4.53 ms | -4.2 % |
| `build`, `shading`, 640 x 480 | 2.71, 5.76 ms | 2.68, 5.71 ms | -0.8 % |
| `texture`, 1,920 x 1,080; `bump`; Celeste's title | 3.14, 16.60, 11.80 ms | 3.13, 16.59, 11.77 ms | up to -0.4 % |

Other seeds of the bench change these by 0.1 %. The last frame of a run must be left out: nothing waits behind it, and work of the vertex unit
moves between its time and that of the frame before. The fits have 38,949 to 39,025 ALMs, about 450 more.

On the DE10-Nano, both cores in turn with the same driver, the build of seed 11 (0.020 ns short of a hold at -40 C); "before" is the core
of section 9 (seed 9 of the second column, without the smaller `tex_request`):

| | Before | After | |
|---|---|---|---|
| Neverball, 1,024 x 768 | 21.3, 21.4 ms | 20.5, 20.1 ms | -4.9 % |
| glmark2 at 1,920 x 1,080: `build` | 3.42, 3.46 ms | 3.22, 3.26, 3.23 ms | -6.0 % |
| `shading` | 6.74, 6.62 ms | 6.32, 6.32, 6.32 ms | -5.4 % |
| `texture` | 4.47, 4.43 ms | 4.42, 4.39, 4.38 ms | -1.2 % |
| `conditionals` | 5.88, 5.84 ms | 5.78, 5.76, 5.77 ms | -1.5 % |

The 62 scenes equal the model with the vertex path on and off; the 60 pictures of `verts` equal those of the core before.

None of the first five seeds (11, 6, 9, 4, 3) met 125 MHz. In two of them the slowest path was the compare of the scissor with the tile in
`S_LDEC`, which also chose the tile's address and start colour. The compare has a register of its own now (`sc_whole`), without a clock more:
seeds 11, 4 and 6 meet all corners, by 0.038, 0.079 and 0.080 ns at 38,830 to 38,939 ALMs; 3 and 2 miss a hold by 0.064 and 0.095 ns,
1 misses setup by 1.015 ns.

glmark2 with its default scenes and 10 s each, the build of seed 4 against the core before, the same driver:

| | Before | After |
|---|---|---|
| 640 x 480 | 232 | 234 |
| 800 x 600 | 180 | 182 |
| 1,920 x 1,080 | 82 | 84 |

`build` takes 5 to 7 % less time, `shading` gouraud 3 to 6 %, `bump` high-poly 2 to 6 %; scenes bound by their pixels do not change.
