# The interface between the ARM and the core

Everything goes through DDR3. The control block, the command ring, the fences and the input ring are
Pinedra's, as `doc/CORE.md` sections 5 and 6 of [Pinedra GPU SPEC VR2](https://github.com/pinedra-collection/pinedra-gpu-spec-vr2)
describe them (shared parts of level 20). This file says which of them this core has, and what it adds.

Status: Gradius IV runs over it on the board, stages 1 to 4, with the core of commit `1493862`. The commits named here are those of the core's own
repository, [Arcade-KonamiHornet_MiSTer](https://github.com/ppriest/Arcade-KonamiHornet_MiSTer), where its work goes on. The ARM side (the "port" below) is not part
of this repository. All six targets are in use. Keys come through the input ring; pads have not been tried.

![One frame between the ARM and the FPGA](frame.svg)

## Memory map

| Range | Written by | Use |
|---|---|---|
| 0x3100_0000, 64 KB | both | Control block |
| 0x3180_0000, 1 MB | ARM | Command ring |
| 0x3200_0000, 4 x 1 MB | ARM | Data the commands copy from, a buffer a frame. Worst frame measured: 192 KB scene, 61 KB tilemap |
| 0x3240_0000, 1 MB | core | Read-back (`READ`) |
| 0x3400_0000, 16 MB | ARM | CG ROM image, needed only while it is loaded into SDRAM |
| 0x3F40_0000 to the end | core, ARM | Voodoo frame, depth and textures. The ARM draws its overlay into the frame buffer shown ("The picture") |

Hornet's ROM image at 0x3000_0000 and its sound block at 0x3F20_0000 go away. The image covered the control block.

A 32-bit data word holds the PPC's value: bit 31 is the first byte in PPC order. Two words share a 64-bit beat, the
lower address in the low half.

## Control block

Shared words, with Pinedra's meaning:

| Offset | Written by | Here |
|---|---|---|
| 0x10 | core | Tag "PHNT" (`0x544E4850`) in the low word, this core's level (1) in the high word |
| 0x18 | core | Commands executed, bit 33: unknown command seen |
| 0x20 | ARM | Ring address and size in words |
| 0x30 | ARM | Ring tail [19:0] and epoch [31:20], one 32-bit store. The high word is the daemon's hello |
| 0x38 | core | Ring head, and the epoch taken |
| 0x48 | ARM (daemon) | Picture position. Needed before a release, not for G3 |
| 0x58 | core | Core version |
| 0x60, 0x68 | ARM (daemon) | OSD lines hidden, OSD options held |
| 0xC0 | core | Low word: interface level 17 in [15:0], this core's level in [31:16]. High word: the tag again |
| 0x1000 | core | Fence word |
| 0x1008 | ARM | Owner claim |
| 0x2000, 0x2800 | core; ARM at its start | Input ring: count, then 256 events |
| 0x2008 | core | Vblank count [15:0], bit 16 = 0, bit 17 = 0; high word (0x200c): address of the frame buffer shown. Written at each vblank, and again with the same count when a swap takes effect |
| 0x2010 | core | OSD options, `status[63:0]` |
| 0x2018 | core | OSD pulsed lines. Bit 63 is "Quit to Pinedra Collection" |

Interface level 17 is what the daemon asks for before it arms Quit. The core writes 0 to 0x60 and 0x68 when
it is loaded, not after a reset: the daemon writes them once a load.
It ignores 0x00, 0x28, 0x50, 0x70, 0x78 and 0x30 bit 32: no bin heap, no host-binned frames, no variable refresh.

The vblank counted at 0x2008 is the game's own (58.41 or 60.09 Hz), never HDMI's: it is the PPC's IRQ0.

Words of this core. 0x3000 to 0x4CFF are not free: from Pinedra's interface level 22 a program's own OSD lines are there.

| Offset | Written by | Content |
|---|---|---|
| 0x8000 | core | [31:0] SHARC status as the PPC reads it at 0x780C0000 (`comm_sharc[0]` with `dsp_state`); [47:32] SHARC writes counted; [63:48] `COMM` writes executed. Both counts are 0 at a session's start |
| 0x8008 | core | [15:0] Voodoo buffer swaps counted |

0x8000 is one 64-bit write, on every change. After the ARM sends a `COMM` write, a status with an older `COMM` count
is from before it: the emulated PPC's read waits for the count. The board's PPC never sees that gap, because its
write arrives at once. The ARM reads high word, low word, high word, and repeats if the high words differ.

## The picture

The game's swap command is always 0: swap at once. The core does it when its turn comes in the Voodoo's queue, and each line of the
picture is read from the buffer in front at that moment.

- At a vblank 0x2008 is written with the new count and the buffer the last line came from. At a swap it is written again, the same count
  with the new buffer. A swap just before that first write is already in it, and there is no second one. **Who waits for a vblank compares the count [15:0] alone**; who waits for a picture compares the address.
- The swap is 0.1 ms or less after the vblank as a rule (p50), 0.72 ms at p99, and can be later than the start of the picture, 1.32 ms after the
  vblank: then the old picture is above that line and the new one below **[M]** (times), simulated (the look).
- A frame without a new scene has no swap and no second write.
- From `1e5ffdd` on, the 3D picture is black from a load or a reset to the game's first swap, whatever address 0x200c has. The tile layer shows.
  An overlay drawn before that swap is not seen. In simulation, and seen on the board.
- Cores before `87441f1` took the buffer once a frame and wrote 0x2008 only at the vblank.

A buffer that has been swapped in is finished: the Voodoo does not touch it until the swap after, which has it cleared. In that time the ARM may
write to it. The port's overlay does, from a thread on CPU 1: it waits for a new address, reads what is under its panel, and writes
the panel back. 512 x 384 pixels, RGB565, 1,024 bytes a row, the top row first. The panel starts at row 8, 1.6 ms after the vblank.

## Commands

Header: [31:24] opcode, [23:16] A, [15:0] B, as in Pinedra's ring. Pinedra's opcodes end at 0x09; this core's start
at 0x80. Commands run in order, one after the other.

**A command never wraps.** One that would cross the ring's end is preceded by `NOP`s to the end, and starts at word 0.

| Opcode | Name | Words | Content |
|---|---|---|---|
| 0x00 | `NOP` | 1 | |
| 0x05 | `FENCE` | 3 | Address, value. Written when everything before it has been copied. It does not wait for the picture |
| 0x80 | `COPY` | 4 | A = target; byte offset in the target; DDR3 address (8-aligned); words |
| 0x81 | `WRITE` | 3 | A[7:4] = target, A[3:0] = byte enables (bit 3 is bits 31:24); byte offset; value |
| 0x82 | `READ` | 4 | A = target 0; byte offset; DDR3 address (8-aligned); words. A `FENCE` after it says the data is there |

The targets are `hw_sel` of `hornet_board`'s host port, and the byte offset over 4 is its `hw_addr`:

| Target | What |
|---|---|
| 0 | Shared RAM (PPC 0x78000000), the bank that is the PPC's at that point of the ring |
| 1 | `COMM` (PPC 0x780C0000), `WRITE` only: bank flip, SHARC interrupts and reset |
| 2 | K037122 registers, `WRITE` only |
| 3 | K037122 SRAM |
| 4 | K037122 character RAM, the bank in register 0x30 |
| 5 | CG ROM in SDRAM, `COPY` only, before the SHARC is released. Not a target of the host port |

- **The ring's order is the PPC's write order.** Scene writes, then the `COMM` write that flips the bank, then the next
  scene into the other bank. Nothing else is needed to keep the two banks apart, and data may be sent
  before the flip, while the SHARC still works on the other bank.
- Between two `COMM` writes the ARM gathers shared RAM writes, and sends each word once, with its last value, before the second. Tilemap and
  character RAM are gathered the same way between register or `COMM` writes. What is left goes at the frame's end.
- `READ` is for boot. In 9,000 frames of MAME with play the PPC reads shared RAM back 11,532 times, none after frame 196
  (`HOST_PORT.md`). 5,376 reads at frame 152 return what the PPC wrote: the ARM answers them from its own
  copy. 6,156 in frames 153-196 are of word 1, the SHARC's answer to a command, and need `READ`. One takes about a poll.
- A new epoch resets the board: SHARC held in reset, bank 0, tilemap registers 0. DDR3 bursts under way are
  drained first. CG ROM in SDRAM stays.

## Order of the ARM's stores

1. Data and ring words, through the driver's write-combined mapping ([`driver/src/dev.c`](../../../driver/src/dev.c), `map_wc`).
2. Flush: `dsb`, then a store to the L2 controller's Cache Sync register (`wc_flush`). A `dsb` alone is not enough.
3. Tail, through the strongly ordered mapping. This is the ready flag.

The flush empties the write buffers of the CPU it runs on, so one thread, pinned to one CPU, does all three. The overlay's thread flushes its own
stores and does not touch the ring.

The sender is our own, with the command lengths of the table above by the whole opcode. The SDK's `dev_submit` cannot send
this ring: it looks lengths up by the opcode's low three bits, takes `COPY` for 1 word and `WRITE` for 2, and may put `NOP`s
inside them at the ring's end. The check for it: every command, with 1 to 12 words left in the ring, as `es2devtest.c` in
Pinedra GPU's pull request 60 does.

A data buffer is free again when its `FENCE` value has been written. The tail never passes the head.

The core polls 0x30 at least every 16 us, also while the SHARC and Voodoo work. Pinedra's cores take 41 us. On the
board a fence is seen 9-12 us after the tail is stored (p50). What the polls cost the Voodoo's DDR3 reads is not measured.

## Inputs

MiSTer's main program takes every pad and hands it to the core. The core writes each event into the input ring in
Pinedra's format, and the ARM keeps the pads' state and builds the game's input bytes from it. The `J` line lists the game's
names in Pinedra's bit order, so that the ring reads the same as on their cores:

`J,Power Up,Shot,Missile,Pause,Test,Service,Coin,Start;` (A, B, X, Y, L, R, Select, Start)

`J`, not `J1`: `J1` makes MiSTer turn the keyboard into a joystick, and no key would reach the ring. The ARM maps the
ring's key events to MAME's default keys, which the core did before, and F9 to the overlay.

The core counts events from 0 after a load (not after the OSD's reset), and writes the count only with an event: until the first one, an
earlier core's is at 0x2000. The ARM therefore clears the entries' high words and sets 0x2000 to 0xFFFFFFFF when it starts, and takes every valid entry
up to the first new count.

DIP switches come from an `.mra`, which Pinedra Collection does not use to start a title. They become OSD options,
read at 0x2010:

- Bits 32:25 for the game's eight switches, each 0 for the port's default. The game's byte is 0x7B with those bits inverted.
  Bits 26 to 29 have no line in the OSD, and the ARM ignores 27, the harness: always JAMMA.
- Monitor Type is one of them, 24 kHz as 0 and 15 kHz as 1. The game reads it at power-on, so a change needs a reset.
- Bits 25 to 62 are a game's. Bits 24:1 are Pinedra's (7:1 the daemon's analog video options) and bit 63 is Quit.

## On the FPGA side

The input ring is written by `input_bridge.sv` of SPEC VR2 (LGPL-3.0, which this core's GPL-3.0-or-later can take in, with the notices
kept). The ring reader is new, `rtl/mister/arm_host.sv`: most of SPEC VR2's `cmd_proc.sv` is drawing.

`sys/` stays MiSTer's own. Hidden and held OSD lines are standard framework commands (0x2E, 0x29).
