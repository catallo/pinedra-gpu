VERILATOR ?= verilator
RTL  = ../../rtl/interp/recip_table.sv ../../rtl/interp/recip27.sv
TB   = tb_recip27.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_recip27 vectors.txt
	$(OBJ)/Vtb_recip27
vectors.txt: gen_vectors.py
	python3 gen_vectors.py 20000 1 vectors.txt
$(OBJ)/Vtb_recip27: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_recip27 -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall $(RTL)
clean:
	rm -rf $(OBJ) vectors.txt
.PHONY: run lint clean
