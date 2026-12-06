# Verilator simulation of the quad walker against model-generated vectors.
#   make          generate vectors (300 records), build, run (and with +ez: early depth rejection)
#   make lint
VERILATOR ?= verilator
RTL  = ../../rtl/raster/quad_coverage.sv
TB   = tb_quad_coverage.sv
OBJ  = obj_dir
COUNT ?= 300
SEED ?= 1

run: $(OBJ)/Vtb_quad_coverage vectors.txt
	$(OBJ)/Vtb_quad_coverage
	$(OBJ)/Vtb_quad_coverage +ez

vectors.txt: gen_vectors.py
	python3 gen_vectors.py $(COUNT) $(SEED) vectors.txt

$(OBJ)/Vtb_quad_coverage: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_quad_coverage -Mdir $(OBJ) $(RTL) $(TB)

lint:
	$(VERILATOR) --lint-only -Wall $(RTL)

clean:
	rm -rf $(OBJ) vectors.txt
.PHONY: run lint clean
