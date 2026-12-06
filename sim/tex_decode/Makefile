VERILATOR ?= verilator
run: obj_dir/Vtb_tex_decode
	python3 gen.py
	obj_dir/Vtb_tex_decode
obj_dir/Vtb_tex_decode: ../../rtl/texture/tex_decode.sv tb_tex_decode.sv
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_tex_decode -Mdir obj_dir ../../rtl/texture/tex_decode.sv tb_tex_decode.sv
clean:
	rm -rf obj_dir vectors.txt build.log
.PHONY: run clean
