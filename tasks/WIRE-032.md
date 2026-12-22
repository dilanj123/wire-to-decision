# WIRE-032 — W1 milestone 1b: event FIFO + wide outer parser (22 Dec 2026)

architecture. Scope: `rtl/w1/wire_w1_event_fifo.sv` (8-entry x 342-bit
normalised event/fatal-token FIFO, registered head), `rtl/w1/wire_w1_ingress_fifo.sv`
(4-beat), `rtl/w1/wire_w1_parser_top.sv` (drop-in for `wire_arch_a_parser_top`
plus `parser_quarantine`/FIFO occupancy diagnostics): fixed-offset
Ethernet/IPv4/UDP/MoldUDP64 classification of the 62-byte fixed profile,
beat-reservoir lane consumption (Mold blocks at any lane offset, length fields
split across beats), per-message 44-byte assembly replayed into the milestone-1a
`wire_wide_itch_decoder`. Semantics preserved: single tracked locate,
A/F/E/C/X/D/U events, P/other-locate non-mutating, non-fatal outer filters,
fatal quarantine with in-order fatal token behind prefix events (recovery only
when the token reaches the FIFO head), sequence advance on structural success
only, illegal keep fatal (Eth code 3), all config latched on rst/rearm,
explicit backpressure to rx_ready with no event loss.
Gate 1b: cocotb tb/w1_parser (multi-message, heartbeat/padding, FIFO-fill
backpressure, filter vs fatal, truncated-suffix prefix-before-token, bad Mold
length, sequence mismatch, illegal keep, rearm recovery, negative control);
1a decoder, Python model and functional_mvp regressions; Verilator lint;
Yosys synth_ecp5 resource count (unrouted, no timing/line-rate claim).
Out of scope: pipelined book (1c), decision/TX, telemetry beyond occupancy,
