# wire_host — W3 host harness

Replays synthetic frames (the `WIRE_REPLAY_V1` files used by `tools/cpp`)
at a board, captures the decision records that come back, and checks them
against the expected decisions from the C++ oracle in `../cpp`.
Built for the W3 physical gate; useful before any board exists.

## Build and test

```sh
cmake -S . -B build && cmake --build build
ctest --test-dir build --output-on-failure
```

Tests: mock loopback, a corrupted-decision negative control, and a UDP
loopback against `serve-mock` (a stand-in board on 127.0.0.1).

## Use

```sh
# No hardware: in-process mock (host plumbing only, not board evidence)
./build/wire_host run --replay ../cpp/replays/canonical.w2d --transport mock

# Board on the LAN: send MoldUDP64 payloads, collect decision records.
# Pace the frames — the W1 core is slow (30.71 MHz routed on ECP5), so do
# not blast it at line rate and call the drops a board bug.
./build/wire_host run --replay ../cpp/replays/canonical.w2d --transport udp \
    --host 192.168.1.50 --port 1234 --pace-us 1000 \
    --capture capture.log
```

Exit code 0 means every decision and the final state matched. The counters
line (`frames_sent=… decisions_received=… mismatches=… result=PASS`) is the
report. `--expected FILE` checks against a saved `WIRE_RTL_LOG_V1` log
instead of the oracle; `--capture FILE` writes one, so
`w2d_checker compare` can re-check a capture offline.

## Board contract (what the FPGA side must do)

- Listen for UDP on the configured destination IP/port; the payload is
  MoldUDP64 exactly as in the replay frames (the host OS builds the
  Ethernet/IP/UDP headers, so board config must match the address used).
- Reply to the sender with one UDP datagram per decision, text format:
  `DECISION action=BUY mold_sequence=N itch_timestamp=N imbalance=N`
- Send one final `STATE bid_total=N ask_total=N expected_sequence=N quarantined=0|1`.
- Synthetic data only. A PASS here proves host↔board functional exchange
  at the paced rate used — not line rate, not latency. See
  `w3-decision.md` in the goal directory for claim boundaries.
