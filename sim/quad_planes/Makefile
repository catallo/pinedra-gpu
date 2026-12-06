VERILATOR ?= verilator
RTL  = ../../rtl/raster/record_prep.sv ../../rtl/raster/quad_coverage.sv ../../rtl/raster/quad_planes.sv
TB   = tb_quad_planes.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_quad_planes vectors.txt
	$(OBJ)/Vtb_quad_planes
vectors.txt: gen_vectors.py
	python3 gen_vectors.py 300 1 vectors.txt
$(OBJ)/Vtb_quad_planes: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-MULTITOP --top-module tb_quad_planes -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) vectors.txt
.PHONY: run clean
