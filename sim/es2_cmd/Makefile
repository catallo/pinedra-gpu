VERILATOR ?= verilator
RTL  = ../../rtl/core/sync_fifo.sv ../../rtl/core/cmd_proc.sv ../../rtl/core/rec_fetch.sv
TB   = tb_es2_cmd.sv
OBJ  = obj_dir
MODEL = ../../model/pinedra
run: $(OBJ)/Vtb_es2_cmd info.txt
	$(OBJ)/Vtb_es2_cmd
info.txt: gen.py $(MODEL)/es2/commands.py $(MODEL)/es2/state.py $(MODEL)/state.py
	python3 gen.py 1
$(OBJ)/Vtb_es2_cmd: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY --top-module tb_es2_cmd -Mdir $(OBJ) $(RTL) $(TB)
clean:
	rm -rf $(OBJ) *.hex info.txt
.PHONY: run clean
