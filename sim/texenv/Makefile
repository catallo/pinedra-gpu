VERILATOR ?= verilator
N ?= 200000
SEED ?= 1
run: obj_dir/Vtb_texenv
	python3 gen.py $(N) $(SEED)
	obj_dir/Vtb_texenv
obj_dir/Vtb_texenv: ../../rtl/shade/texenv.sv tb_texenv.sv
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-MULTITOP --top-module tb_texenv -Mdir obj_dir ../../rtl/shade/texenv.sv tb_texenv.sv
clean:
	rm -rf obj_dir vectors.txt
.PHONY: run clean
