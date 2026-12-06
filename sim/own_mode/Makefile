VERILATOR ?= verilator
OWN   = ../../fpga/own
RTL   = $(OWN)/vid_mode.sv
TB    = tb_own_mode.sv
OBJ   = obj_dir
SEEDS ?= 1 2 3 4 5 6 7 8
run: $(OBJ)/Vtb_own_mode
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_mode +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
$(OBJ)/Vtb_own_mode: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY -Wno-UNUSEDPARAM --top-module tb_own_mode -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ)
.PHONY: run clean
