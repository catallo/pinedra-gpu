# Pinedra GPU SPEC ES2

Draft 5, 2026-12-16 ([issue #10](https://github.com/catallo/pinedra-gpu/issues/10)).

**Pinedra GPU SPEC ES2** ("the profile" below) is an optional second build of Pinedra GPU for OpenGL ES 2.0. A
program runs for every pixel, in place of the texture environment, fog and alpha test. The GL core stays the default, and nothing here changes it.

This document says what differs from [`doc/SPEC.md`](SPEC.md). `SPEC §n` is a section there, and `§n` one here. **What is
not mentioned is as in [`SPEC.md`](SPEC.md).** The model `model/pinedra/es2/` is the executable form of this text, as
`model/pinedra/` is of [`SPEC.md`](SPEC.md).

Status of each part:

| Mark | Meaning |
|---|---|
| **built** | in RTL and in the model, and a bench compares the two |
| **model** | in the model and tested there; no RTL |
| **draft** | decided here; nothing is built |
| **open** | not decided |

## 1. What stays and what goes

| [`SPEC.md`](SPEC.md) | In the profile |
|---|---|
| §2 conventions, §4.1 to 4.5 host and frame model, §5.1 screen space, §5.3 pixel data | kept |
| §7.1 ring, §7.2 packets, §7.3 registers | kept, with additions (§3.3, §4 to §7) |
| §8.2 memory layout, §8.3 formats | kept, without P8 |
| §9.1 to 9.6: commands, fetch, setup, binning, coverage, interpolation | kept; the attributes are varyings (§4) |
| §9.7.1 reciprocal | kept |
| §9.7.2 quotient | another last step (§4) |
| §9.8 texture unit | kept, with differences (§5) |
| §9.10.2 to 9.10.5, 9.10.7, 9.10.8, §9.11 to 9.13 | kept, with differences (§6, §7) |
| §6 vertex formats 0 and 1, §7.4 flags | replaced (§4) |
| §4.6 to 4.9: what the GL driver does | does not apply; the profile has its own driver (§9) |
| §9.5.1 2x sampling, §9.10.1, the 2x case of §9.12 | gone: one sample a pixel, at its centre |
| §9.7.3, §9.9 fog, texture environment, alpha test; §9.10.6 logic operations | gone: the program does this |

Registers 0x08, 0x0B, 0x0D to 0x17 and 0x1B (`ALPHA_TEST`, `LOGIC_OP`, `FOG`, `FOG_COLOR`, `MULTISAMPLE`,
`TEXENV*`, `FB_CONFIG`) are **reserved**: a write has no effect.

Section 3.4 of [`SPEC.md`](SPEC.md) excludes programs for pixels. That stays true for the GL core.

## 2. Numbers (built)

- **f24**: 1 sign bit, 7 exponent bits (bias 63), 16 mantissa bits. Exponent 0 is zero. There are no
  infinities, NaNs or subnormals; an overflow gives the largest value. The range is about 2^-62 to 2^64, the
  relative precision 2^-17. GLES2 asks for 2^-10 (`mediump`) in fragment shaders.
- A multiply-add keeps 20 bits of the product and 24 of the aligned operand, and rounds the sum once, half up.
  The exact rules are `f24.py`, `scalar.py` and `conv.py` in the model.
- Booleans are 0.0 and 1.0.
- A colour leaves the program as `round(clamp(x, 0, 1) * 255)`.

## 3. Programs

### 3.1 The machine (built)

- It works on quads of 2x2 pixels. Each pixel has 16 registers of four f24. All four pixels run, covered or
  not, because the level of detail needs them.
- The inputs are in the registers when the program starts: varying *n* in register *n*.
- It holds 1,024 instructions, 256 uniform slots of four f24, and four state slots. A state slot names the
  first instruction and the first uniform of a program.
- The result of the `END` instruction is the pixel's colour.

### 3.2 The instruction (built)

| Bits | Field | Meaning |
|---|---|---|
| 73 | nn | the instructions that can come after this one are narrow (§3.3, level 8) |
| 72 | bias | `TEX` adds the result's w to the level of detail |
| 71:69 | kind | 0 `ALU`, 1 `SCL`, 2 `TEX`, 3 `KILL`, 4 `LOOP`, 5 `BRK`, 6 `ENDLOOP`, 7 `END` |
| 68 | one | operand b is 1.0 |
| 67:65 | samp | texture unit of a `TEX` |
| 64:62 | op | see below |
| 61 | sat | clamp the result to 0..1 |
| 60:57 | dst | destination register |
| 56:53 | wmask | components written, x lowest |
| 52:45 | u | uniform slot, relative to the program's first; the count of a `LOOP` |
| 44:30, 29:15, 14:0 | c, b, a | operands: `[14]` uniform, `[13:10]` register, `[9:2]` swizzle, `[1]` negate, `[0]` absolute |

| op | `ALU`, `TEX`, `KILL`, `BRK`, `END` | `SCL`: 0 to 3 on a.x, every component gets the result |
|---|---|---|
| 0 | a * b + c | 1 / x |
| 1 | min(a, b) | 1 / sqrt(abs(x)) |
| 2 | max(a, b) | 2^x |
| 3 | a < 0 ? b : c | log2(abs(x)) |
| 4 | a < b | a * b + c for each component, a of the right pixel and c of the left pixel of the row |
| 5 | a >= b | the same, a of the lower pixel and c of the upper pixel of the column |
| 6 | floor(a) | a.x * b.x + a.y * b.y + a.z * b.z, every component gets the result |
| 7 | a * b | a.x * b.x + c.x less its floor, every component gets the result |

- An instruction reads at most one uniform slot, in as many operands as it likes. The driver fills slots with
  any mix of uniforms and literals, so this costs a move only when an instruction needs more than four
  different scalars.
- `TEX`: the result is the coordinate, s in x, t in y, and r in z for a cube map. A coordinate can so
  be computed and used in one instruction.
- **Derivatives:** `SCL` 4 and 5 with b = 1 and c = -a give dFdx(a), and dFdy(a) with y down. Both pixels of the row or
  column get the same value. a and c come after their swizzle, negation and absolute value, b from the pixel itself.
  A pixel that left the loop supplies what its registers then hold. The core has them from level 2 on (§8).
- **Dot product:** `SCL` 6 takes as long as any other instruction and rounds once. The three products are aligned to the
  largest one's exponent with 23 bits, and bits below are dropped. The core has it from level 3 on (§8).
- **Fraction:** `SCL` 7 takes the fraction from the sum's 25 bits, before the sum is rounded. A negative sum's is 1 less the
  fraction of its size; places below the sum's last one count as ones, so a tie is then rounded down. The result can be
  1.0, as that of a - floor(a) can. The core has it from level 8 on (§8).
- `KILL` discards the pixel if the result's x is not 0. The pixel goes on running for its neighbours.
- `LOOP n` to `ENDLOOP`: at most *n* rounds, 1 to 255, one level deep. `BRK` takes a pixel out of the loop if
  the result's x is not 0.
- There is no branch. A compiler runs both sides and selects.
- A component of a register that the program reads but that nothing has written is undefined: it holds what an earlier
  quad left there. The model gives 0. The components that a varying lacks are written (§4).

### 3.3 Programs and uniforms in memory (built)

- An instruction is 16 bytes, of which the low 74 bits are used. A uniform slot is 16 bytes: four 32-bit words
  with an f24 in the low 24 bits of each.

| Index | Register | Fields | Reset |
|---|---|---|---|
| 0x40 | `SHADER_PROG` | address of the program, 16-aligned | 0 |
| 0x41 | `SHADER_SIZE` | `[9:0]` instructions - 1, `[16:10]` uniform slots, `[21]` the program uses `KILL`, `[22]` it reads gl_FragCoord, `[23]` it reads gl_FrontFacing, `[24]` it uses registers 0 to 7 only, its inputs included: twice as many quads of it fit into the core at a time, `[25]` its first instruction is narrow (level 8) | 0 |
| 0x42 | `SHADER_UNI` | address of the uniforms, 16-aligned | 0 |

- They are part of the state that a primitive keeps when it is binned (SPEC §7.3). The tile renderer loads what
  a primitive needs and does not already have. Programs and uniforms must not change in memory before the
  frame's fence, as textures must not (SPEC §4.4).
- Programs and uniforms have four banks each, of 256 instructions and 64 slots. A longer one takes two banks or
  all four. The bank that was not used for the longest time is replaced first. The renderer knows what a bank holds by
  address and length, and forgets it at a frame's start.

- **Narrow instructions (level 8)** take one clock a quad instead of two: `LOOP`, `ENDLOOP`, `SCL` 7, and an `ALU`
  instruction that does not write both x and z, nor both y and w, or whose operands have the same swizzle for the two
  (operand b does not count with `one`). The core picks an instruction before it has read it, so the program says it in
  advance: `nn` is 1 only if every instruction that can come next is narrow, after `ENDLOOP` the loop's first and the one
  behind it; `SHADER_SIZE` `[25]` says it of the first. A mark where the next is not narrow gives wrong results. Without
  the marks an instruction takes two clocks and gives the same.
- **A narrow `END` (level 10):** with the wmask 9 and operands whose swizzle is the same for x, y and z, an `END` is narrow:
  x of the result is r, g and b, w is a. Other `END`s have the wmask 15.

### 3.4 Texels before the program (level 7)

- `VARYING_SIZE` names up to two registers in `[23:16]` and `[31:24]`: `[2:0]` a varying, `[5:3]` a texture unit, `[6]` on,
  `[7]` the varying stays (level 9). Before the program starts, that register gets the texel of the unit at the varying's x and y (for a cube map x, y
  and z), all four components, instead of the varying. The two may not name the same varying. A varying that the draw does not
  have is ignored.
- **A varying that stays (level 9):** with `[7]` it keeps its register, and the texel goes to a register behind the inputs
  (varyings, then gl_FragCoord and gl_FrontFacing if they are read): the first one behind them for `[23:16]`, the second for
  `[31:24]`. These count for `SHADER_SIZE` `[24]` and for the 16 there are. So z and w can carry something else, as a colour of
  up to two different components, and a quad needs a register less from the planes, which takes two clocks.
- The texel is the one that `TEX` with the varying as its coordinates and without bias gives, level of detail included.
- The core asks for the texels while the quad waits for its context, so their latency costs nothing as long as other quads
  are ahead of it, and the program is an instruction shorter. The driver uses this for each read at a varying's own
  coordinates, if the program does not read the varying otherwise.

## 4. Vertices and varyings (built)

- A vertex is 16 bytes as bytes 0 to 15 of SPEC §6.1 (x, y, z, 1/w; the fog byte is 0), then the components of
  the varyings as binary32 without gaps, padded to a multiple of 8 bytes. There are at most 8 varyings, so a
  vertex is at most 144 bytes.
- `DRAW` field A is **0x10 + the number of varyings**. The GL core's formats 0 and 1 are not used in the
  profile. Field B is 0. Word 3, the address of the indices, is never 0: the core draws with 16-bit indices only.

| Index | Register | Fields | Reset |
|---|---|---|---|
| 0x43 | `VARYING_SIZE` | `[2n+1:2n]` components of varying n, minus 1; `[31:16]` texels before the program (§3.4) | 0 |
| 0x44 | `WINDOW` | `[15:0]` x, `[31:16]` y: added to gl_FragCoord (§7) | 0 |

- A missing component reads as 0, and a missing w as 1.
- Every varying is perspective-correct, colours too. Each component has a plane and an exponent as class T of
  SPEC §9.3.5.
- **The quotient** of SPEC §9.7.2 goes straight to an f24, rounded half up, without the S16.16 step. With
  S16.16 a value near 2^-14 would keep two significant bits. And a varying that is 1.0 at all three corners
  must be exactly 1.0, because programs compare it and convert it to an integer.
- gl_FragCoord and gl_FrontFacing take the registers after the last varying, in this order, if `SHADER_SIZE`
  asks for them. gl_FragCoord: the pixel's centre with y down, depth as z / 2^24 rounded as above, and 1/w.
  gl_FrontFacing: 1.0 or -1.0 in x. The driver sends gl_PointCoord as a varying.

### 4.1 Vertex programs (level 11)

`VERTS` computes vertices of the layout above with a program, for the `DRAW`s behind it. Opcode 0x0A, 7 words:

| Word | Content |
|---|---|
| 0 | `[31:24]` 0x0A; `[23:8]` the components of input registers 0 to 7, minus 1, two bits each, register 0 lowest; `[6:4]` the number of input registers, minus 1; `[3:0]` the number of varyings, 0 to 8; bit 7 is 0 |
| 1 | the program's address |
| 2 | `[9:0]` its instructions, minus 1; `[16:10]` its uniform slots; both as in `SHADER_SIZE` |
| 3 | the uniforms' address |
| 4 | the input's address |
| 5 | the output's address |
| 6 | the number of vertices, up to 65,536; 0: nothing happens |

- **Input.** A vertex has its input registers one after another, each with its components as f24 in the low bits of 32-bit
  words, filled up to 8 or 16 bytes. Input n is in register n when the program starts; a missing y or z is 0, a missing
  w 1. What the other registers hold then is not defined.
- **Program.** §3.2's, for four vertices in a quad's place, without `TEX`, `KILL`, `DDX` and `DDY`: the first two are
  BAD_PROGRAM. An `ALU` instruction with wmask 0 writes all four components of its result to output `dst`, not to a
  register, and is none of one clock. `END` writes its result to output `dst` too, and its wmask is 15.
- **Output 0** is x, y, z and 1/w in the window: the program divides by w and applies the viewport, z times 0xFFFFFF. x and y
  become S14.8, a half away from zero, at most 0x1FFFFF in size; z a whole number from 0 to 0xFFFFFF; 1/w a binary32.
- **Output 1 + n** is varying n, as binary32. How many components it has says `VARYING_SIZE`, which has to be set before.
- What an output holds that the program does not write for a vertex is not defined.
- The packet is done when the last vertex is in memory.

**The record** of a triangle in the bin heap ([`CORE.md`](CORE.md) §3.2) has 12 + 2n words for n components of varyings in all,
0 to 32, filled up with zeros to lines of eight words. That is 2 to 10 lines. Its entry in a tile's list has the lines in
`[3:0]` and in `[5:4]` the padding at the end, in pairs of words, which the renderer does not read.

| Word | Content |
|---|---|
| 0 | as [`CORE.md`](CORE.md) §3.1, but bits 8 and 9 are 0, `[56]` is 1 for a front face, and `[62:57]` is n |
| 1 | `[11:0]` and `[23:12]` as in the GL core, the rest 0 |
| 2 to 7 | the edges, as in words 3 to 8 of the GL core |
| 8, 9 | Z |
| 10, 11 | 1/w |
| 12 + 2c, 13 + 2c | component c, the varyings' components counted through |

A plane's first word is C1 in `[31:0]` and C2 in `[63:32]`, the second C0 in `[31:0]` and, for 1/w and a component, the
exponent in `[39:32]`; the other bits are 0. A coefficient is the binary32 that setup computed. The renderer makes its 48
bits of fixed point (SPEC §9.3.7) when it takes the record, so no bit of a picture depends on the format. Where a varying begins says `VARYING_SIZE` in the state.

## 5. Textures (built)

- There are eight units: `BIND_TEXTURE` field A is 0 to 7.
- **The descriptor** of a texture whose sides are powers of two is that of SPEC §8.1, with sides up to 4,096
  (log2 = 12) and 13 levels. The base class and the palette are not used and are 0. Word 4 is new:

| Bits of word 4 | Field |
|---|---|
| 11:0, 27:16 | width - 1, height - 1, if bit 31 is set |
| 30 | cube map |
| 31 | the sides are not powers of two: they are in this word, and the two log2 fields of word 1 are 0 |

- A texture with other sides has one level and wraps with CLAMP_TO_EDGE. GLES2 asks for no more.
- **Coordinates** go from f24 to fixed point with 18 fraction bits, cut towards zero. The texel coordinate of
  SPEC §9.8.1 is `u = (s18 * width) >> 2`, and `v` likewise. At 4,096 texels 16 fraction bits would leave 1/16
  of a texel.
- **Nearest filter:** the texel is `(u + (width >> 1)) >> (16 + level)`, and likewise for `v`. This adds 2 units
  of the coordinate's last bit. A pixel exactly between two texels so takes the right or lower one, as exact
  arithmetic would; without the addition the rounding of the f24 decides, and enlarged pixel art gets uneven
  columns. The error at such a pixel grows with the width, so the amount added does too.
- **Level of detail:** SPEC §9.8.1 takes the bits below the leading one as the fraction of the logarithm, which
  is up to 0.086 levels too small. A table of 64 entries, indexed by the top 6 of these bits, adds
  `round(256 * (log2(1 + x) - x))` at the middle of each step. The error is then below 0.01 levels.
- **Cube map:** six faces one after another, each with all its levels, in GL's order. The face and its s and t
  follow from x, y and z by GLES2 table 3.10, with `h = rcp(largest) * 0.5` and `s = sc * h + 0.5` in f24
  arithmetic. Sampling clamps at a face's edges. The level of detail comes from the face coordinates of pixels
  0 to 2. If these lie on different faces there is no common s and t; then `rho` is the largest step in x, y or
  z from pixel 0 to pixel 1 or 2, times width / 2, divided by pixel 0's largest coordinate.
- A texel becomes four f24 as `u / 255`, rounded half up.
- Two textures of different formats must not share a 64-byte line of memory: the cache keeps a line in the order of the
  format it was read for. A texture's base is 64-aligned (SPEC §8.1), so this only asks that nothing else follows in a
  texture's last line.

## 6. After the program (built)

- `BLEND` (0x09) is as in SPEC §7.3, for colour **and** alpha. Equation code 3, free there, is **MIN or MAX** of
  the source and the target, per channel, from level 4 on: the source factor's lowest bit chooses, 0 MIN and 1 MAX
  (GL's `ZERO` and `ONE` codes), and the factors are not used. The same holds for `BLEND_ALPHA`.

| Index | Register | Fields | Reset |
|---|---|---|---|
| 0x45 | `STENCIL_FUNC_BACK` | as `STENCIL_FUNC`, for back faces | 0xFFFF0000 |
| 0x46 | `STENCIL_OP_BACK` | as `STENCIL_OP`, for back faces | 0 |
| 0x47 | `BLEND_ALPHA` | `[0]` alpha has its own factors and equation: those in `[10:1]`, coded as in `BLEND`. Clear: alpha uses those of `BLEND` | 0 |

- `STENCIL_FUNC` and `STENCIL_OP` are for front faces only. The stored value is the first operand, as in SPEC
  §9.10.3. A clear uses the front faces' write mask.
- Early depth rejection follows SPEC §9.10.8, with the stencil state of the triangle's own side. It also covers EQUAL,
  by LEQUAL's test: while no draw of the tile can raise the depth, a pixel behind the stored depth cannot become equal to it. `KILL` takes the part of the alpha test there: with it, depth and
  stencil are written after the program.

## 7. Render targets (built)

- A change of the target ends the frame with `OFFSCREEN` (SPEC §4.3, D25).
- **New packet:**

| Opcode | Name | Words | Fields |
|---|---|---|---|
| 0x08 | `SET_DEPTH` | 2 | word 1 = base address of depth and stencil, 64-aligned |
| 0x09 | `SET_CLEAR_MAP` | 3 | word 1 = address of the target's clear map (256 bytes, 8-aligned; 0 = none), bit 0 `FORGET`; word 2 = its colour, as stored (0xAARRGGBB). Level 5 |

  There, each pixel is a 32-bit word with depth in `[23:0]` and stencil in `[31:24]`. Width, height and stride
  are those of `SET_FB`.
- **New bits of `FRAME_END` field A:** bit 2 `KEEP_DEPTH` stores the tiles' depth and stencil at the end of the
  frame; bit 3 `LOAD_DEPTH` starts them with the stored values. The GL core loses both at the end of a frame,
  but GLES2 keeps them for a target that is drawn to again.
- The colour of a tile is loaded and stored first, then its depth and stencil. A clear of the whole tile saves a load
  if it writes everything that the load would bring.
- Only touched tiles are stored. So the memory needs a first value from a clear of the whole target, or from
  the driver.
- **Clear map (level 5).** 256 bytes, a bit for each tile of the target (bit `ty · tiles_x + tx`, little-endian),
  that the driver gives with `SET_CLEAR_MAP` for the next `FRAME_END`. `SET_FB` drops it, so it comes after `SET_FB`;
  `FORGET` holds for one frame. A tile is *plain* when it is not loaded (`DISCARD`, or its first record clears the
  whole tile in all four colour channels; and no `LOAD_DEPTH`, or that clear writes depth and every stencil bit) and
  all its records are clears of the whole tile: then every pixel is one colour. A plain tile in the map's colour
  whose bit is set is not written out (without `KEEP_DEPTH`): memory holds it already. Nor is a tile whose bit is
  set read: one to be loaded starts with the map's colour instead (and is not loaded, for plainness). Each tile the frame touches
  gets its bit anew, 1 for a plain tile in the map's colour, else 0; with `FORGET` the old bits count as 0 and so
  do those of untouched tiles. The core reads the map before the frame's first tile and writes it back before the
  fence. The bits are the driver's promise: whatever writes the target other than a frame with this map (the CPU,
  a frame with another map or none) makes the driver send `FORGET` next. The colour of a frame whose clears are of
  the whole target makes most tiles plain, so a still background is written once.
- **Signatures (level 6).** With word 1 bit 1 (`SIGS`) the map is 256 + 8,192 bytes: after the bits, a 32-bit
  signature for each tile (tile `t` at byte 256 + 4·t; 0 = none), read and written back with the bits (whole 64-bit
  words, `ceil(tiles / 2)` of them; `FORGET` makes them 0 too). A tile's signature is the CRC-32C (reflected,
  polynomial 0x82F63B78, start 0xFFFFFFFF, no final inversion) of its colour as stored, row by row in 64-bit words,
  little-endian (a row of odd width ends with a pixel 0), with bit 0 set. When a tile's colour is written out its
  signature is computed; if it is the one in the map the write is left out, as memory holds that tile already, and
  either way it goes into the map. A tile the clear map keeps keeps its signature. The same promise holds: whatever
  else writes the target makes the driver send `FORGET`. Two tiles with one CRC leave the old one on screen: a chance
  of 2^-32 for each tile that changes.
- A target has at most 2,048 tiles, the length of the binner's list, and sides of at most 2,048. (1920 x 1080
  has 2,040 tiles.) The driver draws a larger one in pieces: the same packets for each piece, with the
  vertices, the scissor and the addresses moved. `WINDOW` tells the program where the piece lies.

## 8. Identity, build and files (built)

The tag and the macro are agreed with Pinedra's author (2026-12-15).

- **Identity:** control word 0x10 `[31:0]` is **"PES2"** in place of "PNDR". Each driver so refuses the other
  core. `[63:32]`, the level, starts at 1 for the profile. Level 2 added the derivatives of §3.2; on level 1 they give
  1 / x and 1 / sqrt(abs(x)). Level 3 added the dot product of §3.2; on level 2 it gives a derivative. Level 4 added MIN and MAX blending (§6); before it, equation 3 gives `D·fd − S·fs`. Level 5 added the clear map of §7; before it, `SET_CLEAR_MAP` is a bad packet. Level 6 added its signatures; before it, `SIGS` is not looked at. Level 7 added the texels of §3.4. Level 8 added the fraction of §3.2 and the narrow instructions of §3.3; before it, `SCL` 7 gives a dot product, and `nn` and `SHADER_SIZE` `[25]` are not looked at. Level 9 let the varying of such a texel stay (§3.4). Level 10 added the narrow `END` of §3.3; before it, an `END` that is marked as narrow gives wrong colours. Level 11 added the vertex programs of §4.1; before it, `VERTS` is a bad packet. The version at 0x58 is written as in the GL core, but the number is the profile's own, from 1.0.0 (level 10; 1.1.0 is level 11): `ES2_VER_*` in `fpga/own/pinedra_top.sv`, the same as its OSD's V line. A core of the profile built before says the GL core's, 1.6.3.
  The level is the profile's driver's alone. What the core shares with the GL core has the GL core's level of the
  shared files it was built with, its interface level, and that is what every other program asks for ([`CORE.md`](CORE.md) §6,
  "Levels"): 21 at levels 1 to 10, which do not write it, and 22 at level 11, the first with the word at 0xC0. A build
  with newer shared files raises the profile's level too.
- **Macro:** **`PND_ES2`**, in the way of `PND_CLK125`. The project's file list chooses the modules, and the
  macro only the instances that differ in name or ports. That is one: `core_top` in `fpga/own/pinedra_top.sv`, with
  `ES2` = 1, `VERSION` = the profile's level, the profile's version (`ES2_VER_*`) and the name of the setup program. With the macro in `Pinedra.qsf`, as
  `MACROS="PND_ES2"` of `tools/probe/own_sweep.sh` puts it there, `fpga/own/build.sh` takes the file list
  `files_es2.qip` and makes the two tables below. The core's name in its OSD is then "Pinedra ES2", with the profile's
  version (`fpga/mkconfstr.py --es2`); the lines are those of `fpga/confstr/pinedra.txt`.
- **Releases:** `driver/es2/pack.sh` puts the core at 125 and at 100 MHz, the driver and their licences into one zip.
- **Files:**

| Path | Contents |
|---|---|
| `doc/SPEC_ES2.md` | this document |
| `model/pinedra/es2/` | the model; what is the same as in the GL core is imported from `model/pinedra/` |
| `tests/test_es2_*.py`, `tests/es2_helpers.py` | the model's tests; `test_es2_gl_core.py` compares it with the GL core's model |
| `model/es2_c/` | the model in C, for the driver's PC build and its checks; host only. `test_es2_c.py` compares it with the Python model, and `MODEL=c` runs the other ES2 tests on it |
| `rtl/es2/` | `tri_cache`, the vertex fetch; the shader core: `sh_core` (scheduler), `sh_alu` (registers and arithmetic), `f24_lane`, `sh_scalar`, `sh_conv`; `varying_div`, the quotient of §4; `tex_request`, from a `TEX` to coordinates, with the faces of cube maps; `texel_coord`, `texel_lod`, `texel_level`, `texel_addr`, the coordinates, levels and addresses of §5; `texel_unit`, all of §5 with these, two pixels a clock; `setup_unit`, `setup_prog`, the planes of §4; `quad_inputs` with `plane_prep` and `plane_eval`, from planes to the shader core's input registers; `quad_walk`, the quads of a triangle in a tile; `early_tex`, the texels of §3.4; `sh_banks`, what the banks of §3.3 hold; `pixel_lane`, §6; `tile_fetch`, the record reader; `tile_renderer`, one frame from the bin heap to the framebuffer |
| `sim/es2_*` | benches of the above, and `sim/es2_cmd` and `sim/es2_setup` for shared modules as the profile sets them; `sim/es2_top`, the whole core from the command ring to the framebuffer |

- The profile's modules use these shared files so far: `sync_fifo`, `delay_ram` (`rtl/core/`), `recip27`,
  `recip_table` (`rtl/interp/`), `f32_mul`, `f32_add` (`rtl/setup/`),
  `depth_copy` (`rtl/tile/`), `tex_cache`, `tex_decode`, `bilinear` and `lerp8x2` (`rtl/texture/`).
- `rtl/core/core_top.sv` is shared, with `ES2` = 1. It sets the parameters below.
- **Shared modules** that differ for the profile have a parameter for what differs. With its default they are the GL
  core's. No shared file of the GL core's model has changed.
  - `rtl/core/cmd_proc.sv`, `ES2` = 1: it writes the tag above, and the address of `SET_DEPTH`, the clear map and the
    bits of §7 into the frame descriptor ([`CORE.md`](CORE.md) §1). It keeps registers 0x40 to 0x47 and writes them into words 24 to 27 of the state snapshot
    ([`CORE.md`](CORE.md) §4), which are 0 in the GL core. Words 0 to 23 are the same in both. A write to any other register
    number from 0x20 has no effect. A snapshot has 64 words here: texture units 2 to 7 are words 32 to 55, the rest
    is 0. The space for snapshots is the same, so a frame has at most 2,048. For a `DRAW` it adds up the components
    (`x_comps`).
    Host-binned frames (the doorbell, [`CORE.md`](CORE.md) §6) are the GL core's alone.
  - `COMPS`, the most components a vertex has, is 0 in the GL core and 32 here. With it `rtl/setup/setup_int.sv` takes
    the vertices of §4, and `rtl/core/binner.sv` takes a record's length from its header.
  - `rtl/texture/tex_decode.sv`, `PAL` = 0: no palette.
- **The vertex fetch**, `rtl/es2/tri_cache.sv` in place of `rtl/core/vtx_fetch.sv`: it keeps the last 16 vertices it has
  read and compares an index with those of the last 8, so a corner that a triangle shares with one shortly before it is
  not read again. A triangle that setup would drop (no area, facing away, no pixel in the box) ends there, before its
  varyings go to setup. Setup gets the same words for the triangles that stay.
- **Chosen by the file list:** `rtl/es2/setup_unit.sv` in place of `rtl/setup/setup_unit.sv`; the module has the same
  name. Its planes come from `setup_prog`, with a program for any number of components, in place of `setup_fp`.
  `rtl/es2/tile_renderer.sv` in place of `rtl/core/tile_renderer.sv`, likewise. Its sequencer, tile buffers, clears,
  early depth rejection, resolve and write engine have the text of the GL core's as far as possible, so that the two can
  be compared. `pixel_lane` stands where the GL core has `tile_pixel_lane`.
- `rtl/es2/tile_fetch.sv` in place of `rtl/core/rec_fetch.sv`: it gives the sequencer the same commands and words, but
  reads the tile table in bursts and up to four tiles' lists ahead of the records ([`TIMING.md`](TIMING.md)). A snapshot here is 19
  groups of three words, one every 512 bytes.
- **The build:** the profile's core fills the chip, so `fpga/own/build.sh` has it synthesized for area and placed with more
  effort; the GL core keeps the settings of `Pinedra.qsf`.
- `sh_scalar` reads its table from `sh_scalar.hex`, which the model writes, and `setup_prog` its program from
  `setup_prog.hex`, which `rtl/es2/setup_prog.py` writes. Neither is in Git.

## 9. The driver (informative)

The driver is a Gallium driver for Mesa 21.3.9, in `driver/es2/`. It computes vertices on the CPU,
compiles fragment shaders to §3.2, and writes the packets above. What it does not offer:

- Integers in shaders, and more than 16 temporaries and inputs together. A shader that needs more does not link.
- Loops with an unknown count inside another loop. GLES2 makes such loops optional (GLSL ES 1.00, appendix A).
- `GL_MIN_EXT` and `GL_MAX_EXT` blending on a core below level 4.
- Depth written by a fragment shader, 3D textures, textures in vertex shaders, and border colours.
- `OES_standard_derivatives` on a core of level 1.

With the profile's model in place of the GPU, that driver passes 13,953 cases of dEQP-GLES2 and fails 2; both
fail on Mesa's softpipe too. The other 310 of 14,265 are 271 that are not supported and 39 that pass with a
warning. The model used there is the C version in `model/es2_c/`.

## 10. Size and speed (informative)

- The shader core alone, in a harness like `rtl/probe/fmax`: 6,641 ALMs, 79 memory blocks, 133 to 137 MHz.
- The whole core in Pinedra's own framework, Quartus 17.0.2: 35,354 to 35,436 ALMs (84 %), 98 DSP blocks, 482 memory
  blocks. Seeds 4, 5 and 6 meet 100 MHz in all corners, the closest by 0.030 ns. (Level 1: 34,908 to 35,106 ALMs.)
- Level 10 (2026-12-22), at 125 MHz (`PND_CLK125`): 41,119 ALMs (98 %), 100 DSP blocks, 536 memory blocks (97 %). Of five
  seeds two meet 125 MHz in all corners: 9 (setup 0.223 ns, hold 0.046 ns) and 6 (0.097 and 0.018 ns). Seeds 4, 3 and 11
  miss setup by 0.037, 0.123 and 0.587 ns.
- Level 11 (2026-12-24), at 125 MHz: 38,830 to 38,939 ALMs (93 %), 100 DSP blocks, about 547 memory blocks (99 %), for the three of six
  seeds that meet all corners: 6 (0.080 ns), 4 (0.079 ns) and 11 (0.038 ns). Seeds 3 and 2 miss a hold by 0.064 and 0.095 ns, 1 misses
  setup by 1.015 ns. [`ES2_VERTEX.md`](ES2_VERTEX.md) has what was made smaller for it, and the times.
  With the interface level at 0xC0 (core 1.1.0): two of five seeds meet every corner, 6 by 0.030 ns at 39,029 ALMs and 4 by
  0.013 ns at 38,984; 9, 11 and 2 miss by 0.001, 0.075 and 0.126 ns.
  With early rejection for EQUAL three of the five meet every corner: 2 by 0.047 ns at 39,002 ALMs, 11 by 0.025 ns at 38,962 and
  6 by 0.015 ns at 40,792; 9 and 4 miss by 0.016 and 0.114 ns.
  On the shared files of core 1.7.0 (2026-12-26): 40,973 to 41,075 ALMs (98 %), 547 memory blocks, 100 DSP blocks. Two of five
  seeds meet every corner: 2, the project's, by 0.091 ns at 41,075 ALMs and 4 by 0.070 ns at 40,973; 11 and 6 miss by 0.131 and
  0.856 ns, and 9 does not route.
  Slack at "125 MHz", here and above, is against a core clock analysed as 100 MHz (`Pinedra.sdc`): no analysis covers the 25 % above it,
  only what the core drew on devices.
- The core starts one instruction for a quad every two clocks, or a narrow one (§3.3) every clock. A program of one texture read and one
  multiplication takes 8 clocks a quad in simulation, with texels 60 clocks after their request.
- Setup is a pipeline over the triangles' components: a triangle takes 11 clocks for each component of its varyings and 22
  more, for Z and 1/w. Its integer part is a vertex word a clock and 20 clocks, with the division beside the next triangle's
  words. The planes' unit holds three triangles, each for about 130 clocks. In simulation, small
  triangles one after the other, binning included: 50 clocks with 1 component, 53 with 2, 55 with 3, 66 with 4, 111 with 8. With polygon offset a
  triangle waits until the unit is empty and takes 182 clocks and 11 for each component. (Before: 109 clocks and 11 for
  each component, one triangle at a time.)
- A `TEX` on a cube map takes about 50 clocks a quad in `tex_request`, which works on one such quad at a time.

## 11. Not built yet

Sections 1 to 8 are in RTL. On a MiSTer the core has run random scenes (`tools/core/run_es2.py`), with the memory equal
to the model's in every word. The Mesa driver of §9 runs on it too, with
results equal to the model's in every byte of its 62 test scenes.

## 12. Decisions log

| # | Decision | Why |
|---|---|---|
| E1 | An optional profile with its own document, model package, modules and benches | The GL core's scenes, speed and size cannot move (issue #10) |
| E2 | New registers from 0x40, a new opcode, and new bits in fields that are 0 today. What is valid in the GL core's format keeps its meaning | The command processor and the register layer stay shared |
| E3 | 24-bit floats | A 17 x 17 bit product is one DSP block; 2^-17 is well above what `mediump` asks for |
| E4 | One sample a pixel | GLES2 does not ask for more, and 2x sampling makes room for the shader core |
| E5 | 16 quads in turn, or 32 of programs with at most 8 registers, one instruction of each in flight | No dependency checks, and a quad that waits for a texel does not stop the others |
| E6 | A dot product of three, none of two or four | It adds the products of three lanes and uses their multipliers. Two are two instructions, and four are this one and a multiply-add |
| E7 | One loop level, no branches | Mesa unrolls loops with constant counts, which are the ones GLES2 requires. Of dEQP-GLES2, 12 cases have a loop inside a loop that it cannot unroll; they count as not supported |
| E8 | One uniform slot an instruction | One read port. The driver chooses what shares a slot |
| E9 | The quotient goes to f24, rounded half up | 44 dEQP cases compare a varying that must be exactly 1.0 |
| E10 | 18 fraction bits for coordinates | Textures of 4,096, which one surveyed game needs (1,584 x 4,096) |
| E11 | A nearest filter adds 2 units of the coordinate | The addition is 0.5 * width / 65536 texels. The error at a pixel between two texels was at most 0.46 * width / 65536 in 1.2 million samples with coordinates in 0..1 (measured, not proven). A fixed 1/128 texel was tried first: it took wrong texels in small textures, and is too little from about 1,600 texels on |
| E12 | A table for the logarithm | 16 dEQP cases picked a wrong level without it and the rule for cube edges |
| E13 | `BLEND_ALPHA` is a register of its own with an enable bit | `BLEND` keeps its layout and its reset value |
| E14 | Depth and stencil get their address from a packet of their own | `SET_FB` keeps its length |
| E15 | Larger targets in pieces | The binner's list keeps its length |
| E16 | A derivative is a multiply-add with operands of two pixels | The arithmetic is there. `dFdy` is another row in two read addresses, `dFdx` a multiplexer in front of two operands |
| E17 | MIN and MAX blending are equation code 3, the source factor's lowest bit chooses | `BLEND` and `BLEND_ALPHA` keep their layout; GL's MIN and MAX do not use the factors |
| E18 | A map of clear tiles in memory, which the driver gives and answers for (level 5) | The core cannot see who else writes a target. `FORGET` is one bit where the driver does not know |
| E19 | A CRC-32C for each tile, not a comparison with memory (level 6) | A comparison reads what it is to save. A wrong match is a chance of 2^-32 for each tile that changes, and `PND_ES2_SIGS=0` turns it off |
| E20 | Texels at a varying's own coordinates come before the program (level 7) | Most programs read so. The latency falls into the time in which a quad waits for its context |
| E21 | The program marks its narrow instructions in advance (levels 8 and 10) | The core picks an instruction before it has read it |
| E22 | The varying of such a texel may stay, and the texel goes behind the inputs (level 9) | z and w then carry a second varying, and a register less from the planes is two clocks a quad |
| E23 | Vertex programs run on the shader core between two records, and write whole vertices to memory (level 11) | There is no room for a unit of their own. The front end reads them as it reads the driver's, and the driver chooses the draws |
| E24 | A record keeps its planes as binary32, and the renderer makes the fixed point | Two words a plane instead of three, and the same bits in every picture. Records are the core's own: no packet and no level changes |
| E25 | The vertex fetch keeps the last 16 vertices and takes draws with 16-bit indices only | The driver sends indices with every draw. Most triangles share corners with one shortly before, and a vertex here is up to 144 bytes. The model still takes a draw without indices |
