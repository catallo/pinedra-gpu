VERILATOR ?= verilator
RTL   = ../../fpga/own/port_share.sv ../../fpga/own/mem_guard.sv ../../rtl/core/ddr_arb.sv ../../rtl/core/sync_fifo.sv
TB    = tb_own_share.sv
OBJ   = obj_dir
SEEDS ?= 1 2 3 4 5 6 7 8
run: $(OBJ)/Vtb_own_share
	@for s in $(SEEDS); do ./$(OBJ)/Vtb_own_share +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; done
$(OBJ)/Vtb_own_share: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY -Wno-PINCONNECTEMPTY --top-module tb_own_share -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ)
.PHONY: run clean
