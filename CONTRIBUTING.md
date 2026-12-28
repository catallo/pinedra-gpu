# Contributing

Thank you for helping. Bug reports, fixes, tests, missing GL functions, faster paths, new features and
better documentation are all welcome.

## How changes get in

- Every change, ours included, comes in as a pull request against `main`. A pull request needs the CI to
  pass ("CI result"): the model's tests, the golden scenes, the Verilator benches, the driver's host
  build and its checks, the ARM build and a secret scan.
- A change to the core that goes onto a device says how it was tested: which benches, and for a change
  to the hardware, the fitter seed, the timing report's worst slacks and what was checked on a MiSTer.
- A change to the driver that alters what reaches the GPU is tested on a MiSTer before it is merged.
  Say what you tested, on which release of Pinedra GPU, and with which programs.
- Contributions are under the licence of the files you change (GitHub's terms): the GNU General Public
  License, version 3, for the core, the model and the tools, the GNU Lesser General Public License,
  version 3, for the driver, the SDK and the runtime, and SDL's zlib licence for the SDL2 patch
  ([`NOTICE.md`](NOTICE.md) names the folders). There is no contributor agreement to sign.

## Ground rules

- **Spec first.** [`doc/SPEC.md`](doc/SPEC.md) is normative and [`model/pinedra/`](model/pinedra/) is its executable form. A change of
  behaviour changes both in the same pull request, with an entry in the specification's decisions log
  (its section 12). The RTL follows the model bit for bit, and a block's bench shows it. For the ES2
  profile the same holds with [`doc/SPEC_ES2.md`](doc/SPEC_ES2.md) and [`model/pinedra/es2/`](model/pinedra/es2/), and nothing in the profile
  changes the GL core's pictures, speed or size.
- **The packets stay the model's.** The driver is a C port of the driver model ([`model/pinedra/gl/`](model/pinedra/gl/)),
  and for the same calls both write the same packets, to the bit. [`driver/tools/canon_log.py`](driver/tools/canon_log.py) writes
  the model's packets as a canonical log to compare with `pndreplay --emulate --canon`. A change of
  behaviour changes the driver and the model in the same pull request.
- **The GPU's limits are the specification's.** Where a GL feature has no hardware behind it, the
  driver does it on the ARM or says so ([`sdk/docs/03-opengl.md`](sdk/docs/03-opengl.md)), and an extension is announced only
  when the driver gives what it promises.
- **100 MHz.** The core's clock is 100 MHz, and every new block meets it on its own before it is
  integrated ([`doc/TIMING.md`](doc/TIMING.md): the design rules, the stage plan and the timing probes).
- **The device is nearly full.** The DE10-Nano's FPGA has little logic, DSP and memory left. Say what a
  change costs in ALMs, DSP blocks and memory blocks (the fitter's summary).
- **Speed counts.** The driver runs on a Cortex-A9 that also runs the game. Say what a change costs or
  saves, measured with the tools in [`driver/tools/`](driver/tools/) where it touches a hot path.
- **The guide stays true.** A change that a program can see updates [`sdk/docs/`](sdk/docs/).
- **No generated files in Git** besides the ones already there ([`fpga/own/ip/`](fpga/own/ip/), the vectors a bench
  keeps). Build outputs, core files, Quartus databases and binaries stay out.

## Style

SystemVerilog with `always_ff` and `always_comb`, four spaces, lines up to about 120 columns. C (gnu11)
the same, without floating-point contraction (`-ffp-contract=off`): the arithmetic is the model's.
Python 3 without dependencies outside the standard library. Comments say what and why in plain English.
