VERILATOR ?= verilator
RTL  = ../../rtl/es2/texel_coord.sv ../../rtl/es2/texel_lod.sv ../../rtl/es2/texel_level.sv ../../rtl/es2/texel_addr.sv
TB   = tb_es2_texel.sv
OBJ  = obj_dir
MODEL = ../../model/pinedra
run: $(OBJ)/Vtb_es2_texel texel.hex
	$(OBJ)/Vtb_es2_texel
texel.hex: gen_vectors.py $(MODEL)/es2/texture.py $(MODEL)/es2/state.py $(MODEL)/texture.py
	python3 gen_vectors.py 200000 1 texel.hex
$(OBJ)/Vtb_es2_texel: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_es2_texel -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-MULTITOP $(RTL)
clean:
	rm -rf $(OBJ) texel.hex
.PHONY: run lint clean
