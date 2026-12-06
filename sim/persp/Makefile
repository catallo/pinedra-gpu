VERILATOR ?= verilator
RTL  = ../../rtl/core/delay_ram.sv ../../rtl/interp/recip_table.sv ../../rtl/interp/recip27.sv ../../rtl/interp/persp_divide.sv
TB   = tb_persp.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_persp vectors.txt
	$(OBJ)/Vtb_persp
vectors.txt: gen_vectors.py
	python3 gen_vectors.py 20000 1 vectors.txt
$(OBJ)/Vtb_persp: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_persp -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall --top-module persp_divide $(RTL)
clean:
	rm -rf $(OBJ) vectors.txt
.PHONY: run lint clean
