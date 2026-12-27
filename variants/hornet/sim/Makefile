# SPDX-License-Identifier: GPL-3.0-or-later
#
# The benches that need no ROM data (Verilator):
#   make              build and run all three
#   make host_tb      one: random rings through arm_host (host_tb), the DDR3 port (ddr3_tb), the SDRAM port (sdram_tb)
VERILATOR ?= verilator
OBJ   = obj_dir
FLAGS = -j 0 -O3 -DSIMULATION -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
        -MAKEFLAGS OPT_FAST=-O2 -MAKEFLAGS OPT_GLOBAL=-O2
all: host_tb ddr3_tb sdram_tb

host_tb:
	mkdir -p $(OBJ)
	cd .. && $(VERILATOR) --cc --exe --build --savable -DCPP_CLOCK $(FLAGS) --top-module tb_host --Mdir sim/$(OBJ)/$@ \
		-f sim/$@/verilator.files $(abspath $@/main.cpp)
	cd .. && sim/$(OBJ)/$@/Vtb_host

ddr3_tb sdram_tb:
	mkdir -p $(OBJ)
	cd .. && $(VERILATOR) --binary --timing $(FLAGS) --top-module tb_$(@:_tb=) --Mdir sim/$(OBJ)/$@ -f sim/$@/verilator.files
	cd .. && sim/$(OBJ)/$@/Vtb_$(@:_tb=)

clean:
	rm -rf $(OBJ)
.PHONY: all clean host_tb ddr3_tb sdram_tb
