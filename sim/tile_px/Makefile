VERILATOR ?= verilator
RTL  = ../../rtl/tile/tile_pixel_lane.sv
TB   = tb_tile_pixel_lane.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_tile_pixel_lane vectors.txt
	$(OBJ)/Vtb_tile_pixel_lane
vectors.txt: gen_vectors.py
	python3 gen_vectors.py 6000 1 vectors.txt 1
$(OBJ)/Vtb_tile_pixel_lane: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_tile_pixel_lane -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall $(RTL)
clean:
	rm -rf $(OBJ) vectors.txt
.PHONY: run lint clean
