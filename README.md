<p align="center"><img src="assets/branding/png/pinedra-banner.png" alt="Pinedra GPU" width="100%"></p>

# Pinedra GPU

Pinedra GPU is a 3D graphics processor for FPGAs. Its first target is the Terasic DE10-Nano, the board of
the MiSTer FPGA project, where it runs as a MiSTer core at 125 MHz (or at 100 MHz, the clock it was
designed for) and draws for programs on the board's ARM processor through an OpenGL driver.

## Two cores

This repository builds two cores from one design, each with a driver of its own. One is loaded at a time.

| | GL core | ES2 core |
|---|---|---|
| For | Programs that use OpenGL's fixed functions | Programs that need shaders |
| OpenGL | 1.x and ES 1.1 | ES 2.0, ES 1.1 and desktop 2.1 |
| For each pixel | Texture environment, fog and alpha test in hardware | A program (the fragment shader) |
| Driver | `libGL.so.1`, written for this GPU ([`driver/src/`](driver/src/)) | Mesa 21.3.9 with a Pinedra driver in it ([`driver/es2/`](driver/es2/README.md)) |
| Specification | [`doc/SPEC.md`](doc/SPEC.md) | [`doc/SPEC_ES2.md`](doc/SPEC_ES2.md), what differs from it |
| Guide for porters | [`sdk/docs/`](sdk/docs/) | [Chapter 12](sdk/docs/12-opengl-es2.md) |
| Download, complete with the core and its driver | [Pinedra SDK](https://github.com/catallo/pinedra-gpu/releases/latest) (tags `driver-v...`) | [Pinedra ES2](https://github.com/catallo/pinedra-gpu/releases?q=es2&expanded=true) (tags `es2-...`) |

The GL core is the default, and the one the SDK is made for. If a program can draw with fixed functions, use
that one.

A third core has a repository of its own:
[Pinedra GPU SPEC VR2](https://github.com/pinedra-collection/pinedra-gpu-spec-vr2) is built on this design
and takes the command words of the Dreamcast's and NAOMI's graphics chip, for decompiled games of these
machines.

## How it draws

<p align="center"><img src="doc/architecture.svg" alt="How Pinedra GPU draws a frame: the driver on the ARM, shared DDR3, the FPGA core with two pixel pipelines per tile, and the video outputs" width="760"></p>

The picture shows the GL core, and so do the figures below. The ES2 core has the same parts around its
pixel pipelines, and a shader core in their place.

The GPU does the rasterization half of the pipeline in hardware: triangle setup, binning into 32 x 32
pixel tiles, a Pineda rasterizer in 2 x 2 quads, perspective-correct interpolation, two texture stages
with bilinear and trilinear filtering, the texture environment, fog, alpha, depth and stencil tests,
blending, multisampling, and the write-out of each finished tile to the framebuffer in shared memory.
Transformation, lighting and clipping stay on the ARM, in the driver.

The core draws with two pixel pipelines, two pixels per clock: at 125 MHz 250 M pixels/s with one
bilinear texture, 125 M with two textures or trilinear. Its texture cache delivers 1,000 M bilinear texel
reads per second, and triangle setup in floating point handles about 1 M triangles per second. At
100 MHz, all of it is four fifths of that. The
FPGA is 98 % full in core 1.7.0 (41,003 of 41,910 ALMs, per Quartus). The GPU takes about 85 % of
the logic, and our own framework the rest. That framework
([`fpga/own/`](fpga/own/)) is written from scratch to MiSTer's interface: it talks to MiSTer's main program like any
core, and does HDMI with scaling, analog video, sound and the on-screen menu itself. MiSTer's own
framework is not part of the core.

This repository holds both halves of Pinedra GPU: the cores, and their drivers for the MiSTer's ARM, with
the runtime and the SDK and its porters' guide. Any program on the MiSTer's ARM can draw with them. Until
December 2026 the GL core's driver had a repository of its own,
[pinedra-driver](https://github.com/catallo/pinedra-driver), which keeps its releases up to 0.5.81.

There is also **[Pinedra Collection](https://github.com/pinedra-collection/collection)**, a separate
project: a collection of games, apps and demos for players, with a launcher, that runs on Pinedra GPU.
Each of its releases ships tested cores and drivers, as a game ships its engine. Its games run on the GL
core, on the ES2 core or on SPEC VR2, and it loads the right one for each.

## Writing programs for Pinedra

[`sdk/docs/`](sdk/docs/) is the guide for porters, and it begins with a
[quick start](sdk/docs/01-quick-start.md). It covers what the GPU does and what it costs, the OpenGL
functions and extensions the driver has, SDL2, the driver's own calls, environment variables, debugging
and shipping a port. It is written for the Pinedra SDK, the package of the built driver and runtime, the
GL core, the examples and the toolchain. The ES2 core has a [chapter of its own](sdk/docs/12-opengl-es2.md)
there and comes in a release of its own. Both are on the
[Releases page](https://github.com/catallo/pinedra-gpu/releases). A new GL core comes with the SDK. The pages
`v1.6.2` to `v1.7.0` are from before that and hold the core alone. The releases up to 0.5.81 are on
[pinedra-driver's](https://github.com/catallo/pinedra-driver/releases).

## What is here

| Folder | What |
|---|---|
| [`doc/SPEC.md`](doc/SPEC.md) | The architecture specification: formats, algorithms, rounding and ordering, normative |
| [`doc/SPEC_ES2.md`](doc/SPEC_ES2.md) | What differs from it in the OpenGL ES 2.0 profile (the ES2 core), normative for that |
| [`model/pinedra/`](model/pinedra/) | The specification's executable form, bit-exact, in pure Python without dependencies, and the host side of the driver as the model has it ([`model/pinedra/gl/`](model/pinedra/gl/)), which the driver is a C port of. [`model/pinedra/es2/`](model/pinedra/es2/) is the ES2 profile's, [`model/es2_c/`](model/es2_c/) the same in C for its driver's checks |
| [`tests/`](tests/) | The model's tests and the golden scenes ([`tests/scenes/`](tests/scenes/)) |
| [`rtl/`](rtl/) | The GPU in SystemVerilog: setup, binner, rasterizer, interpolation, texturing, shading, the tile renderer, scan-out. [`rtl/es2/`](rtl/es2/) has the ES2 profile's own blocks, the shader core among them |
| [`fpga/own/`](fpga/own/) | Our own framework, the MiSTer core around the GPU: the top level, the link to MiSTer's main program, HDMI with scaling, the on-screen menu, sound, analog video, and the Quartus project |
| [`sim/`](sim/) | Verilator benches, one per block and a few for the whole core (`sim/es2_*`: the ES2 profile's) |
| [`tools/`](tools/) | Trace replay and comparison ([`tools/replay_trace.py`](tools/replay_trace.py), [`tools/compare_png.py`](tools/compare_png.py)), device tools ([`tools/core/`](tools/core/)), timing probes and seed sweeps ([`tools/probe/`](tools/probe/)) |
| [`driver/`](driver/) | The driver: the library ([`driver/src/`](driver/src/), with the device and its command ring in `dev.c`, the driver thread on the second core, the fast path, the start animation and the overlay), its headers ([`driver/include/`](driver/include/)), `pndreplay` to replay a recorded call stream ([`driver/replay/`](driver/replay/)), the host checks and the tools for the MiSTer ([`driver/tools/`](driver/tools/)), the build container ([`driver/docker/`](driver/docker/)) |
| [`driver/es2/`](driver/es2/) | The ES2 profile's driver: the Gallium driver for Mesa 21.3.9, its build and its checks ([README](driver/es2/README.md)) |
| [`sdk/`](sdk/) | The porters' guide ([`sdk/docs/`](sdk/docs/)), the SDK's header and examples, its CMake toolchain file and container script |
| [`ports/runtime/`](ports/runtime/) | The runtime the ports share: the build of `libGL.so.1` and `libGLU.so.1` (`glu.c`), SDL2 2.30.9 with the Pinedra video, joystick and sound drivers (`sdl2-2.30.9-pinedra.patch`), SDL2_image, SDL2_mixer, sdl12-compat, OpenAL Soft, the MIDI instruments |
| [`doc/`](doc/) | Besides the specification: the core's data formats and memory map ([`CORE.md`](doc/CORE.md)), the timing rules ([`TIMING.md`](doc/TIMING.md)), the framework's description ([`FRAMEWORK_INTERFACE.md`](doc/FRAMEWORK_INTERFACE.md)), the driver thread ([`DRIVER_THREAD.md`](doc/DRIVER_THREAD.md)) and the SDL2 drivers ([`SDL2.md`](doc/SDL2.md)) |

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

Each folder in [`sim/`](sim/) is a Verilator bench with its own `Makefile`. The benches check a block bit for bit
against vectors the model writes, or against the model's picture of a whole frame:

```sh
make -C sim/quad_coverage              # build and run one bench
make -C sim/core_ring SCENE=gradients  # the whole core on a golden scene, through the command ring
```

The benches are kept working with Verilator 5.032 (Ubuntu 24.04's 5.020 fails on some of them). The
CI runs them in the Verilator project's image, `verilator/verilator:v5.032` ([`.github/run_benches.sh`](.github/run_benches.sh)).
Benches that compare a block with its earlier version take that version from [`sim/ref/`](sim/ref/). The benches of
the whole framework ([`sim/own_top`](sim/own_top/), [`sim/own_flt`](sim/own_flt/), [`sim/own_ana`](sim/own_ana/)) run for a quarter of an hour or more
each.

## Building the cores

The cores are built with Quartus Prime Lite 17.0 in the `ryanfb/quartus-mister` Docker image, which is
the toolchain MiSTer cores use. [`fpga/own/build.sh`](fpga/own/build.sh) runs the steps inside the container:

```sh
cd fpga/own
./build.sh syn        # analysis and synthesis only, a quick check
./build.sh asm        # the whole compile: output_files/Pinedra.rbf
```

`build.sh asm` fails when timing is not met (exit status 2). The device is nearly full, so the
placement depends on the fitter's seed: [`tools/probe/own_sweep.sh`](tools/probe/own_sweep.sh)
compiles several seeds side by side on a build machine reached by ssh (`PND_BUILD_HOST`) and tabulates
their slack. [`doc/TIMING.md`](doc/TIMING.md) has the design rules for 100 MHz and the way new blocks are closed. The
125 MHz core is the same design compiled with the Verilog macro `PND_CLK125` (`MACROS=PND_CLK125` for the
sweep): its scanout and video meter keep the 25 MHz pixel timing, and it reports its clock to the driver
([`doc/FRAMEWORK_INTERFACE.md`](doc/FRAMEWORK_INTERFACE.md) section 29, [`doc/CORE.md`](doc/CORE.md)'s 0x58).

The ES2 core is the same project compiled with the macro `PND_ES2` (`MACROS=PND_ES2` for the sweep, or
the line `set_global_assignment -name VERILOG_MACRO "PND_ES2=1"` in `Pinedra.qsf`): `build.sh` then takes
the profile's file list, makes its tables and gives the core its own name and version
([`doc/SPEC_ES2.md`](doc/SPEC_ES2.md) section 8). With `PND_CLK125` as well it is the 125 MHz build.

After a compile that met timing, `./build.sh cores` makes the core files a release carries
(`output_files/cores/`, named in [`fpga/confstr/cores.txt`](fpga/confstr/cores.txt)). To try one on a MiSTer with games, install Pinedra
Collection and put the new `Pinedra Collection.rbf` in place of its file in `/media/fat/pinedra/config/`.
Collection's driver and launcher work with it as long as the core's interface ([`doc/CORE.md`](doc/CORE.md)) stays the
same.

## Building the driver

**On the PC.** `make` builds the driver against an emulated device, with `pndreplay` and the host
checks, in `driver/build/host/`. It needs a C compiler and make:

```sh
make -C driver
for t in driver/tools/*test.sh; do bash "$t" || echo "FAILED: $t"; done
```

The host checks run the driver's calls and compare the packets it writes: two ways of saying the same
thing against each other, or the driver against the model.

**For the MiSTer.** The ARM builds run in the `pinedra-arm` container. Docker is all the PC needs:

```sh
docker build -t pinedra-arm driver/docker
make -C driver arm                         # pndreplay and the tools for the MiSTer: driver/build/arm/
ports/runtime/build.sh work gl             # libGL.so.1 and libGLU.so.1: work/runtime/lib/
ports/runtime/build.sh work                # the whole runtime: SDL2, its add-ons, OpenAL Soft, SDL 1.2
```

To try a driver on a MiSTer with games that use it, install Pinedra Collection, which brings a core
and a driver, and copy `work/runtime/lib/libGL.so.1` over the one in `/media/fat/pinedra/lib/`. Keep a
copy of the file you replace: update_all or the offline installer's repair puts the released one back.

**The ES2 core's driver** is a build of its own in the same container. It downloads Mesa 21.3.9 the first
time:

```sh
driver/es2/build.sh work                   # the MiSTer's libraries: work/es2/arm/lib/
driver/es2/build.sh work host              # the PC build, on the profile's model in C
driver/es2/tests/run.sh work               # its checks, on the PC build
```

## Contributing

Pull requests are welcome: see [`CONTRIBUTING.md`](CONTRIBUTING.md). Bug reports go to the issues.

## Licences

The core, the model and the tools are under the GNU General Public License, version 3 ([`COPYING`](COPYING)).
The driver, the SDK's files and the runtime's own files are under the GNU Lesser General Public License,
version 3 ([`COPYING.LESSER`](COPYING.LESSER)), and programs that link the driver keep their own licences. [`NOTICE.md`](NOTICE.md)
names the folders, and what has other terms: files generated by Intel's tools, the SDL2 patch, the
libraries the runtime builds, and the logo.
