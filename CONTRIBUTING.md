# Contributing

Thank you for helping. Bug reports, fixes, tests and new features are all welcome.

## How changes get in

- Every change, ours included, comes in as a pull request against `main`. A pull request needs the CI to
  pass ("CI result"): the model's tests, the golden scenes, the Verilator benches and a secret scan.
- A change to the core that goes onto a device says how it was tested: which benches, and for a change
  to the hardware, the fitter seed, the timing report's worst slacks and what was checked on a MiSTer.
- Contributions are under the repository's licence (GitHub's terms: what you contribute is under the
  licence of the files you change, the GNU General Public License, version 3). There is no contributor
  agreement to sign.

## Ground rules

- **Spec first.** `doc/SPEC.md` is normative and `model/pinedra/` is its executable form. A change of
  behaviour changes both in the same pull request, with an entry in the specification's decisions log
  (its section 12). The RTL follows the model bit for bit, and a block's bench shows it.
- **100 MHz.** The core's clock is 100 MHz, and every new block meets it on its own before it is
  integrated (`doc/TIMING.md`: the design rules, the stage plan and the timing probes).
- **The device is nearly full.** The DE10-Nano's FPGA has little logic, DSP and memory left. Say what a
  change costs in ALMs, DSP blocks and memory blocks (the fitter's summary).
- **No generated files in Git** besides the ones already there (`fpga/own/ip/`, the vectors a bench
  keeps). Build outputs, core files and Quartus databases stay out.
- **The driver.** The packets the GPU reads are defined in `doc/SPEC.md`. The driver
  ([pinedra-driver](https://github.com/catallo/pinedra-driver)) and the model's host side
  (`model/pinedra/gl/`) write the same packets for the same calls, so a change to a packet changes
  both repositories.

## Style

SystemVerilog with `always_ff` and `always_comb`, four spaces, lines up to about 120 columns. Python 3
without dependencies outside the standard library. Comments say what and why in plain English.
