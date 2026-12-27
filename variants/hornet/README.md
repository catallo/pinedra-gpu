# The Hornet variant

A core that takes the place of the graphics side of Konami's Hornet board, for a port of Gradius IV that runs on the
MiSTer's ARM. The program there does what the board's PowerPC 403 and its sound board did. The FPGA has the rest:

| Block | What | Folder |
|---|---|---|
| SHARC | the ADSP-21062 that does the game's geometry, a pipelined core at 51.2 MHz ([`docs/SHARC_V2.md`](docs/SHARC_V2.md)) | `rtl/cpu/` |
| Rasteriser | the part of 3dfx's Voodoo 1 that the game uses, at 64 MHz ([`docs/RASTER.md`](docs/RASTER.md)) | `rtl/raster/` |
| Board | the shared RAM, the K037122 tilemap, the video timing and the picture | `rtl/board/` |
| Memory, link | DDR3, SDRAM, and the reader of the command ring | `rtl/mister/` |

It does not draw with Pinedra GPU's rasteriser. What it shares with it is the way in: the control block, the command
ring, fences, the input ring and the OSD's words, as `doc/CORE.md` has them, with a tag of its own, "PHNT".
`rtl/pinedra/` has two of Pinedra's files, unmodified, from Pinedra GPU SPEC VR2
([`PROVENANCE.md`](rtl/pinedra/PROVENANCE.md)).

- [`docs/INTERFACE.md`](docs/INTERFACE.md): what the ARM and the core say to each other, with a picture of one frame.
- [`docs/HOST_PORT.md`](docs/HOST_PORT.md): the port behind the ring reader, and what the specification leaves open.
- [`docs/HACKS.md`](docs/HACKS.md): where the core is not what the hardware is.

The behaviour follows MAME's Hornet driver, its Voodoo and its SHARC. The core is developed in
[Arcade-KonamiHornet_MiSTer](https://github.com/ppriest/Arcade-KonamiHornet_MiSTer), and the documents and comments
here also name files that are only there: its roadmap, its comparisons with MAME and the benches that need ROM data.
There is no ROM data here, and the core does nothing without the ARM program, which is not here either.

## Building

`./build.sh` compiles `output_files/KonamiHornet.rbf` with Quartus Prime Lite 17.0.2. `./build.sh 5` does it with the
fitter's seed 5; the project has 1. Unlike Pinedra GPU, this core is built on MiSTer's own framework. `build.sh`
fetches it, unmodified, from `Template_MiSTer` at a fixed commit.

The device is about 90 % full, and timing depends on the seed. `build.sh` does not check it: read
`output_files/KonamiHornet.sta.summary`.

## Benches

`make -C sim` builds and runs the three that need no ROM data, with Verilator: `host_tb` (random command rings
through `arm_host`), `ddr3_tb` and `sdram_tb` (random traffic, every word read is checked).
