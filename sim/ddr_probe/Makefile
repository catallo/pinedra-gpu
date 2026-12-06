# Verilator simulation of the DDR probe (doc/TIMING.md section 5, probe 1).
#   make        build and run
#   make lint   lint the RTL alone with -Wall
VERILATOR ?= verilator
RTL  = ../../rtl/probe/ddr_probe.sv
TB   = tb_ddr_probe.sv
OBJ  = obj_dir

run: $(OBJ)/Vtb_ddr_probe
	$(OBJ)/Vtb_ddr_probe

$(OBJ)/Vtb_ddr_probe: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ --top-module tb_ddr_probe -Mdir $(OBJ) $(RTL) $(TB)

lint:
	$(VERILATOR) --lint-only -Wall $(RTL)

clean:
	rm -rf $(OBJ)
.PHONY: run lint clean
