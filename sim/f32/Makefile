VERILATOR ?= verilator
RTL  = ../../rtl/setup/f32_mul.sv ../../rtl/setup/f32_add.sv
TB   = tb_f32.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_f32 vectors_mul.txt vectors_add.txt
	$(OBJ)/Vtb_f32
vectors_mul.txt: gen_vectors.py
	python3 gen_vectors.py mul 50000 1 vectors_mul.txt
vectors_add.txt: gen_vectors.py
	python3 gen_vectors.py add 50000 1 vectors_add.txt
$(OBJ)/Vtb_f32: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_f32 -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall $(RTL)
clean:
	rm -rf $(OBJ) vectors_*.txt
.PHONY: run lint clean
