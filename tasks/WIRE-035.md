# WIRE-035 — W2 embedded telemetry (22 Dec 2026)

no standalone repo). Scope: `rtl/w1/wire_w1_telemetry.sv` (reusable
parameterised passive counter/timestamp/histogram block, snapshot register
read port) integrated into `rtl/w1/wire_w1_top.sv` behind a runtime
`telem_enable` input. Passive taps only: no signal from telemetry feeds
the datapath, so functional outputs must be bit-identical with telemetry
enabled or disabled — that is the acceptance gate, not an A/B study.

Counters (saturating, width parameterised): rx beats/frames accepted,
rx stall cycles, events accepted, event stall cycles, commits, decisions,
decision stall cycles, book errors, parser reject cycles (any stage),
hazard-stall cycles, pipeline-busy cycles. Latency: event-accept to
commit-handshake cycles via a 16-entry timestamp queue (in-order; flushed
on error handshake, which ends the epoch; overflow counted, sample
dropped). Histogram bins (cycles): ≤4, ≤8, ≤16, ≤32, ≤64, ≤128, ≤256,
>256, plus samples/min/max/sum for host percentile/mean. FIFO occupancy
and high-water are captured into the snapshot. Timestamp is a free-running
48-bit cycle counter (single clock domain; no ns claim). Snapshot:
`snap_req` pulse atomically copies live counters to shadow registers and
increments epoch; live counting continues; `snap_addr`/`snap_data` reads
the shadow (map in RTL header). Reset clears everything including epoch
and timestamp; rearm clears counters/histogram/latency queue but preserves
epoch and timestamp so epochs stay comparable. Disabled: all counters and
timestamp freeze at their cleared values.

Gate: cocotb `tb/w1_telemetry` (counts vs stimulus event log, snapshot
frozen while traffic continues, on/off bit-identical commits/decisions/
errors/totals under decision backpressure, error+reject counts and rearm
clearing, negative control) + `tb/w1_telemetry_unit` (saturation at small
counter width, histogram bin edges, snapshot epoch) + w1_top regression
once with telemetry present + Verilator lint + Yosys synth_ecp5 resource
once executed; this brief claims no result by itself.
Out of scope: AXI-Lite/APB bus (snapshot read port is the register
interface), CDC, trace buffer, TX, physical board, publication.
