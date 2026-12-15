VERILATOR ?= verilator
RTL  = $(addprefix ../../rtl/es2/, tex_request.sv sh_conv.sv sh_scalar.sv f24_lane.sv)
TB   = tb_es2_request.sv
OBJ  = obj_dir
MODEL = ../../model/pinedra/es2
run: $(OBJ)/Vtb_es2_request in.hex sh_scalar.hex
	$(OBJ)/Vtb_es2_request
in.hex: gen_vectors.py $(MODEL)/texture.py $(MODEL)/f24.py $(MODEL)/conv.py $(MODEL)/scalar.py
	python3 gen_vectors.py 40000 1
sh_scalar.hex: $(MODEL)/scalar.py
	PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('$@')"
$(OBJ)/Vtb_es2_request: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_es2_request -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) *.hex
.PHONY: run clean
