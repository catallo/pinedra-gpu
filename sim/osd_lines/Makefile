VERILATOR ?= verilator
RTL  = ../../rtl/core/sync_fifo.sv ../../rtl/core/cmd_proc.sv ../../fpga/own/conf_rom.sv
TB   = tb_osd_lines.sv
OBJ  = obj_dir
FPGA = ../../fpga
SEEDS ?= 1 2 3 4 5 6 7 8
run: $(OBJ)/Vtb_osd_lines cfgstr.hex
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_osd_lines +verilator+seed+$$s | grep -v "^- " ; \
	done
cfgstr.hex: $(FPGA)/confstr/pinedra.txt $(FPGA)/mkconfstr.py
	python3 $(FPGA)/mkconfstr.py $(FPGA)/confstr/pinedra.txt cfgstr.hex > /dev/null
$(OBJ)/Vtb_osd_lines: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY --top-module tb_osd_lines -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) cfgstr.hex
.PHONY: run clean
