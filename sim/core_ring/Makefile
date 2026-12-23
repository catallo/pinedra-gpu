VERILATOR ?= verilator
R = ../../rtl
RTL = $(R)/setup/setup_ucode_pkg.sv $(R)/setup/f32_mul.sv $(R)/setup/f32_add.sv $(R)/setup/setup_rf_port.sv \
      $(R)/setup/setup_fp.sv $(R)/setup/setup_int.sv $(R)/setup/setup_unit.sv \
      $(R)/core/sync_fifo.sv $(R)/core/delay_ram.sv $(R)/core/ddr_arb.sv $(R)/core/scanout.sv $(R)/core/input_bridge.sv $(R)/core/cmd_proc.sv $(R)/core/vtx_fetch.sv $(R)/core/binner.sv \
      $(R)/raster/record_prep.sv $(R)/raster/quad_coverage.sv $(R)/raster/quad_planes.sv \
      $(R)/interp/recip_table.sv $(R)/interp/recip27.sv $(R)/interp/persp_divide.sv \
      $(R)/shade/fog_alpha.sv $(R)/tile/tile_pixel_lane.sv $(R)/tile/depth_copy.sv $(R)/core/tile_renderer.sv $(R)/core/rec_fetch.sv $(R)/core/core_top.sv \
      $(R)/texture/lerp8.sv $(R)/texture/lerp8x2.sv $(R)/texture/tex_filter.sv $(R)/texture/tex_lod.sv $(R)/texture/tex_tap.sv \
      $(R)/texture/tex_decode.sv $(R)/texture/tex_cache.sv $(R)/shade/texenv.sv $(R)/texture/tex_unit.sv
TB  = tb_core_ring.sv
OBJ = obj_dir
SCENE ?= gradients
run: $(OBJ)/Vtb_core_ring setup_ucode.hex
	python3 gen.py $(SCENE)
	$(OBJ)/Vtb_core_ring
	python3 check.py $(SCENE)
setup_ucode.hex: $(R)/setup/setup_ucode.hex
	cp $< $@
$(OBJ)/Vtb_core_ring: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-UNUSEDPARAM -Wno-MULTITOP -Wno-BLKSEQ -Wno-INITIALDLY -Wno-TIMESCALEMOD -Wno-PINCONNECTEMPTY --top-module tb_core_ring -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) mem.txt expect.txt info.txt dump.txt setup_ucode.hex
.PHONY: run clean
