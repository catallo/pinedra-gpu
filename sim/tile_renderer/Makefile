VERILATOR ?= verilator
R = ../../rtl
RTL = $(R)/core/tile_renderer.sv $(R)/core/rec_fetch.sv $(R)/core/sync_fifo.sv $(R)/core/delay_ram.sv $(R)/raster/record_prep.sv $(R)/raster/quad_coverage.sv \
      $(R)/raster/quad_planes.sv $(R)/interp/recip_table.sv $(R)/interp/recip27.sv $(R)/interp/persp_divide.sv \
      $(R)/shade/fog_alpha.sv $(R)/tile/tile_pixel_lane.sv $(R)/tile/depth_copy.sv $(R)/core/ddr_arb.sv \
      $(R)/texture/lerp8.sv $(R)/texture/lerp8x2.sv $(R)/texture/tex_filter.sv $(R)/texture/tex_lod.sv $(R)/texture/tex_tap.sv \
      $(R)/texture/tex_decode.sv $(R)/texture/tex_cache.sv $(R)/shade/texenv.sv $(R)/texture/tex_unit.sv
TB  = tb_tile_renderer.sv
OBJ = obj_dir
SCENE ?= gradients
run: $(OBJ)/Vtb_tile_renderer
	python3 gen_frame.py $(SCENE) .
	$(OBJ)/Vtb_tile_renderer
	python3 gen_frame.py three_point .
	$(OBJ)/Vtb_tile_renderer
$(OBJ)/Vtb_tile_renderer: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-INITIALDLY -Wno-BLKSEQ -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-UNUSEDPARAM -Wno-MULTITOP --top-module tb_tile_renderer -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) mem.txt expect.txt info.txt
.PHONY: run clean
