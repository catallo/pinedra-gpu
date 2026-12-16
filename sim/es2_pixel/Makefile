VERILATOR ?= verilator
RTL  = ../../rtl/es2/pixel_lane.sv
TB   = tb_es2_pixel.sv
SEEDS ?= $(shell seq 1 10)
run: obj_dir/Vtb_es2_pixel
	for s in $(SEEDS); do python3 gen.py 20000 $$s && obj_dir/Vtb_es2_pixel +verilator+seed+$$s || { echo seed $$s; exit 1; }; done
obj_dir/Vtb_es2_pixel: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-INITIALDLY \
	    -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_es2_pixel -Mdir obj_dir $(RTL) $(TB)
.PHONY: run
