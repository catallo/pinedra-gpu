VERILATOR ?= verilator
RTL  = ../../rtl/core/scanout.sv
TB   = tb_scanout.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_scanout
	python3 run.py
$(OBJ)/Vtb_scanout: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_scanout -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) dump_*.txt
.PHONY: run clean
