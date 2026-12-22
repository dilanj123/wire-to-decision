# WIRE-036 — M3 ECP5 timing route (honest Fmax)

Scope: place-and-route `wire_w1_top` (with W2 telemetry) on ECP5 via
Yosys + nextpnr-ecp5; report achieved Fmax, slack vs target, resources,
critical-path endpoints. Reproducible by one command from
`flow/w1_ecp5/` (see its README for the OOC-shell rationale: 1,430 IO
bits, no board/pinout yet).

Rules: target 50 MHz, `--timing-allow-fail`, seed 1 (≤3 seeds, report
all — no seed farming); at most two targeted RTL fix iterations, each
re-routed and re-tested (cocotb `tb/w1_top`, plus `tb/w1_telemetry` if
telemetry is touched); no 156.25 MHz / line-rate claim — ECP5U has no
SERDES and the historical Arch-A objective stays historical.

Done when: routed result + constraints in-repo, Fmax/slack plain,
throughput stated only as bytes/msgs per second at the achieved clock
with workload, final RTL passes the M1 suite. Local only; commit/push
remain owner gates.
