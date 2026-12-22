# WIRE-031 — Wire to Execution (Master Plan W1, authorised 22 Dec 2026)

Single chosen architecture: 64-bit native-stream pipelined datapath.
Milestone 1a: `rtl/w1/wire_wide_itch_decoder.sv` — 64-bit beats (data/keep/last,
lane 0 = first byte, legal keep = contiguous low mask) into a 44-byte reservoir,
registered classification/validation, emitting the existing normalized event
interface of `wire_itch_decoder` with identical semantics (A/F/E/C/X/D/U events,
P and other-locate non-mutating, symbol/side/length/boundary rejects,
recovery latch until rearm). Event register backpressures parser; event FIFO,
wide outer-header parser, pipelined book, decision/TX and timing are later
milestones. No physical/line-rate claim from simulation.
Gate 1a: cocotb tb/wide_itch_decoder passes all message types, backpressure,
truncation/bad-length/unsupported rejects; existing regressions still pass.
