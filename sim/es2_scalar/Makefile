VERILATOR ?= verilator
RTL  = ../../rtl/es2/sh_scalar.sv
TB   = tb_es2_scalar.sv
OBJ  = obj_dir
MODEL = ../../model/pinedra/es2
run: $(OBJ)/Vtb_es2_scalar scalar.hex sh_scalar.hex
	$(OBJ)/Vtb_es2_scalar
scalar.hex: gen_vectors.py $(MODEL)/scalar.py $(MODEL)/f24.py
	python3 gen_vectors.py 400000 1 scalar.hex
# the function table that the module reads
sh_scalar.hex: $(MODEL)/scalar.py
	PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('$@')"
$(OBJ)/Vtb_es2_scalar: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_es2_scalar -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall $(RTL)
clean:
	rm -rf $(OBJ) scalar.hex sh_scalar.hex
.PHONY: run lint clean
