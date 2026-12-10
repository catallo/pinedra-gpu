VERILATOR ?= verilator
RTL  = ../../rtl/core/scanout.sv
TB   = tb_scanout.sv
# PIX=5: the 125 MHz core's scanout (5 core clocks a 25 MHz period), in obj_dir5
PIX ?= 4
OBJ  = obj_dir$(if $(filter 4,$(PIX)),,$(PIX))
run: $(OBJ)/Vtb_scanout
	PIX=$(PIX) python3 run.py
$(OBJ)/Vtb_scanout: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_scanout -GPIX=$(PIX) -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf obj_dir obj_dir5 dump_*.txt
.PHONY: run clean
