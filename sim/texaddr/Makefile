VERILATOR ?= verilator
RTL  = ../../rtl/texture/tex_lod.sv ../../rtl/texture/tex_tap.sv
TB   = tb_texaddr.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_texaddr vectors.txt
	$(OBJ)/Vtb_texaddr
vectors.txt: gen_vectors.py
	python3 gen_vectors.py 20000 1 vectors.txt
$(OBJ)/Vtb_texaddr: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_texaddr -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-MULTITOP $(RTL)
clean:
	rm -rf $(OBJ) vectors.txt
.PHONY: run lint clean
