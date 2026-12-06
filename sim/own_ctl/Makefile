VERILATOR ?= verilator
OWN   = ../../fpga/own
FPGA  = ../../fpga
RTL   = $(OWN)/main_link.sv $(OWN)/ctl_system.sv $(OWN)/ctl_core.sv $(OWN)/conf_rom.sv
TB    = tb_own_ctl.sv
OBJ   = obj_dir
SEEDS ?= 1 2 3 4 5 6 7 8 9 10 11 12
# the bench reads cfgstr.hex from where it runs: the string of the Pinedra core
run: $(OBJ)/Vtb_own_ctl cfgstr.hex
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_ctl +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
cfgstr.hex: $(FPGA)/confstr/pinedra.txt $(FPGA)/mkconfstr.py
	python3 $(FPGA)/mkconfstr.py $(FPGA)/confstr/pinedra.txt cfgstr.hex > /dev/null
$(OBJ)/Vtb_own_ctl: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND --top-module tb_own_ctl -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module main_link $(OWN)/main_link.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module ctl_system $(OWN)/ctl_system.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module ctl_core $(OWN)/ctl_core.sv $(OWN)/conf_rom.sv
clean:
	rm -rf $(OBJ) cfgstr.hex
.PHONY: run lint clean
