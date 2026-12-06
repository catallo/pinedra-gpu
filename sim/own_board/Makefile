VERILATOR ?= verilator
OWN   = ../../fpga/own
RTL   = $(OWN)/board_io.sv
TB    = tb_own_board.sv
OBJ   = obj_dir
SEEDS ?= 1 2
run: $(OBJ)/Vtb_own_board
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_board +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
$(OBJ)/Vtb_own_board: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY -Wno-UNUSEDPARAM --top-module tb_own_board -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module board_io $(OWN)/board_io.sv
clean:
	rm -rf $(OBJ)
.PHONY: run lint clean
