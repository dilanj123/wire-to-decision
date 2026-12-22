# M3 core-timing constraint for the OOC shell (see README.md).
# Single clock domain; 50 MHz target. Achieved Fmax is whatever the
# routed report says -- this file does not assert the design meets it.
# No IO delay constraints: there is no board/pinout, and the shell
# registers every core input/output, so IO paths are FF<->core.
create_clock -name clk -period 20.000 [get_ports clk]
