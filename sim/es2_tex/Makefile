VERILATOR ?= verilator
R    = ../../rtl
RTL  = $(addprefix $(R)/es2/, texel_unit.sv tex_request.sv texel_coord.sv texel_lod.sv texel_level.sv texel_addr.sv sh_conv.sv sh_scalar.sv \
         f24_lane.sv) $(addprefix $(R)/core/, sync_fifo.sv delay_ram.sv) \
       $(addprefix $(R)/texture/, tex_cache.sv tex_decode.sv bilinear.sv lerp8x2.sv)
TB   = tb_es2_tex.sv
MODEL = ../../model/pinedra/es2
SEEDS ?= $(shell seq 1 12)
run: obj_dir/Vtb_es2_tex sh_scalar.hex
	for s in $(SEEDS); do python3 gen.py 3000 $$s && obj_dir/Vtb_es2_tex +verilator+seed+$$s +busy=$$((s % 3 * 25)) || { echo seed $$s; exit 1; }; done
sh_scalar.hex: $(MODEL)/scalar.py
	PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('$@')"
obj_dir/Vtb_es2_tex: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-WIDTHTRUNC \
	    -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-PINCONNECTEMPTY --top-module tb_es2_tex -Mdir obj_dir $(RTL) $(TB)
.PHONY: run
