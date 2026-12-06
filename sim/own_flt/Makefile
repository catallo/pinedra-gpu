VERILATOR ?= verilator
OWN   = ../../fpga/own
# section 24's blocks as the top level wires them for HDMI
RTL   = $(OWN)/ctl_system.sv $(OWN)/vid_geom.sv $(OWN)/vid_fetch.sv $(OWN)/vid_scale.sv $(OWN)/vid_mask.sv \
        $(OWN)/osd_layer.sv $(OWN)/dc_ram.sv
TB    = tb_own_flt.sv model24.svh
OBJ   = obj_dir
WARN  = -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY \
        -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY -Wno-TIMESCALEMOD -Wno-REALCVT -Wno-VARHIDDEN
# the HDMI path as it was before section 24 (commit TODAY, kept in sim/ref, ../ref/show.sh), its
# modules renamed `_today`: with the filter's number 0 and the mask off the pins' values are its
TODAY ?= 3c21d2f
WAS   = $(OBJ)/today
SEEDS ?= 1 2
run: $(OBJ)/Vtb_own_flt
	@for s in $(SEEDS); do \
		echo "seed $$s"; \
		./$(OBJ)/Vtb_own_flt +verilator+seed+$$s +verilator+rand+reset+2 $(ARGS) || exit 1; \
	done
$(WAS)/stamp:
	mkdir -p $(WAS)
	../ref/show.sh $(TODAY) fpga/own/vid_geom.sv  | sed -e 's/^module vid_geom /module vid_geom_today /' -e 's/vid_ratio/vid_ratio_today/g' > $(WAS)/vid_geom_today.sv
	../ref/show.sh $(TODAY) fpga/own/vid_fetch.sv | sed 's/^module vid_fetch /module vid_fetch_today /' > $(WAS)/vid_fetch_today.sv
	../ref/show.sh $(TODAY) fpga/own/vid_scale.sv | sed 's/^module vid_scale /module vid_scale_today /' > $(WAS)/vid_scale_today.sv
	../ref/show.sh $(TODAY) fpga/own/osd_layer.sv | sed 's/^module osd_layer /module osd_layer_today /' > $(WAS)/osd_layer_today.sv
	grep -q '^module vid_geom_today ' $(WAS)/vid_geom_today.sv && grep -q '^module vid_ratio_today ' $(WAS)/vid_geom_today.sv
	grep -q '^module vid_fetch_today ' $(WAS)/vid_fetch_today.sv && grep -q '^module vid_scale_today ' $(WAS)/vid_scale_today.sv
	grep -q '^module osd_layer_today ' $(WAS)/osd_layer_today.sv
	touch $(WAS)/stamp
$(OBJ)/Vtb_own_flt: $(RTL) $(TB) $(WAS)/stamp
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal $(WARN) --top-module tb_own_flt -Mdir $(OBJ) $(RTL) \
		$(WAS)/vid_geom_today.sv $(WAS)/vid_fetch_today.sv $(WAS)/vid_scale_today.sv $(WAS)/osd_layer_today.sv tb_own_flt.sv
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module vid_mask $(OWN)/vid_mask.sv $(OWN)/dc_ram.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module vid_scale $(OWN)/vid_scale.sv $(OWN)/dc_ram.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module ctl_system $(OWN)/ctl_system.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module osd_layer $(OWN)/osd_layer.sv $(OWN)/dc_ram.sv
clean:
	rm -rf $(OBJ)
.PHONY: run lint clean
