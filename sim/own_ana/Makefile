VERILATOR ?= verilator
OWN   = ../../fpga/own
RTL   = $(OWN)/vid_meter.sv $(OWN)/sync_comp.sv $(OWN)/dv_out.sv $(OWN)/analog_out.sv
TB    = tb_own_ana.sv
OBJ   = obj_dir
SEEDS ?= 1 2
run: $(OBJ)/Vtb_own_ana
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_ana +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
$(OBJ)/Vtb_own_ana: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY -Wno-UNUSEDPARAM -Wno-MULTIDRIVEN --top-module tb_own_ana -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module vid_meter $(OWN)/vid_meter.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module sync_comp $(OWN)/sync_comp.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module dv_out $(OWN)/dv_out.sv $(OWN)/sync_comp.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module analog_out $(OWN)/analog_out.sv $(OWN)/sync_comp.sv
clean:
	rm -rf $(OBJ)
.PHONY: run lint clean
