VERILATOR ?= verilator
RTL  = ../../rtl/texture/lerp8.sv ../../rtl/texture/lerp8x2.sv
TB   = tb_lerp8x2.sv
OBJ  = obj_dir
run: $(OBJ)/Vtb_lerp8x2
	$(OBJ)/Vtb_lerp8x2
$(OBJ)/Vtb_lerp8x2: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_lerp8x2 -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ)
.PHONY: run clean
