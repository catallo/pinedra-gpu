# 50 MHz in, the PLL's 100 and 200 MHz out; every transfer between them timed by its edges
create_clock -period 20.0 -name clk50 [get_ports clk50]
derive_pll_clocks
derive_clock_uncertainty
