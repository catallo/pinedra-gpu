VERILATOR ?= verilator
# the packages of sh_alu.sv first
RTL  = $(addprefix ../../rtl/es2/, sh_alu.sv sh_core.sv sh_conv.sv sh_scalar.sv f24_lane.sv) ../../rtl/core/sync_fifo.sv
TB   = tb_es2_core.sv
OBJ  = obj_dir
MODEL = ../../model/pinedra/es2
SEEDS ?= 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20
# each seed: new programs and quads, another texture latency and rate, with and without gaps in the input
run: $(OBJ)/Vtb_es2_core sh_scalar.hex
	for s in $(SEEDS); do \
	    python3 gen_vectors.py . $$s && \
	    $(OBJ)/Vtb_es2_core +latency=$$((s * 7 % 90 + 1)) +gap=$$((s % 3 * 10)) +texc=$$((s % 4 + 1)) || exit 1; \
	done
sh_scalar.hex: $(MODEL)/scalar.py
	PYTHONPATH=../../model python3 -c "from pinedra.es2.scalar import write_table; write_table('$@')"
$(OBJ)/Vtb_es2_core: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNOPTFLAT --top-module tb_es2_core -Mdir $(OBJ) $(RTL) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-MULTITOP $(RTL)
clean:
	rm -rf $(OBJ) *.hex
.PHONY: run lint clean
