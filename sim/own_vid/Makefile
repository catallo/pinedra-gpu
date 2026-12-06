VERILATOR ?= verilator
OWN   = ../../fpga/own
RTL   = $(OWN)/vid_geom.sv $(OWN)/vid_fetch.sv $(OWN)/vid_scale.sv $(OWN)/dc_ram.sv
TB    = tb_own_vid.sv ../own_flt/model24.svh
OBJ   = obj_dir
SEEDS ?= 1 2 3
run: $(OBJ)/Vtb_own_vid
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_vid +verilator+seed+$$s +verilator+rand+reset+2 || exit 1; \
	done
$(OBJ)/Vtb_own_vid: $(RTL) $(TB)
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY -Wno-UNUSEDPARAM -Wno-TIMESCALEMOD -Wno-VARHIDDEN --top-module tb_own_vid -Mdir $(OBJ) $(RTL) tb_own_vid.sv
# With no wait asked, beside the stage as it was before it could wait for a frame (commit BEFORE,
# kept in sim/ref, ../ref/show.sh): the same pins clock for clock (tb_own_vid_before.sv)
BEFORE ?= a468af5
WAS    = $(OBJ)/before
before: $(WAS)/Vtb_own_vid_before
	./$(WAS)/Vtb_own_vid_before +verilator+seed+1 +verilator+rand+reset+2
$(WAS)/Vtb_own_vid_before: $(RTL) tb_own_vid_before.sv
	mkdir -p $(WAS)
	../ref/show.sh $(BEFORE) fpga/own/vid_geom.sv  | sed 's/^module vid_geom /module vid_geom_before /'   > $(WAS)/vid_geom_before.sv
	../ref/show.sh $(BEFORE) fpga/own/vid_scale.sv | sed 's/^module vid_scale /module vid_scale_before /' > $(WAS)/vid_scale_before.sv
	../ref/show.sh $(BEFORE) fpga/own/vid_fetch.sv | sed 's/^module vid_fetch /module vid_fetch_before /' > $(WAS)/vid_fetch_before.sv
	grep -q '^module vid_geom_before ' $(WAS)/vid_geom_before.sv && grep -q '^module vid_scale_before ' $(WAS)/vid_scale_before.sv
	grep -q '^module vid_fetch_before ' $(WAS)/vid_fetch_before.sv
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY -Wno-UNUSEDPARAM -Wno-TIMESCALEMOD -Wno-PINCONNECTEMPTY --top-module tb_own_vid_before -Mdir $(WAS) $(RTL) $(WAS)/vid_geom_before.sv $(WAS)/vid_scale_before.sv $(WAS)/vid_fetch_before.sv tb_own_vid_before.sv
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module vid_mode $(OWN)/vid_mode.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module vid_geom $(OWN)/vid_geom.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module vid_fetch $(OWN)/vid_fetch.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module vid_scale $(OWN)/vid_scale.sv $(OWN)/dc_ram.sv
clean:
	rm -rf $(OBJ)
.PHONY: run before lint clean
