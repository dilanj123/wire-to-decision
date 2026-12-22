TOPLEVEL_LANG := verilog
SIM ?= verilator
TOPLEVEL := wire_w1_book_decision_top
COCOTB_TEST_MODULES := test_w1_book
VERILOG_SOURCES := $(abspath ../../rtl/common/wire_decision_engine.sv) \
 $(abspath ../../rtl/w1/wire_w1_pipelined_book.sv) \
 $(abspath ../../rtl/w1/wire_w1_book_decision_top.sv)
COMPILE_ARGS += --language 1800-2012
include $(shell cocotb-config --makefiles)/Makefile.sim
