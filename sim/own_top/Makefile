VERILATOR ?= verilator
OWN   = ../../fpga/own
ROOT  = ../..
FW    = $(OWN)/pinedra_top.sv $(OWN)/hps_ports.sv $(OWN)/main_link.sv $(OWN)/ctl_system.sv $(OWN)/ctl_core.sv \
        $(OWN)/conf_rom.sv $(OWN)/osd_layer.sv $(OWN)/dc_ram.sv $(OWN)/mem_guard.sv $(OWN)/port_share.sv $(OWN)/snd_ring.sv \
        $(OWN)/snd_out.sv $(OWN)/vid_mode.sv $(OWN)/vid_geom.sv $(OWN)/vid_fetch.sv $(OWN)/vid_scale.sv $(OWN)/vid_mask.sv \
        $(OWN)/vid_meter.sv $(OWN)/sync_comp.sv $(OWN)/yc_enc.sv $(OWN)/dv_out.sv $(OWN)/analog_out.sv \
        $(OWN)/board_io.sv
# the core's files, as this framework's fpga/own/files.qip lists them; QIP=files_es2.qip: the OpenGL ES 2.0 profile's
QIP  ?= files.qip
CORE  = $(addprefix $(ROOT)/,$(shell grep 'SYSTEMVERILOG_FILE \.\./\.\./rtl' $(OWN)/$(QIP) | sed 's/.*FILE \.\.\/\.\.\///'))
OBJ   = obj_dir
WARN  = -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-BLKSEQ -Wno-INITIALDLY \
        -Wno-UNUSEDPARAM -Wno-SYNCASYNCNET -Wno-PINCONNECTEMPTY -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD
# The analog path as it was before the colour encoder (commit BEFORE, kept in sim/ref, ../ref/show.sh),
# its modules renamed `_before`: with the encoder off the framework's is theirs
BEFORE ?= 89175a2
WAS    = $(OBJ)/before
OLD    = $(WAS)/analog_out_before.sv $(WAS)/dv_out_before.sv $(WAS)/sync_comp_before.sv
# the bench: the framework with stand-ins for Intel's blocks and for the core
run: $(OBJ)/Vtb_own_top cfgstr.hex yc_sin.hex
	./$(OBJ)/Vtb_own_top +verilator+seed+1 +verilator+rand+reset+2
cfgstr.hex: $(ROOT)/fpga/confstr/pinedra.txt $(ROOT)/fpga/mkconfstr.py
	python3 $(ROOT)/fpga/mkconfstr.py $(ROOT)/fpga/confstr/pinedra.txt cfgstr.hex > /dev/null
yc_sin.hex: $(OWN)/mk_yc_sin.py
	python3 $(OWN)/mk_yc_sin.py yc_sin.hex
$(WAS)/stamp:
	mkdir -p $(WAS)
	../ref/show.sh $(BEFORE) fpga/own/analog_out.sv | sed -e 's/^module analog_out /module analog_out_before /' -e 's/sync_comp u_cs/sync_comp_before u_cs/' > $(WAS)/analog_out_before.sv
	../ref/show.sh $(BEFORE) fpga/own/dv_out.sv     | sed -e 's/^module dv_out /module dv_out_before /'         -e 's/sync_comp u_cs/sync_comp_before u_cs/' > $(WAS)/dv_out_before.sv
	../ref/show.sh $(BEFORE) fpga/own/sync_comp.sv  | sed -e 's/^module sync_comp /module sync_comp_before /' > $(WAS)/sync_comp_before.sv
	grep -q '^module analog_out_before ' $(WAS)/analog_out_before.sv && grep -q '^module dv_out_before ' $(WAS)/dv_out_before.sv
	grep -q '^module sync_comp_before ' $(WAS)/sync_comp_before.sv && grep -q 'sync_comp_before u_cs' $(WAS)/dv_out_before.sv
	grep -q 'sync_comp_before u_cs' $(WAS)/analog_out_before.sv
	touch $(WAS)/stamp
$(OBJ)/Vtb_own_top: $(FW) stubs.sv core_stub.sv tb_own_top.sv $(WAS)/stamp
	$(VERILATOR) --binary --timing -O3 -Wall -Wno-fatal $(WARN) -Wno-REALCVT --top-module tb_own_top -Mdir $(OBJ) $(FW) $(OLD) stubs.sv core_stub.sv tb_own_top.sv
# the top level read with the real core: every port there, every width right
lint:
	$(VERILATOR) --lint-only --timing -Wall -Wno-fatal $(WARN) -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE -Wno-UNSIGNED -Wno-CMPCONST -Wno-ALWCOMBORDER -Wno-LATCH -Wno-VARHIDDEN -Wno-GENUNNAMED -Wno-IMPLICIT -Wno-UNDRIVEN --top-module pinedra_top $(if $(findstring es2,$(QIP)),+define+PND_ES2) $(FW) stubs.sv $(CORE)
clean:
	rm -rf $(OBJ) cfgstr.hex yc_sin.hex
.PHONY: run lint clean
