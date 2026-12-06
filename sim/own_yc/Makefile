VERILATOR ?= verilator
OWN    = ../../fpga/own
RTL    = $(OWN)/yc_enc.sv $(OWN)/dv_out.sv $(OWN)/analog_out.sv $(OWN)/sync_comp.sv
TB     = tb_own_yc.sv
OBJ    = obj_dir
FLAGS  = --binary --timing -O3 -CFLAGS -O1 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND \
         -Wno-BLKSEQ -Wno-INITIALDLY -Wno-UNUSEDPARAM -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD -Wno-REALCVT --top-module tb_own_yc
# The path as it was before the encoder (commit BEFORE, kept in sim/ref, ../ref/show.sh), its
# modules renamed `_before`: with the encoder off the pins must be theirs, clock for clock
BEFORE ?= 89175a2
WAS    = $(OBJ)/before
OLD    = $(WAS)/analog_out_before.sv $(WAS)/dv_out_before.sv $(WAS)/sync_comp_before.sv
# where `make dump` writes what the pins carry (section 19.6's last paragraph): $(PND_WORK)/tmp/yc_dump
DUMP   ?= $(if $(PND_WORK),$(PND_WORK)/tmp/yc_dump,$(error set PND_WORK or DUMP for make dump))

# The bench runs where its sine file is. `hot` is the same bench with k beyond what fits: the
# strongest colours stop at 0 and 255.
SEEDS ?= 1 2
run: main hot
main: $(OBJ)/Vtb_own_yc $(OBJ)/yc_sin.hex
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		(cd $(OBJ) && ./Vtb_own_yc +verilator+seed+$$s +verilator+rand+reset+2 $(ARGS)) || exit 1; \
	done
hot: $(OBJ)/hot/Vtb_own_yc $(OBJ)/yc_sin.hex
	cd $(OBJ) && ./hot/Vtb_own_yc +verilator+seed+1 +verilator+rand+reset+2
dump: $(OBJ)/Vtb_own_yc $(OBJ)/yc_sin.hex
	mkdir -p $(DUMP)
	cd $(OBJ) && ./Vtb_own_yc +verilator+seed+1 +verilator+rand+reset+2 +dump=$(DUMP)
# the dump read by a second decoder (python3 with numpy)
dumpcheck:
	python3 dump_check.py $(DUMP)/480i_ntsc_svideo.txt $(DUMP)/480i_ntsc_cvbs.txt $(DUMP)/576i_pal_svideo.txt $(DUMP)/576i_pal_cvbs.txt
$(OBJ)/yc_sin.hex: $(OWN)/mk_yc_sin.py
	mkdir -p $(OBJ)
	python3 $(OWN)/mk_yc_sin.py $(OBJ)/yc_sin.hex
$(WAS)/stamp:
	mkdir -p $(WAS)
	../ref/show.sh $(BEFORE) fpga/own/analog_out.sv | sed -e 's/^module analog_out /module analog_out_before /' -e 's/sync_comp u_cs/sync_comp_before u_cs/' > $(WAS)/analog_out_before.sv
	../ref/show.sh $(BEFORE) fpga/own/dv_out.sv     | sed -e 's/^module dv_out /module dv_out_before /'         -e 's/sync_comp u_cs/sync_comp_before u_cs/' > $(WAS)/dv_out_before.sv
	../ref/show.sh $(BEFORE) fpga/own/sync_comp.sv  | sed -e 's/^module sync_comp /module sync_comp_before /' > $(WAS)/sync_comp_before.sv
	grep -q '^module analog_out_before ' $(WAS)/analog_out_before.sv && grep -q '^module dv_out_before ' $(WAS)/dv_out_before.sv
	grep -q '^module sync_comp_before ' $(WAS)/sync_comp_before.sv && grep -q 'sync_comp_before u_cs' $(WAS)/dv_out_before.sv
	grep -q 'sync_comp_before u_cs' $(WAS)/analog_out_before.sv
	touch $(WAS)/stamp
$(OBJ)/Vtb_own_yc: $(RTL) $(TB) $(WAS)/stamp
	$(VERILATOR) $(FLAGS) -Mdir $(OBJ) $(RTL) $(OLD) $(TB)
$(OBJ)/hot/Vtb_own_yc: $(RTL) $(TB) $(WAS)/stamp
	$(VERILATOR) $(FLAGS) -GK=830 -Mdir $(OBJ)/hot $(RTL) $(OLD) $(TB)
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module yc_enc $(OWN)/yc_enc.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module dv_out $(OWN)/dv_out.sv $(OWN)/sync_comp.sv
clean:
	rm -rf $(OBJ)
.PHONY: run main hot dump dumpcheck lint clean
