# Fmax probe: constrain harder than the 120 MHz pass mark so the fitter
# works for speed; the reported Fmax is what counts.
create_clock -period 7.0 -name clk [get_ports clk]
derive_clock_uncertainty
