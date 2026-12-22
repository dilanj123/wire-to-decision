# WIRE-034 — W1 full-top integration (22 Dec 2026)

architecture, following WIRE-032 (1b parser) and WIRE-033 (1c pipelined
book). Scope: `rtl/w1/wire_w1_top.sv`, wiring only — the 1b parser top
(`wire_w1_parser_top`: fixed-offset Eth/IPv4/UDP/Mold classification,
beat-reservoir lane offsets, 44B assembly replayed into the 1a wide ITCH
decoder, 8-entry normalised event FIFO with in-order fatal token) feeds
the 1c `wire_w1_book_decision_top` (pipelined 512x2 book + unchanged
risk-budget decision engine) on the normalised event interface.
`upstream_recovery_required` is driven by the parser's
`recovery_required`, which asserts only when the fatal token reaches the
FIFO head, so every complete prefix event is accepted by the book first;
the book then drains the prefix in order (commits/decisions still emit),
raises exactly one upstream error (code 8) and stays quarantined until
rst/rearm. Exposed at the top: rx stream, all parser/decision config,
commit stream (valid/ready observed), decision stream
(`decision_ready` input), error stream (`error_ready` input), parser and
book recovery/quarantine separately plus their OR, recovery stage,
current expected sequence, bid/ask totals, previous imbalance, remaining
budget, decision count, event FIFO occupancy/high-water, pipeline
busy/hazard diagnostics, observed event kind/sequence, all parser stage
reject diagnostics, and the book debug lookup. No semantics are added,
dropped or reordered by the integration; single-symbol 512x2 store,
frozen hash, no eviction, A/F/E/C/X/D/U (P/other-locate non-mutating),
fail-closed quarantine and budget-spent-once-per-commit are preserved
from 1a–1c. Decision backpressure propagates through the commit
register, book pipeline and event FIFO to `rx_ready` with stable
payloads and no loss/reorder.
Gate: cocotb `tb/w1_top` against the Python `ReferenceOracle` on whole
frames — (1) multi-message/multi-frame lifecycle (A/F/P/other-locate/
E/C/X/D/U, heartbeat, padding) with exact commits/decisions/totals/
budget/sequence, (2) fatal truncated suffix: prefix commits and
decision first, then recovery, one upstream error, no commit after the
fatal, new frames refused, rearm reuse, (3) decision backpressure stall
stability/no loss with backpressure reaching the event FIFO and rx,
(4) seeded random valid frames (~200 mutation events) exact vs oracle,
(5) negative control: checker rejects corrupted/dropped/reordered
expectations. Plus regressions 1b parser, 1c book and the Python model,
Verilator lint, and a Yosys `synth_ecp5` resource count (unrouted, no
and logs once executed; this brief claims no result by itself.
Out of scope: TX, telemetry (W2), CDC/MAC/PHY, physical board, timing
