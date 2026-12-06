VERILATOR ?= verilator
OWN   = ../../fpga/own
RTL   = $(OWN)/snd_ring.sv $(OWN)/snd_out.sv
TB    = tb_own_snd.sv
OBJ   = obj_dir
SEEDS ?= 1 2 3 4
run: $(OBJ)/Vtb_own_snd
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_snd +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
$(OBJ)/Vtb_own_snd: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY -Wno-SYNCASYNCNET -Wno-UNUSEDPARAM --top-module tb_own_snd -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module snd_ring $(OWN)/snd_ring.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module snd_out $(OWN)/snd_out.sv
clean:
	rm -rf $(OBJ)
.PHONY: run lint clean
