VERILATOR ?= verilator
OWN   = ../../fpga/own
RTL   = $(OWN)/mem_guard.sv
TB    = tb_own_guard.sv
OBJ   = obj_dir
SEEDS ?= 1 2 3 4 5 6 7 8
run: $(OBJ)/Vtb_own_guard
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_guard +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
$(OBJ)/Vtb_own_guard: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY --top-module tb_own_guard -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module mem_guard $(OWN)/mem_guard.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -GAW=28 -GDW=128 --top-module mem_guard $(OWN)/mem_guard.sv
clean:
	rm -rf $(OBJ)
.PHONY: run lint clean
