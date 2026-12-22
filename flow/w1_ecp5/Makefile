# M3: ECP5 place-and-route of wire_w1_top (with W2 telemetry), core timing.
#
# One command:   make -C flow/w1_ecp5 route
# Tools default to PATH; point OSS_CAD_BIN at an OSS CAD Suite bin dir if
# yosys/nextpnr-ecp5 are not on PATH, e.g.
#   make -C flow/w1_ecp5 route OSS_CAD_BIN=$$HOME/workspace/tools/oss-cad-suite/bin
#
# The routed top is the OOC shell wire_w1_top_ooc (registered IO, see
# README.md / gen_ooc.py): wire_w1_top has 1,430 IO bits, more than any
# ECP5 package, and no board/pinout exists yet. IO pins are therefore
# auto-placed (--lpf-allow-unconstrained, no LPF); only clk/rst/serial_in/
# xor_out reach pins. This measures core Fmax, not board IO timing.
#
# Device: LFE5U-85F (--85k, largest ECP5U; the design does not fit the
# smaller parts), CABGA381 (nextpnr default package), speed grade 6
# (slowest/conservative). Target 50 MHz (timing.sdc + --freq, kept in
# sync manually); --timing-allow-fail so the route completes and reports
# achieved Fmax honestly instead of aborting. Seed 1 only -- no seed
# farming (plan cap: <=3 seeds, report all).
# Router: router2. The default router1 was tried first (same seed/device/
# constraint): placement completed (pre-route estimate 29.02 MHz) but
# routing stalled -- 152k iterations, 51,705/130,315 arcs remaining, no
# log progress for ~8 min -- and was killed after ~31 min wall. router2
# is a completion choice, not a timing search; both attempts are logged.
OSS_CAD_BIN ?=
YOSYS       ?= $(OSS_CAD_BIN)yosys
NEXTPNR     ?= $(OSS_CAD_BIN)nextpnr-ecp5
PYTHON      ?= python3
FREQ        ?= 50
SEED        ?= 1
SPEED       ?= 6
DEVICE      ?= --85k
PACKAGE     ?= CABGA381
ROUTER      ?= router2

ROOT  := ../..
BUILD := build
RTL   := $(ROOT)/rtl/w1/wire_w1_ingress_fifo.sv \
         $(ROOT)/rtl/w1/wire_w1_event_fifo.sv \
         $(ROOT)/rtl/w1/wire_wide_itch_decoder.sv \
         $(ROOT)/rtl/w1/wire_w1_parser_top.sv \
         $(ROOT)/rtl/common/wire_decision_engine.sv \
         $(ROOT)/rtl/w1/wire_w1_pipelined_book.sv \
         $(ROOT)/rtl/w1/wire_w1_book_decision_top.sv \
         $(ROOT)/rtl/w1/wire_w1_telemetry.sv \
         $(ROOT)/rtl/w1/wire_w1_top.sv \
         wire_w1_top_ooc.sv

.PHONY: route synth summary clean
route: $(BUILD)/nextpnr.log summary

synth: $(BUILD)/wire_w1_top_ooc.json

wire_w1_top_ooc.sv: gen_ooc.py $(ROOT)/rtl/w1/wire_w1_top.sv
	$(PYTHON) gen_ooc.py

$(BUILD)/wire_w1_top_ooc.json: $(RTL) Makefile
	mkdir -p $(BUILD)
	$(YOSYS) -Q -l $(BUILD)/yosys.log -p \
	  "read_verilog -sv $(RTL); synth_ecp5 -top wire_w1_top_ooc -json $@; stat"

$(BUILD)/nextpnr.log: $(BUILD)/wire_w1_top_ooc.json timing.sdc Makefile
	$(NEXTPNR) $(DEVICE) --package $(PACKAGE) --speed $(SPEED) \
	  --json $(BUILD)/wire_w1_top_ooc.json \
	  --freq $(FREQ) --sdc timing.sdc \
	  --lpf-allow-unconstrained --seed $(SEED) --router $(ROUTER) \
	  --timing-allow-fail \
	  --report $(BUILD)/report.json \
	  --textcfg $(BUILD)/wire_w1_top_ooc.cfg \
	  -l $(BUILD)/nextpnr.log

summary:
	@$(PYTHON) summary.py $(BUILD)/report.json $(BUILD)/nextpnr.log

clean:
	rm -rf $(BUILD)
