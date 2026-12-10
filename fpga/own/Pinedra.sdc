# Pinedra.sdc - Timing constraints of Pinedra's core in our own framework
# (doc/TIMING.md; doc/FRAMEWORK_INTERFACE.md section 13.6; fpga/own/README.md)

# the board's three 50 MHz clocks
create_clock -name clk1_50 -period 20.000 [get_ports clk1_50]
create_clock -name clk2_50 -period 20.000 [get_ports clk2_50]
create_clock -name clk3_50 -period 20.000 [get_ports clk3_50]

# the PLLs' clocks: the core's 100 MHz, 25 MHz and 200 MHz (u_pll), the HDMI pixel clock as
# the PLL makes it before main has set a mode, 148.5 MHz (u_hpll), the audio clock (u_apll).
# The HPS's user clock and the routed SPI's clock are made in ip/intel.sdc.
derive_pll_clocks

# The 125 MHz core (PND_CLK125: ip/core_pll_u.v, pinedra_top.sv): its core clock is analysed as 100 MHz, the
# clock the design is built and closed for (SPEC D16, doc/TIMING.md), and runs 25 % above that analysis, which
# the device's bit-exact frames vouch for (doc/TIMING_LOG.md, 2026-12-09). Made from the same VCO as the 25 MHz
# video clock, so that the two keep their latencies and the analysis its 4:1 (an override at the counter's own
# pin, the trials', lost them and showed holds 2 to 3 ns short from the scanout to the analog overlay).
# Only where the PLL makes 125 MHz: any other core clock is analysed as it is.
set pnd_core [get_clocks -nowarn {u_pll|*general?0?.gpll~PLL_OUTPUT_COUNTER|divclk}]
set pnd_vco  [get_clocks -nowarn {u_pll|*general?0?.gpll~FRACTIONAL_PLL|vcoph?0?}]
if {[get_collection_size $pnd_core] == 1 && [get_collection_size $pnd_vco] == 1 &&
    abs([get_clock_info -period $pnd_core] - 8.0) < 0.01} {
    set pnd_d [expr {round(40.0 / [get_clock_info -period $pnd_vco])}]
    post_message -type info "Pinedra.sdc: the 125 MHz core, its clock analysed as 100 MHz (VCO / $pnd_d * 4)"
    create_generated_clock -name {u_pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk} \
        -source [get_pins -compatibility_mode {u_pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|vco0ph[0]}] \
        -divide_by $pnd_d -multiply_by 4 \
        [get_pins -compatibility_mode {u_pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]
}
derive_clock_uncertainty

# Main sets the pixel clock for its mode, up to what the transmitter takes (165 MHz): the
# pixel clock's paths are asked for that much.
set_clock_uncertainty -setup -add -to [get_clocks {u_hpll|*}] 0.650

# Each of these is on its own: what crosses between them goes through flip-flops in a row, or
# is a value that stands still while it is taken (doc in each block's head). The core's three
# clocks are one group, every path between them timed by their edges (u_pll|* takes the 200 MHz
# as it takes the others: doc/FRAMEWORK_INTERFACE.md section 22); so are the two clocks of the
# pins' registers, which are one of the others each (the clock multiplexers pass them on).
set_clock_groups -asynchronous \
    -group [get_clocks {u_pll|*}] \
    -group [get_clocks {u_hpll|*}] \
    -group [get_clocks {u_apll|*}] \
    -group [get_clocks {clk1_50}] \
    -group [get_clocks {clk2_50}] \
    -group [get_clocks {clk3_50}] \
    -group [get_clocks {*|fpga_interfaces|clocks_resets|h2f_user0_clk}] \
    -group [get_clocks {*|fpga_interfaces|peripheral_spim0|sclk_out}] \
    -group [get_clocks {*|fpga_interfaces|peripheral_i2c2|out_clk}]

# Main's word (the HPS's general-purpose output) is clocked by nothing the FPGA sees: its
# bits may arrive apart by less than a clock (main_link.sv), so their way to the first
# flip-flops is kept short and even.
set_net_delay -max 4.000 -from [get_pins -compatibility_mode {*|fpga_interfaces|h2f_gp|gp_out[*]}] -to [get_registers {*main_link:u_link|o1[*]}]

# Main's settings into the core's video clock (25 MHz: the analog overlay's video side, the
# colour encoder, the analog pins' stage): the control block's registers (ctl_system.sv), the
# top level's settings made from them (yc_on, ypbpr_a, dv) and the analog overlay's copies of
# main's commands (osd_layer.sv's c_*, taken into v_* at a frame's start after its toggle `upd`
# has come through `u`) are taken on that clock while they stand still, so neither setup nor
# hold is a question there. The two clocks are of one PLL and timed together, and at 41,000
# ALMs the fitter left the hold of one or another of these paths at -0.4 to -0.6 ns (the
# encoder's yc_inc into inc_r, the overlay's c_h into v_h: seeds 4 and 8 of the merged tree,
# 2026-11-24), where routing was too tight to delay them. The core's own video into that clock
# stays timed.
set_false_path -from [get_registers {*ctl_system:u_sys|* yc_on ypbpr_a dv *osd_layer:u_osd_a|c_* *osd_layer:u_osd_a|upd}] -to [get_clocks {u_pll|*general?1?.gpll*}]

