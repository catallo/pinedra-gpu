VERILATOR ?= verilator
R = ../../rtl
RTL = $(R)/setup/setup_ucode_pkg.sv $(R)/setup/f32_mul.sv $(R)/setup/f32_add.sv $(R)/setup/setup_rf_port.sv \
      $(R)/setup/setup_fp.sv $(R)/setup/setup_int.sv $(R)/setup/setup_unit.sv
TB  = tb_setup_unit.sv
OBJ = obj_dir
N ?= 2000
SEED ?= 1
run: $(OBJ)/Vtb_setup_unit setup_ucode.hex
	python3 gen.py $(N) $(SEED)
	$(OBJ)/Vtb_setup_unit
setup_ucode.hex: $(R)/setup/setup_ucode.hex
	cp $< $@
$(OBJ)/Vtb_setup_unit: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-UNUSEDPARAM -Wno-BLKSEQ -Wno-INITIALDLY -Wno-TIMESCALEMOD --top-module tb_setup_unit -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) vectors.txt setup_ucode.hex
.PHONY: run clean
