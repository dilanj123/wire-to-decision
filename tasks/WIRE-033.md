# WIRE-033 — W1 milestone 1c: pipelined book (22 Dec 2026)

architecture. Scope: `rtl/w1/wire_w1_pipelined_book.sv` (drop-in for
`rtl/common/wire_order_book.sv` plus `pipeline_busy`/`hazard_stall`
diagnostics) and `rtl/w1/wire_w1_book_decision_top.sv` (pipelined book
feeding the unchanged decision/risk-budget engine). Three elastic in-order
stages: S0 accept + synchronous EBR read issue (cross-set REPLACE issues
primary then secondary reads), S1 registered compare/compute from the RAM
output register, S2 validated atomic write plan committing row/valid bits,
48-bit side totals and the commit register in one cycle (cross-set REPLACE
clears the old way in the same cycle). Semantics preserved exactly: single
tracked symbol, 512x2 = 1,024-entry bounded store, frozen XOR-fold hash, no
eviction, A/F/E/C/X/D/U events (P/other-locate non-mutating upstream),
identical error codes/precedence, fail-closed quarantine.
Hazards: same-set/same-reference RAW handled by scoreboard stall at read
issue (no row forwarding; independent sets sustain 1 accept/cycle in
simulation); aggregates forwarded from the S2 plan; an error plan squashes
younger in-flight events; upstream fatal drains the accepted prefix in
order then emits one upstream error; commit/decision backpressure stalls
the pipeline with stable payloads and no loss/reorder, so the risk budget
is spent at most once per commit.
Gate 1c: cocotb tb/w1_book 8/8 (lifecycle all kinds + budget, same-reference
back-to-back + independent throughput, collisions/capacity/replace
atomicity + all error codes + squash, full 1,024 store, backpressure stall
stability, upstream drain + reset while busy, seeded random vs Python
OrderBook+DecisionModel oracle, negative control); regressions 1a 3/3,
1b 7/7, Python model 71/71, functional_mvp 15/15; Verilator lint clean;
Yosys synth_ecp5 resource count (unrouted, no timing/line-rate claim).
Out of scope: full-top parser+book+decision integration, TX, telemetry,
