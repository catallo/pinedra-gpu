VERILATOR ?= verilator
R    = ../../rtl
RTL  = $(R)/core/sync_fifo.sv $(R)/core/vtx_fetch.sv $(R)/setup/f32_mul.sv $(R)/setup/f32_add.sv $(R)/setup/setup_int.sv \
       $(R)/es2/setup_prog.sv $(R)/es2/setup_unit.sv $(R)/core/binner.sv $(R)/core/rec_fetch.sv
TB   = tb_es2_setup.sv
SEEDS ?= 1 2 3 4 5 6 7 8
FLAGS = --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-WIDTHTRUNC \
        -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-INITIALDLY -Wno-PINCONNECTEMPTY -Wno-TIMESCALEMOD --top-module tb_es2_setup
# obj_dir: the binner without, obj_tiles: with its tile test
run: obj_dir/Vtb_es2_setup obj_tiles/Vtb_es2_setup setup_prog.hex
	for s in $(SEEDS); do python3 gen.py $$s && obj_dir/Vtb_es2_setup && obj_tiles/Vtb_es2_setup || exit 1; done
setup_prog.hex: $(R)/es2/setup_prog.py
	python3 $< .
obj_dir/Vtb_es2_setup: $(RTL) $(TB)
	$(VERILATOR) $(FLAGS) -Mdir obj_dir $(RTL) $(TB)
obj_tiles/Vtb_es2_setup: $(RTL) $(TB)
	$(VERILATOR) $(FLAGS) -DBINNER_TILE_TEST -Mdir obj_tiles $(RTL) $(TB)
clean:
	rm -rf obj_dir obj_tiles *.hex info.txt
.PHONY: run clean
