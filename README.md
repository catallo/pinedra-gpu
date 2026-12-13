<p align="center"><img src="assets/branding/png/pinedra-banner.png" alt="Pinedra GPU" width="100%"></p>

# Pinedra GPU

Pinedra GPU is a fixed-function 3D graphics processor for FPGAs, in the class of OpenGL ES 1.1. Its
first target is the Terasic DE10-Nano, the board of the MiSTer FPGA project, where it runs as a MiSTer
core at 125 MHz (or at 100 MHz, the clock it was designed for) and draws for programs on the board's ARM
processor through an OpenGL driver.

<p align="center"><img src="doc/architecture.svg" alt="How Pinedra GPU draws a frame: the driver on the ARM, shared DDR3, the FPGA core with two pixel pipelines per tile, and the video outputs" width="760"></p>

The GPU does the rasterization half of the pipeline in hardware: triangle setup, binning into 32 x 32
pixel tiles, a Pineda rasterizer in 2 x 2 quads, perspective-correct interpolation, two texture stages
with bilinear and trilinear filtering, the texture environment, fog, alpha, depth and stencil tests,
blending, multisampling, and the write-out of each finished tile to the framebuffer in shared memory.
Transformation, lighting and clipping stay on the ARM, in the driver.

The core draws with two pixel pipelines, two pixels per clock: at 125 MHz 250 M pixels/s with one
bilinear texture, 125 M with two textures or trilinear. Its texture cache delivers 1,000 M bilinear texel
reads per second, and triangle setup in floating point handles about 1 M triangles per second. At
100 MHz, all of it is four fifths of that. The
FPGA is 99 % full in core 1.6.2 (41,305 of 41,910 ALMs, per Quartus). The GPU takes about 85 % of
the logic, and our own framework the rest. That framework
(`fpga/own/`) is written from scratch to MiSTer's interface: it talks to MiSTer's main program like any
core, and does HDMI with scaling, analog video, sound and the on-screen menu itself. MiSTer's own
framework is not part of the core.

Pinedra GPU is two repositories. This one holds the core, and
**[pinedra-driver](https://github.com/catallo/pinedra-driver)** the driver for the MiSTer's ARM (an
OpenGL 1.x library, `libGL.so.1`), the runtime and the SDK with its porters' guide. Any program on the
MiSTer's ARM can draw with them.

There is also **[Pinedra Collection](https://github.com/pinedra-collection/collection)**, a separate
project: a collection of games, apps and demos for players, with a launcher, that runs on Pinedra GPU.
Each of its releases ships a tested core and driver, as a game ships its engine.

## What is here

| Folder | What |
|---|---|
| `doc/SPEC.md` | The architecture specification: formats, algorithms, rounding and ordering, normative |
| `model/pinedra/` | The specification's executable form, bit-exact, in pure Python without dependencies, and the host side of the driver as the model has it (`model/pinedra/gl/`) |
| `tests/` | The model's tests and the golden scenes (`tests/scenes/`) |
| `rtl/` | The GPU in SystemVerilog: setup, binner, rasterizer, interpolation, texturing, shading, the tile renderer, scan-out |
| `fpga/own/` | Our own framework, the MiSTer core around the GPU: the top level, the link to MiSTer's main program, HDMI with scaling, the on-screen menu, sound, analog video, and the Quartus project |
| `sim/` | Verilator benches, one per block and a few for the whole core |
| `tools/` | Trace replay and comparison (`tools/replay_trace.py`, `tools/compare_png.py`), device tools (`tools/core/`), timing probes and seed sweeps (`tools/probe/`) |
| `doc/` | Besides the specification: the core's data formats and memory map (`CORE.md`), the timing rules (`TIMING.md`), the framework's description (`FRAMEWORK_INTERFACE.md`) |

## The model and its tests

Python 3 is all the model needs:

```sh
python3 tests/run_tests.py             # every test (pytest works too, where it is installed)
python3 tests/run_tests.py gl          # the files whose names contain "gl"
python3 tests/scenes/render.py         # the golden scenes against their recorded checksums
```

`tests/scenes/render.py --update` records the scenes again. A change that alters a scene's picture says
why in its commit message.

## The benches

Each folder in `sim/` is a Verilator bench with its own `Makefile`. The benches check a block bit for bit
against vectors the model writes, or against the model's picture of a whole frame:

```sh
make -C sim/quad_coverage              # build and run one bench
make -C sim/core_ring SCENE=gradients  # the whole core on a golden scene, through the command ring
```

The benches are kept working with Verilator 5.032 (Ubuntu 24.04's 5.020 fails on some of them). The
CI runs them in the Verilator project's image, `verilator/verilator:v5.032` (`.github/run_benches.sh`).
Benches that compare a block with its earlier version take that version from `sim/ref/`. The benches of
the whole framework (`sim/own_top`, `sim/own_flt`, `sim/own_ana`) run for a quarter of an hour or more
each.

## Building the core

The core is built with Quartus Prime Lite 17.0 in the `ryanfb/quartus-mister` Docker image, which is
the toolchain MiSTer cores use. `fpga/own/build.sh` runs the steps inside the container:

```sh
cd fpga/own
./build.sh syn        # analysis and synthesis only, a quick check
./build.sh asm        # the whole compile: output_files/Pinedra.rbf
```

`build.sh asm` fails when timing is not met (exit status 2). The device is nearly full, so the
placement depends on the fitter's seed: `tools/probe/own_sweep.sh`
compiles several seeds side by side on a build machine reached by ssh (`PND_BUILD_HOST`) and tabulates
their slack. `doc/TIMING.md` has the design rules for 100 MHz and the way new blocks are closed. The
125 MHz core is the same design compiled with the Verilog macro `PND_CLK125` (`MACROS=PND_CLK125` for the
sweep): its scanout and video meter keep the 25 MHz pixel timing, and it reports its clock to the driver
(`doc/FRAMEWORK_INTERFACE.md` section 29, `doc/CORE.md`'s 0x58).

After a compile that met timing, `./build.sh cores` makes the core files a release carries
(`output_files/cores/`, named in `fpga/confstr/cores.txt`). To try one on a MiSTer with games, install Pinedra
Collection and put the new `Pinedra Collection.rbf` in place of its file in `/media/fat/pinedra/config/`.
Collection's driver and launcher work with it as long as the core's interface (`doc/CORE.md`) stays the
same.

## Contributing

Pull requests are welcome: see `CONTRIBUTING.md`. Bug reports go to the issues.

## Licences

The core, the model and the tools are under the GNU General Public License, version 3 (`COPYING`).
Files generated by Intel's tools and the logo have their own terms: `NOTICE.md`.
