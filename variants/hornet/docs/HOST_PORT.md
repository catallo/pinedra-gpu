# The host port

The PPC403 side of the board runs on the ARM. `rtl/board/hornet_board.sv` takes what the PPC writes
to the CG board on a stream of writes, answers its reads of the shared RAM, and gives the rest as
status. All signals are on `clk` (clk_sys, 64 MHz).

## Writes

Taken in order, one a clock at most, on a clock with `hw_valid && hw_ready`.

| Signal | Bits | Meaning |
|---|---|---|
| `hw_valid`, `hw_ready` | 1, 1 | low `hw_ready`: `run` is low, or a character RAM write is waiting for port A |
| `hw_sel` | 3 | target, below |
| `hw_addr` | 16 | word address in the target's window |
| `hw_be` | 4 | byte enables, `hw_be[3]` = bits 31:24 (the PPC's byte 0) |
| `hw_wdata` | 32 | data |

| `hw_sel` | Target | PPC address | `hw_addr` |
|---|---|---|---|
| 0 | shared RAM, the host's bank | 0x78000000 | 13:0 |
| 1 | konppc comm register | 0x780C0000 | 0 (others are ignored) |
| 2 | K037122 register | 0x74000000 | 5:0 |
| 3 | K037122 SRAM (tilemap, palette) | 0x74020000 | 14:0 |
| 4 | character RAM | 0x74040000 | 15:0, under the bank in register 0x30 |

The character RAM's bank is `k037122_reg[12][2:0]` when the write is taken, so a sender must keep
register writes and character RAM writes in the order the PPC made them.

A comm write (`cgboard_dsp_comm_w_ppc`), by byte enable:

| Bits | Effect |
|---|---|
| 31 | `dsp_state` bit 4 set |
| 29 | the K033906 window shows its registers |
| 28 | the SHARC runs; 0 to 1 resets it and starts its boot from shared RAM |
| 26, 25 | SHARC IRQ requests |
| 24 | the shared RAM bank flip |
| 22 | latched as `enable_3d`, which nothing uses (as with the PPC) |
| 7:0 | `comm_ppc[0]`, which the SHARC reads |

## Reads

`hr_valid`, `hr_ready`, `hr_addr[13:0]`: a word of the host's shared RAM bank. `hr_rdata` with
`hr_rvalid` the clock after the read is taken. It sees every write taken before it, and waits while a
shared RAM write is offered.

## Status

| Signal | Bits | Meaning |
|---|---|---|
| `st_comm` | 32 | 0x780C0000 as the PPC reads it: `comm_sharc[0]`, `dsp_state` in 23:16 |
| `st_vblanks` | 16 | vblanks started since reset (the PPC's IRQ0) |
| `st_swaps` | 16 | swapbufferCMDs written to the Voodoo since reset, not buffers shown |

| `st_dsp_wr` | 16 | the SHARC's writes of `comm_sharc[0]` since reset |

The game's input bytes and DIP switches are the ARM's (below).

## What the sender must do

- Send no konppc access (shared RAM or comm) while sysreg 7 selects a board other than 0. The game
  selects id 2 at boot (frames 136-150 in MAME) and makes eight comm writes then, which MAME does not
  give to board 0. K037122 writes go through whatever the id.
- Wait on `st_comm` where the PPC polled it: the SHARC's progress is the only flow control between
  the shared RAM banks.

## The ring: `rtl/mister/arm_host.sv`

The ARM reaches the port through DDR3: Pinedra's control block (0x31000000), command ring and input
ring. The words and commands are specified in `INTERFACE.md`. The module knows
nothing of the board, so a test core can use it: it has one wide master of `hornet_ddr3`, the `hw_*` and
`hr_*` ports above with a 22-bit `hw_addr` and target 5 (the CG ROM), the status inputs, and `hps_io`'s
inputs. What the specification leaves open:

| | |
|---|---|
| Poll | `POLL` clocks (1,024: 16 us), first on its own port, so neither a COPY nor status writes hold it up |
| READ | the ARM's wait is a whole poll interval, as its tail store follows the last fence: 1,023 clocks at `POLL` 1,024 and 128 at 128 in `board_tb`. Make one READ of consecutive words. The game needs it at boot only (MAME, 9,000 frames with play): 5,376 reads at frame 152 of what the PPC itself wrote, and 6,156 in frames 153-196 of word 1, which the SHARC writes in answer to each command |
| Session | begins with an epoch other than the one in memory when the core came up; the board is reset; the ring's address and size are read after that |
| No session | 0x38 has epoch 0xFFFFFFFF, after a load and after the OSD's or the HPS's reset, which ends the session. The ARM sees it there and starts another |
| Unknown command, or a target the command cannot have | bit 33 of 0x18, and nothing more is executed until the next epoch (its length is not known) |
| A command across the ring's end | read like any other, though the ARM never sends one: it fills to the end with `NOP`s |
| 0x18, 0x38 | written when the reader has caught up with the tail and after each `FENCE` |
| 0x8000 | the SHARC's write count is `st_dsp_wr`: `comm_sharc[0]` only, not the bank word; both counts are 0 at a session's start. Written before the epoch is acknowledged |
| 0x60, 0x68 | cleared when the core is loaded, not by a reset: the daemon writes them once a load |
| 0x2008 | written just after each vblank starts, count and buffer, and again with the same count when a line of the frame first comes from another buffer. The game swaps after the vblank, so the word of the vblank itself names the buffer of the frame that ended, and the second one the buffer of the frame to come. After a reset the picture is black behind the tilemap until the first swap, whatever buffer the word names |
| 0x2018 | the OSD's "Reset and close OSD" flips bit 0 |
| 0x2020-0x2037 | 0 (Pinedra's debug words) |
| Addresses | 0x30000000 plus the low 28 bits, whatever the command says |

The keyboard comes as key events only (`J` in CONF_STR, not `J1`); player 2's pad as type 5.

The game's DIP byte is `0x7B ^ status[32:25]`: Monitor Type bit 25, Screen Flip (V) 30,
(H) 31, Skip Post 32; bits 26 to 29 have no line. 27 is the harness, 0 for
JAMMA; the ARM ignores it.

## Checking it

In the core's own repository `sim/board_tb +host=<recording>` replays the PPC's side of a run of the board that still had the PPC;
the format is at the replay in `sim/board_tb/main.cpp`. The recordings come from `+hostrec=` in the
commit named at the top of that file and hold ROM data, so they are not in any repository.

With `+ring +ddr3` the same recording goes through `arm_host` and a model of the ARM. `sim/host_tb` runs
`arm_host` alone on random rings.
