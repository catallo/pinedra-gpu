VERILATOR ?= verilator
R    = ../../rtl
# the packages of sh_alu.sv first
RTL  = $(addprefix $(R)/es2/, sh_alu.sv sh_core.sv sh_conv.sv sh_scalar.sv f24_lane.sv varying_div.sv plane_prep.sv coef_fix.sv quad_walk.sv plane_eval.sv \
         quad_inputs.sv early_tex.sv vert_unit.sv sh_banks.sv texel_unit.sv tex_request.sv texel_coord.sv texel_lod.sv texel_level.sv texel_addr.sv pixel_lane.sv tile_renderer.sv) \
       $(R)/es2/tile_fetch.sv $(addprefix $(R)/core/, sync_fifo.sv delay_ram.sv ddr_arb.sv) \
       $(R)/interp/recip_table.sv $(R)/interp/recip27.sv $(R)/tile/depth_copy.sv \
       $(addprefix $(R)/texture/, tex_cache.sv tex_decode.sv bilinear.sv lerp8x2.sv)
TB   = tb_es2_tile.sv
MODEL = ../../model/pinedra/es2
SEEDS ?= $(shell seq 1 40)
run: obj_dir/Vtb_es2_tile sh_scalar.hex
	for s in picture textures plain0 plain plainload plainsig plainsigload plainloadz early0 early early2 equal; do python3 gen.py $$s && obj_dir/Vtb_es2_tile +busy=0 || exit 1; done
	for s in $(SEEDS); do python3 gen.py $$s && obj_dir/Vtb_es2_tile +seed=$$s +busy=$$((s % 4 * 20)) || { echo seed $$s; exit 1; }; done
# the pictures as the RTL drew them
picture.png textures.png: obj_dir/Vtb_es2_tile sh_scalar.hex
	python3 gen.py $(basename $@) && obj_dir/Vtb_es2_tile +busy=0 && python3 png.py $@
sh_scalar.hex: $(MODEL)/scalar.py
	PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('$@')"
obj_dir/Vtb_es2_tile: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-WIDTHTRUNC \
	    -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-INITIALDLY -Wno-PINCONNECTEMPTY -Wno-TIMESCALEMOD -Wno-UNOPTFLAT --top-module tb_es2_tile \
	    -Mdir obj_dir $(RTL) $(TB)
.PHONY: run
