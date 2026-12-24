VERILATOR ?= verilator
R    = ../../rtl
# the files of fpga/own/files_es2.qip below "the core", the packages of sh_alu.sv first
QIP  = ../../fpga/own/files_es2.qip
RTL  = $(R)/es2/sh_alu.sv $(filter-out $(R)/es2/sh_alu.sv,$(shell sed -n 's/.*FILE ..\/..\/rtl/$(subst /,\/,$(R))/p' $(QIP)))
TB   = tb_es2_top.sv
MODEL = ../../model/pinedra/es2
SEEDS ?= $(shell seq 1 20)
run: obj_dir/Vtb_es2_top sh_scalar.hex setup_prog.hex
	for s in $(SEEDS); do python3 gen.py $$s && obj_dir/Vtb_es2_top +seed=$$s +busy=$$((s % 4 * 20)) || { echo seed $$s; exit 1; }; done
	for s in $(SEEDS); do python3 gen.py verts$$s && obj_dir/Vtb_es2_top +seed=$$s +busy=$$((s % 4 * 20)) || { echo seed verts$$s; exit 1; }; done
sh_scalar.hex: $(MODEL)/scalar.py
	PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('$@')"
setup_prog.hex: $(R)/es2/setup_prog.py
	python3 $< .
obj_dir/Vtb_es2_top: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-WIDTHTRUNC \
	    -Wno-WIDTHEXPAND -Wno-VARHIDDEN -Wno-INITIALDLY -Wno-PINCONNECTEMPTY -Wno-TIMESCALEMOD -Wno-UNOPTFLAT --top-module tb_es2_top \
	    -Mdir obj_dir $(RTL) $(TB)
.PHONY: run
