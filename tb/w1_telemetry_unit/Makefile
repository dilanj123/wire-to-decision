TOPLEVEL_LANG := verilog
SIM ?= verilator
TOPLEVEL := wire_w1_telemetry
COCOTB_TEST_MODULES := test_w1_telemetry_unit
VERILOG_SOURCES := $(abspath ../../rtl/w1/wire_w1_telemetry.sv)
COMPILE_ARGS += --language 1800-2012 -GCOUNTER_W=3
include $(shell cocotb-config --makefiles)/Makefile.sim
