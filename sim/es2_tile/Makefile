VERILATOR ?= verilator
R    = ../../rtl
# the packages of sh_alu.sv first
RTL  = $(addprefix $(R)/es2/, sh_alu.sv sh_core.sv sh_conv.sv sh_scalar.sv f24_lane.sv varying_div.sv plane_prep.sv plane_eval.sv \
         quad_inputs.sv sh_banks.sv tile_renderer.sv) \
       $(addprefix $(R)/core/, rec_fetch.sv sync_fifo.sv delay_ram.sv ddr_arb.sv) $(R)/raster/quad_coverage.sv \
       $(R)/interp/recip_table.sv $(R)/interp/recip27.sv $(R)/tile/tile_pixel_lane.sv $(R)/tile/depth_copy.sv
TB   = tb_es2_tile.sv
MODEL = ../../model/pinedra/es2
SEEDS ?= $(shell seq 1 40)
run: obj_dir/Vtb_es2_tile sh_scalar.hex
	python3 gen.py picture && obj_dir/Vtb_es2_tile +busy=0
	for s in $(SEEDS); do python3 gen.py $$s && obj_dir/Vtb_es2_tile +seed=$$s +busy=$$((s % 4 * 20)) || { echo seed $$s; exit 1; }; done
# the picture as the RTL drew it
picture.png: obj_dir/Vtb_es2_tile sh_scalar.hex
	python3 gen.py picture && obj_dir/Vtb_es2_tile +busy=0 && python3 png.py $@
sh_scalar.hex: $(MODEL)/scalar.py
	PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('$@')"
obj_dir/Vtb_es2_tile: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-WIDTHTRUNC \
	    -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-INITIALDLY -Wno-PINCONNECTEMPTY -Wno-TIMESCALEMOD -Wno-UNOPTFLAT --top-module tb_es2_tile \
	    -Mdir obj_dir $(RTL) $(TB)
.PHONY: run
