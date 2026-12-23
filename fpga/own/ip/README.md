# fpga/own/ip: Intel's blocks

Made by Intel's own generator from our settings; but for `pll_one.sh` nothing
of them is written by hand, and nothing comes from `fpga/sys/`.

| File | What | Made by |
|---|---|---|
| `pnd_hps_fpga_interfaces.sv` | the HPS's FPGA-side interfaces: the two general-purpose words, the 100 MHz user clock, the resets, three memory ports (128, 64, 64 bits, Avalon-MM), the interrupts, I2C 2, SPI master 0 and UART 1 routed into the FPGA | `hps_gen.tcl` |
| `core_pll_u.v` | the core's clocks: an integer PLL from 50 MHz, 100 MHz for the core, 25 MHz for its analog video and 200 MHz for the core's `clk_2x` (since 2026-11-17, section 22 of the description), all three without a phase shift (a quarter and twice, edge on edge) | `ip_gen.tcl` |
| `hdmi_pll_u.v` | the HDMI pixel clock's PLL: fractional, from 50 MHz, 148.5 MHz to begin with, reconfigurable | `ip_gen.tcl` |
| `pll_cfg.v` | Intel's PLL Reconfig block, as set here (its two source files are taken from the Quartus installation, `intel.qip`) | `ip_gen.tcl` |
| `pll_one.sh` | makes `pll_core_one.v`, that block's core for one C counter a reconfiguration, from the installation's file at each build | by hand |
| `audio_pll_u.v` | the audio clock: 24.576 MHz from 50 MHz | `ip_gen.tcl` |
| `clk_sel_u.v` | a clock multiplexer that changes over without a glitch (inputs 2 and 3 take PLL clocks) | `ip_gen.tcl` |
| `intel.qip` | the files for Quartus, the PLLs' assignments, and where the HPS's interface blocks sit in the chip | from the generator's `.qip` files |
| `intel.sdc` | the HPS's clocks and the false paths its timing library needs | from the generator's `.sdc` |

To make them again (Quartus 17.0, in the build server's container):

    qsys-script --script=hps_gen.tcl && qsys-generate pnd.qsys --synthesis=VERILOG --output-directory=out
    qsys-script --script=ip_gen.tcl  && for n in core_pll hdmi_pll pll_cfg audio_pll clk_sel; do
        qsys-generate $n.qsys --synthesis=VERILOG --output-directory=out_$n; done

`qsys-generate` of the HPS ends with errors about the HPS's own memory
calibration software, which a MiSTer core does not carry (the HPS is set up
by its boot loader): `out/synthesis/submodules/pnd_hps_fpga_interfaces.sv`
and `.sdc` are there all the same, and they are all that is used. Of the
others the files in `out_*/synthesis/submodules/` are used as they are.

A PLL's file names its outputs' frequencies, phases and duty cycles only;
the counters behind them are the generator's choice, which it writes as
derived parameters into the `.sopcinfo` beside the `.qsys`. For the core's
PLL with its three outputs (2026-11-17): M 8, N bypassed, the VCO's
post-divider 2 (the counters fed with 400 MHz, the VCO at 800 MHz), C0 4
(100 MHz), C1 16 (25 MHz), C2 2 (200 MHz), each counter starting on the same
VCO phase. With two outputs it had been M 6 (300 MHz, the VCO at 600), C0 3,
C1 12; 200 MHz does not divide 300. The other four blocks came out of that
day's run byte for byte as they are here.

Which numbered I2C, SPI and UART the description's placements mean was
found by generating all of them once: `X52_Y60` is I2C 2, `X52_Y72` SPI
master 0, `X52_Y67` UART 1.

Three things learned on the way: a PLL's clock may enter the clock
multiplexer only at inputs 2 and 3; without its enable input the generated
block's own gating at a change-over is dropped by Quartus (a critical warning
says so), which leaves a plain multiplexer; and of the chip's clock
multiplexers only one can be reached by both the core's PLL and the HDMI
PLL (the fitter could not place a second), so there is one, for the HDMI
pins' clock.
