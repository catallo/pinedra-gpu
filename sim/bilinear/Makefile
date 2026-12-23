VERILATOR ?= verilator
RTL  = ../../rtl/texture/lerp8.sv ../../rtl/texture/lerp8x2.sv ../../rtl/texture/bilinear.sv ../../rtl/texture/tex_filter.sv
TB   = tb_bilinear.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_bilinear vectors.txt
	$(OBJ)/Vtb_bilinear
vectors.txt: gen_vectors.py
	python3 gen_vectors.py 20000 1 vectors.txt
$(OBJ)/Vtb_bilinear: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_bilinear -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall $(RTL)
clean:
	rm -rf $(OBJ) vectors.txt
.PHONY: run lint clean
