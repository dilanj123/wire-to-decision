TOPLEVEL_LANG := verilog
SIM ?= verilator
TOPLEVEL := wire_w1_top
COCOTB_TEST_MODULES := test_w1_telemetry
VERILOG_SOURCES := $(abspath ../../rtl/w1/wire_w1_ingress_fifo.sv) \
 $(abspath ../../rtl/w1/wire_w1_event_fifo.sv) \
 $(abspath ../../rtl/w1/wire_wide_itch_decoder.sv) \
 $(abspath ../../rtl/w1/wire_w1_parser_top.sv) \
 $(abspath ../../rtl/common/wire_decision_engine.sv) \
 $(abspath ../../rtl/w1/wire_w1_pipelined_book.sv) \
 $(abspath ../../rtl/w1/wire_w1_book_decision_top.sv) \
 $(abspath ../../rtl/w1/wire_w1_telemetry.sv) \
 $(abspath ../../rtl/w1/wire_w1_top.sv)
COMPILE_ARGS += --language 1800-2012
include $(shell cocotb-config --makefiles)/Makefile.sim
