VERILATOR ?= verilator
RTL  = ../../rtl/core/delay_ram.sv ../../rtl/interp/recip_table.sv ../../rtl/interp/recip27.sv ../../rtl/es2/varying_div.sv
TB   = tb_es2_varying.sv
OBJ  = obj_dir
MODEL = ../../model/pinedra
run: $(OBJ)/Vtb_es2_varying varying.hex
	$(OBJ)/Vtb_es2_varying
varying.hex: gen_vectors.py $(MODEL)/es2/interp.py $(MODEL)/es2/f24.py $(MODEL)/interp.py $(MODEL)/recip.py
	python3 gen_vectors.py 200000 1 varying.hex
$(OBJ)/Vtb_es2_varying: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_es2_varying -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall --top-module varying_div $(RTL)
clean:
	rm -rf $(OBJ) varying.hex
.PHONY: run lint clean
