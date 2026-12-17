VERILATOR ?= verilator
RTL  = ../../rtl/es2/f24_lane.sv
TB   = tb_es2_lane.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_es2_lane lane.hex
	$(OBJ)/Vtb_es2_lane
lane.hex: gen_vectors.py ../../model/pinedra/es2/f24.py
	python3 gen_vectors.py 400000 1 lane.hex dot.hex
$(OBJ)/Vtb_es2_lane: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_es2_lane -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall $(RTL)
clean:
	rm -rf $(OBJ) lane.hex dot.hex
.PHONY: run lint clean
