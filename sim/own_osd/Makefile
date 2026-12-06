VERILATOR ?= verilator
OWN   = ../../fpga/own
RTL   = $(OWN)/osd_layer.sv $(OWN)/dc_ram.sv
TB    = tb_own_osd.sv
OBJ   = obj_dir
SEEDS ?= 1 2 3 4
run: $(OBJ)/Vtb_own_osd
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_osd +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
$(OBJ)/Vtb_own_osd: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY --top-module tb_own_osd -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module osd_layer $(OWN)/osd_layer.sv $(OWN)/dc_ram.sv
clean:
	rm -rf $(OBJ)
.PHONY: run lint clean
