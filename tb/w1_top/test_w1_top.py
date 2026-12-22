"""WIRE-034 W1 full-top tests: parser -> event FIFO -> pipelined book ->
decision, checked frame-by-frame against the Python ReferenceOracle.

Coverage: (1) multi-message/multi-frame lifecycle (A/F/P/other-locate/
E/C/X/D/U, heartbeat, Ethernet padding) with exact commits, decisions,
totals, budget and sequence; (2) fatal truncated suffix -- prefix
commits/decision first, then recovery, exactly one upstream error, no
commit after the fatal, new frames refused, rearm reuse; (3) decision
backpressure stall stability/no loss, with backpressure reaching the
event FIFO and rx_ready; (4) seeded random valid frames (~200 mutation
events) exact vs oracle; (5) negative control proving the checker
rejects corrupted/dropped/reordered expectations. Monitors assert
commit/decision/error payload stability under stall in every test.
"""
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "model" / "python"))
from wire_to_decision.hash import order_set_index  # noqa: E402
from wire_to_decision.oracle import ReferenceOracle  # noqa: E402
from wire_to_decision.types import ModelConfig  # noqa: E402

LOCATE = 0x2345
SYMBOL = b"ALPH    "
SESSION = b"SESSION001"
DST_IP = bytes([192, 168, 1, 10])
DST_PORT = 5000
SEQ0 = 0x1000
BUY, SELL = 0, 1
ERR_UPSTREAM = 8
STAGE_FRAMER = 5


def put(d, o, w, v):
    d[o:o + w] = v.to_bytes(w, "big")


def itch(kind, ref=0x1122334455667788, new_ref=0x8877665544332211, qty=10,
         price=100, side=b"B", locate=LOCATE, ts=0x010203040500):
    size = {"A": 36, "F": 40, "E": 31, "C": 36, "X": 23, "D": 19,
            "U": 35, "P": 44}[kind]
    d = bytearray(size)
    d[0] = ord(kind)
    put(d, 1, 2, locate); put(d, 3, 2, 0xA100); put(d, 5, 6, ts)
    if kind in "AF":
        put(d, 11, 8, ref); d[19] = side[0]; put(d, 20, 4, qty)
        d[24:32] = SYMBOL; put(d, 32, 4, price)
        if kind == "F":
            d[36:40] = b"MPID"
    elif kind in "ECX":
        put(d, 11, 8, ref); put(d, 19, 4, qty)
    elif kind == "D":
        put(d, 11, 8, ref)
    elif kind == "U":
        put(d, 11, 8, ref); put(d, 19, 8, new_ref)
        put(d, 27, 4, qty); put(d, 31, 4, price)
    return bytes(d)


def mold_body(messages, seq=SEQ0, session=SESSION, count=None):
    if count is None:
        count = len(messages)
    body = bytearray()
    body += session
    body += seq.to_bytes(8, "big")
    body += count.to_bytes(2, "big")
    for m in messages:
        body += len(m).to_bytes(2, "big") + m
    return bytes(body)


def frame(mold_payload, dst_ip=DST_IP, dst_port=DST_PORT, padding=b""):
    udp_len = 8 + len(mold_payload)
    ip_total = 20 + udp_len
    ip = bytearray(20)
    ip[0] = 0x45
    put(ip, 2, 2, ip_total)
    put(ip, 4, 2, 0x1234)
    ip[8] = 64
    ip[9] = 17
    ip[12:16] = bytes([10, 0, 0, 1])
    ip[16:20] = dst_ip
    s = sum(int.from_bytes(ip[i:i + 2], "big") for i in range(0, 20, 2))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    put(ip, 10, 2, (~s) & 0xFFFF)
    udp = bytearray(8)
    put(udp, 0, 2, 4000)
    put(udp, 2, 2, dst_port)
    put(udp, 4, 2, udp_len)
    eth = bytes.fromhex("00112233445566778899aabb") + (0x0800).to_bytes(2, "big")
    return eth + bytes(ip) + bytes(udp) + mold_payload + padding


def check_sequence(name, expected, got):
    """Scoreboard comparison; the negative control corrupts `expected`."""
    if list(expected) != list(got):
        raise AssertionError(
            f"{name} mismatch:\n  expected {list(expected)}\n  got      {list(got)}")


def signed49(value):
    value = int(value)
    return value - (1 << 49) if value & (1 << 48) else value


def make_config(seq, threshold, budget):
    return ModelConfig(int.from_bytes(DST_IP, "big"), DST_PORT, LOCATE,
                       True, SYMBOL, SESSION, seq, threshold, budget, True)


class Shadow:
    """Order-quantity shadow used only to derive per-commit totals.

    The oracle result decides which messages applied; the shadow turns
    each applied event into the (bid, ask) totals that commit must
    carry, and is cross-checked against the oracle book totals at every
    frame boundary, so a shadow bug cannot silently agree with the RTL.
    """

    def __init__(self):
        self.orders = {}  # ref -> [remaining_qty, side]

    @property
    def totals(self):
        bid = sum(q for q, s in self.orders.values() if s == BUY)
        ask = sum(q for q, s in self.orders.values() if s == SELL)
        return bid, ask

    def apply_result(self, result):
        commits = []
        for msg in result.messages:
            if msg.book_result is None or not msg.book_result.applied:
                continue
            e = msg.decode_result.event
            kind = e.kind.name
            if kind == "ADD":
                assert e.new_order_reference not in self.orders
                self.orders[e.new_order_reference] = [
                    e.quantity, BUY if e.side.value == "B" else SELL]
            elif kind in ("EXECUTE", "EXECUTE_WITH_PRICE", "CANCEL"):
                entry = self.orders[e.old_order_reference]
                entry[0] -= e.quantity
                assert entry[0] >= 0
                if entry[0] == 0:
                    del self.orders[e.old_order_reference]
            elif kind == "DELETE":
                del self.orders[e.old_order_reference]
            elif kind == "REPLACE":
                side = self.orders.pop(e.old_order_reference)[1]
                assert e.new_order_reference not in self.orders
                self.orders[e.new_order_reference] = [e.quantity, side]
            else:  # pragma: no cover - oracle kinds are frozen
                raise AssertionError(f"unexpected kind {kind}")
            bid, ask = self.totals
            commits.append((e.mold_sequence, e.itch_timestamp, bid, ask))
        return commits


def decisions_from(result):
    return [(BUY if d.action.value == "BUY" else SELL,
             d.trigger_mold_sequence, d.itch_timestamp, d.signed_imbalance)
            for d in result.decisions]


class Bench:
    def __init__(self, dut):
        self.d = dut
        self.commits = []    # (seq, ts, bid, ask)
        self.decisions = []  # (action, seq, ts, imbalance)
        self.errors = []     # code
        self.rx_ready_low_seen = False
        self._prev_stalled = {}

    async def start(self):
        cocotb.start_soon(Clock(self.d.clk, 10, unit="ns").start())
        cocotb.start_soon(self._monitor())

    async def _monitor(self):
        d = self.d
        while True:
            await FallingEdge(d.clk)
            await Timer(1, unit="ns")
            channels = {
                "commit": (int(d.commit_valid.value),
                           int(d.commit_ready.value),
                           (int(d.commit_mold_sequence.value),
                            int(d.commit_itch_timestamp.value),
                            int(d.commit_bid_total.value),
                            int(d.commit_ask_total.value)), self.commits),
                "decision": (int(d.decision_valid.value),
                             int(d.decision_ready.value),
                             (int(d.decision_action.value),
                              int(d.decision_mold_sequence.value),
                              int(d.decision_itch_timestamp.value),
                              signed49(d.decision_signed_imbalance.value)),
                             self.decisions),
                "error": (int(d.error_valid.value), int(d.error_ready.value),
                          int(d.error_code.value), self.errors),
            }
            for name, (valid, ready, payload, sink) in channels.items():
                prev = self._prev_stalled.get(name)
                if prev is not None:
                    assert valid, f"{name} valid dropped under stall"
                    assert payload == prev, (
                        f"{name} payload changed under stall: {prev} -> {payload}")
                if valid and ready:
                    sink.append(payload)
                    self._prev_stalled[name] = None
                elif valid and not ready:
                    self._prev_stalled[name] = payload
                else:
                    self._prev_stalled[name] = None

    async def reset(self, *, seq=SEQ0, threshold=10, budget=3, enable=1,
                    rearm=False):
        d = self.d
        await FallingEdge(d.clk)
        d.cfg_destination_ipv4.value = int.from_bytes(DST_IP, "big")
        d.cfg_destination_udp_port.value = DST_PORT
        d.cfg_active_session.value = int.from_bytes(SESSION, "big")
        d.cfg_expected_sequence.value = seq
        d.cfg_tracked_stock_locate.value = LOCATE
        d.cfg_symbol_check_enable.value = 1
        d.cfg_expected_stock_symbol.value = int.from_bytes(SYMBOL, "big")
        d.cfg_decision_threshold.value = threshold
        d.cfg_initial_budget.value = budget
        d.decision_enable.value = enable
        d.rx_data.value = 0; d.rx_keep.value = 0
        d.rx_valid.value = 0; d.rx_last.value = 0
        d.decision_ready.value = 1
        d.error_ready.value = 1
        d.debug_reference.value = 0
        d.telem_enable.value = 1
        d.telem_snap_req.value = 0
        d.telem_snap_addr.value = 0
        d.rst.value = 0 if rearm else 1
        d.rearm.value = 1 if rearm else 0
        await RisingEdge(d.clk)
        await FallingEdge(d.clk)
        d.rst.value = 0
        d.rearm.value = 0
        self.commits.clear()
        self.decisions.clear()
        self.errors.clear()
        self._prev_stalled.clear()
        self.rx_ready_low_seen = False
        await RisingEdge(d.clk)

    async def send_frame(self, data, timeout=20000):
        d = self.d
        beats = [data[i:i + 8] for i in range(0, len(data), 8)] or [b""]
        for idx, chunk in enumerate(beats):
            d.rx_data.value = int.from_bytes(chunk.ljust(8, b"\0"), "little")
            d.rx_keep.value = (1 << len(chunk)) - 1 if chunk else 0x01
            d.rx_last.value = 1 if idx == len(beats) - 1 else 0
            d.rx_valid.value = 1
            for _ in range(timeout):
                await FallingEdge(d.clk)
                ready = int(d.rx_ready.value)
                if not ready:
                    self.rx_ready_low_seen = True
                await RisingEdge(d.clk)
                if ready:
                    break
            else:
                raise AssertionError("rx beat never accepted")
        d.rx_valid.value = 0; d.rx_last.value = 0

    async def wait_for(self, desc, fn, timeout=8000):
        for _ in range(timeout):
            await RisingEdge(self.d.clk)
            await Timer(1, unit="ns")
            if fn():
                return
        raise AssertionError(
            f"timeout waiting for {desc}: commits={self.commits} "
            f"decisions={self.decisions} errors={self.errors} "
            f"occupancy={int(self.d.event_fifo_occupancy.value)} "
            f"recovery={int(self.d.recovery_required.value)} "
            f"seq={int(self.d.current_expected_sequence.value)}")

    async def wait_commits(self, n):
        await self.wait_for(f"{n} commits", lambda: len(self.commits) >= n)

    async def wait_errors(self, n):
        await self.wait_for(f"{n} errors", lambda: len(self.errors) >= n)

    async def wait_seq(self, value):
        await self.wait_for(
            f"expected sequence {value}",
            lambda: int(self.d.current_expected_sequence.value) == value)

    async def wait_cycles(self, n):
        for _ in range(n):
            await RisingEdge(self.d.clk)

    def totals(self):
        return int(self.d.bid_total.value), int(self.d.ask_total.value)

    def check_state(self, oracle, shadow):
        """Frame-boundary state must match oracle and shadow exactly."""
        assert shadow.totals == (oracle.book.bid_total, oracle.book.ask_total), \
            (shadow.totals, oracle.book.bid_total, oracle.book.ask_total)
        assert self.totals() == shadow.totals, (self.totals(), shadow.totals)
        assert int(self.d.remaining_budget.value) == \
            oracle.decision_model.current_budget
        assert int(self.d.decision_count.value) == \
            oracle.decision_model.decision_count
        assert signed49(self.d.previous_imbalance.value) == \
            oracle.decision_model.previous_imbalance
        assert int(self.d.current_expected_sequence.value) == \
            oracle.framing_state.expected_sequence


@cocotb.test()
async def test_multi_message_multi_frame_lifecycle(dut):
    """Whole frames vs ReferenceOracle: A/F/P/other-locate/E/C/X/D/U,
    heartbeat (no sequence advance) and a padded second frame."""
    b = Bench(dut)
    await b.start()
    threshold, budget = 10, 3
    await b.reset(seq=SEQ0, threshold=threshold, budget=budget)
    oracle = ReferenceOracle(make_config(SEQ0, threshold, budget))
    shadow = Shadow()
    exp_commits, exp_decisions = [], []

    r1, r2, r3, r4 = 0x1001, 0x2002, 0x3003, 0x4004
    frames = [
        frame(mold_body([
            itch("A", ref=r1, qty=12, price=100, side=b"B", ts=1),
            itch("F", ref=r2, qty=5, price=101, side=b"S", ts=2),
            itch("P", ts=3),                              # non-mutating
            itch("A", ref=0x9999, qty=50, locate=0x9999, ts=4),  # filtered
            itch("E", ref=r1, qty=2, ts=5),
            itch("U", ref=r2, new_ref=r3, qty=9, price=102, ts=6),
            itch("X", ref=r1, qty=3, ts=7),
            itch("C", ref=r3, qty=4, ts=8),
        ], seq=SEQ0)),
        frame(mold_body([], seq=SEQ0 + 8, count=0)),      # heartbeat
        frame(mold_body([
            itch("A", ref=r4, qty=20, price=103, side=b"S", ts=9),
            itch("D", ref=r4, ts=10),
            itch("D", ref=r3, ts=11),
            itch("D", ref=r1, ts=12),
        ], seq=SEQ0 + 8), padding=b"\x00" * 5),
    ]
    for data in frames:
        result = oracle.process_frame(data)
        assert result.accepted and not result.quarantined, result
        exp_commits += shadow.apply_result(result)
        exp_decisions += decisions_from(result)
        await b.send_frame(data)
        await b.wait_commits(len(exp_commits))
        await b.wait_seq(oracle.framing_state.expected_sequence)
        await b.wait_cycles(5)
        check_sequence("lifecycle commits", exp_commits, b.commits)
        check_sequence("lifecycle decisions", exp_decisions, b.decisions)
        b.check_state(oracle, shadow)
        assert not b.errors
        assert int(dut.recovery_required.value) == 0
        assert int(dut.quarantine.value) == 0
        # Inter-frame idle, matching the proven 1b test pattern: the
        # heartbeat produces no commit/sequence change to wait on, so
        # give the parser time to drain it and return to header capture
        # before the next frame's beats are queued in the ingress FIFO.
        await b.wait_cycles(60)
    # BUY crossing on the first ADD, SELL crossing on the second frame.
    assert len(exp_decisions) == 2, exp_decisions
    assert b.totals() == (0, 0)
    assert int(dut.event_fifo_occupancy.value) == 0
    assert int(dut.book_valid.value) == 1
    assert int(dut.parser_valid.value) == 1
    dut._log.info(f"lifecycle: {len(exp_commits)} commits, "
                  f"{len(exp_decisions)} decisions, totals {b.totals()}, "
                  f"fifo high-water {int(dut.event_fifo_high_water.value)}")


@cocotb.test()
async def test_fatal_frame_prefix_then_recovery_and_rearm(dut):
    """Truncated suffix: prefix commits/decision emit, then recovery and
    one upstream error; no commit after the fatal; rearm reuse works."""
    b = Bench(dut)
    await b.start()
    threshold, budget = 5, 2
    await b.reset(seq=SEQ0, threshold=threshold, budget=budget)
    oracle = ReferenceOracle(make_config(SEQ0, threshold, budget))
    shadow = Shadow()

    # count=3: good A + good E + one byte of the next length field.
    payload = (SESSION + SEQ0.to_bytes(8, "big") + (3).to_bytes(2, "big")
               + len(itch("A")).to_bytes(2, "big")
               + itch("A", ref=0x5151, qty=10, side=b"B", ts=21)
               + len(itch("E")).to_bytes(2, "big")
               + itch("E", ref=0x5151, qty=4, ts=22)
               + b"\x00")
    data = frame(payload)
    result = oracle.process_frame(data)
    assert result.quarantined and result.terminal_error is not None, result
    exp_commits = shadow.apply_result(result)
    exp_decisions = decisions_from(result)
    assert len(exp_commits) == 2 and len(exp_decisions) == 1

    await b.send_frame(data)
    await b.wait_errors(1)
    await b.wait_cycles(10)
    check_sequence("fatal prefix commits", exp_commits, b.commits)
    check_sequence("fatal prefix decisions", exp_decisions, b.decisions)
    assert b.errors == [ERR_UPSTREAM], b.errors
    assert int(dut.parser_recovery_required.value) == 1
    assert int(dut.book_recovery_required.value) == 1
    assert int(dut.recovery_required.value) == 1
    assert int(dut.parser_quarantine.value) == 1
    assert int(dut.quarantine.value) == 1
    assert int(dut.parser_recovery_stage.value) == STAGE_FRAMER
    assert int(dut.book_valid.value) == 0
    assert int(dut.parser_valid.value) == 0
    assert b.totals() == shadow.totals == (6, 0)
    # Structural failure does not advance the Mold sequence.
    assert int(dut.current_expected_sequence.value) == SEQ0
    assert oracle.framing_state.expected_sequence == SEQ0

    # No commit/decision/error after the fatal, and rx refuses new frames.
    await b.wait_cycles(50)
    assert len(b.commits) == 2 and len(b.decisions) == 1
    assert b.errors == [ERR_UPSTREAM]
    dut.rx_data.value = 0; dut.rx_keep.value = 0xFF
    dut.rx_last.value = 0; dut.rx_valid.value = 1
    await b.wait_cycles(5)
    assert int(dut.rx_ready.value) == 0
    dut.rx_valid.value = 0

    # Rearm with a fresh sequence: clean epoch, oracle agrees.
    seq2 = 0x2000
    await b.reset(seq=seq2, threshold=threshold, budget=budget, rearm=True)
    oracle.rearm(make_config(seq2, threshold, budget))
    shadow = Shadow()
    assert int(dut.recovery_required.value) == 0
    assert int(dut.quarantine.value) == 0
    assert b.totals() == (0, 0)
    data = frame(mold_body(
        [itch("A", ref=0x6161, qty=7, side=b"S", ts=31)], seq=seq2))
    result = oracle.process_frame(data)
    assert result.accepted and not result.quarantined, result
    exp_commits = shadow.apply_result(result)
    exp_decisions = decisions_from(result)
    await b.send_frame(data)
    await b.wait_commits(len(exp_commits))
    await b.wait_seq(seq2 + 1)
    await b.wait_cycles(5)
    check_sequence("rearm commits", exp_commits, b.commits)
    check_sequence("rearm decisions", exp_decisions, b.decisions)
    assert exp_decisions == [(SELL, seq2, 31, -7)]
    b.check_state(oracle, shadow)
    assert not b.errors


@cocotb.test()
async def test_decision_backpressure_stall_no_loss(dut):
    """decision_ready held low: decision held stable, budget spent once,
    backpressure reaches the event FIFO and rx_ready; release drains
    every commit exactly once, in order, vs oracle."""
    b = Bench(dut)
    await b.start()
    threshold, budget = 5, 3
    await b.reset(seq=SEQ0, threshold=threshold, budget=budget)
    oracle = ReferenceOracle(make_config(SEQ0, threshold, budget))
    shadow = Shadow()
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.decision_ready.value = 0

    msgs = [itch("A", ref=0x7000 + i, qty=5, price=100 + i, side=b"B",
                 ts=100 + i) for i in range(16)]
    data = frame(mold_body(msgs, seq=SEQ0))
    result = oracle.process_frame(data)
    assert result.accepted and not result.quarantined, result
    exp_commits = shadow.apply_result(result)
    exp_decisions = decisions_from(result)
    assert len(exp_commits) == 16 and len(exp_decisions) == 1

    sender = cocotb.start_soon(b.send_frame(data))
    # 16 ADDs against a stalled decision: commit register + pipeline
    # stages + 8-entry event FIFO fill, then backpressure reaches rx.
    await b.wait_for(
        "decision held, event FIFO full, rx backpressured",
        lambda: int(dut.decision_valid.value) == 1
        and int(dut.event_fifo_occupancy.value) == 8
        and b.rx_ready_low_seen)
    held = (int(dut.decision_action.value),
            int(dut.decision_mold_sequence.value),
            int(dut.decision_itch_timestamp.value),
            signed49(dut.decision_signed_imbalance.value))
    assert held == exp_decisions[0], held
    for _ in range(10):  # held stable; monitor checks commit stall too
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        assert int(dut.decision_valid.value) == 1
        assert (int(dut.decision_action.value),
                int(dut.decision_mold_sequence.value),
                int(dut.decision_itch_timestamp.value),
                signed49(dut.decision_signed_imbalance.value)) == held
    assert int(dut.remaining_budget.value) == budget - 1
    assert int(dut.decision_count.value) == 1
    assert not b.decisions  # not yet handshaken
    assert int(dut.event_fifo_occupancy.value) == 8
    assert int(dut.event_fifo_high_water.value) == 8
    dut._log.info(
        f"backpressure: fifo occupancy "
        f"{int(dut.event_fifo_occupancy.value)}, high-water "
        f"{int(dut.event_fifo_high_water.value)}, commits collected "
        f"{len(b.commits)} while decision stalled")

    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.decision_ready.value = 1
    await sender
    await b.wait_commits(len(exp_commits))
    await b.wait_seq(SEQ0 + 16)
    await b.wait_cycles(10)
    check_sequence("backpressure commits", exp_commits, b.commits)
    check_sequence("backpressure decisions", exp_decisions, b.decisions)
    b.check_state(oracle, shadow)
    assert not b.errors
    assert int(dut.recovery_required.value) == 0
    assert int(dut.event_fifo_occupancy.value) == 0


@cocotb.test()
async def test_seeded_random_frames_against_oracle(dut):
    """Seeded random valid A/F/E/C/X/D/U stream in multi-message frames,
    exact commits/decisions/totals/budget/sequence vs ReferenceOracle.

    The generator tracks live references and per-set occupancy (frozen
    hash, 2 ways) so every operation is valid; same-set groups in the
    pool make hazard stalls and collisions-of-placement frequent.
    """
    b = Bench(dut)
    await b.start()
    threshold, budget = 15, 100
    await b.reset(seq=SEQ0, threshold=threshold, budget=budget)
    oracle = ReferenceOracle(make_config(SEQ0, threshold, budget))
    shadow = Shadow()
    rng = random.Random(0x034034)
    pool = [s + k * 0x40200 for s in (3, 17, 42, 100, 511) for k in range(4)]
    pool += [rng.getrandbits(64) for _ in range(24)]

    live = {}       # ref -> [remaining_qty, side]
    set_count = {}  # set index -> live ways

    def bump(ref, delta):
        idx = order_set_index(ref)
        set_count[idx] = set_count.get(idx, 0) + delta

    specs = []  # (kind, old, new, qty, price, side)
    while len(specs) < 200:
        roll = rng.random()
        fresh = [r for r in pool
                 if r not in live and set_count.get(order_set_index(r), 0) < 2]
        if roll < 0.36 or not live:
            if not fresh:
                ref = rng.choice(list(live))
                specs.append(("D", ref, 0, 0, 0, BUY))
                bump(ref, -1)
                del live[ref]
                continue
            ref = rng.choice(fresh)
            qty, side = rng.randint(1, 30), rng.choice((BUY, SELL))
            specs.append((rng.choice(("A", "F")), 0, ref, qty,
                          rng.randint(1, 10 ** 6), side))
            live[ref] = [qty, side]
            bump(ref, 1)
            continue
        ref = rng.choice(list(live))
        remaining, side = live[ref]
        kind = rng.choice(("E", "C", "X", "D", "U"))
        if kind == "U":
            targets = [ref] + [
                r for r in pool if r not in live and (
                    order_set_index(r) == order_set_index(ref)
                    or set_count.get(order_set_index(r), 0) < 2)]
            target = rng.choice(targets)
            qty = rng.randint(1, 30)
            specs.append(("U", ref, target, qty, rng.randint(1, 10 ** 6), side))
            bump(ref, -1)
            del live[ref]
            live[target] = [qty, side]
            bump(target, 1)
        elif kind == "D":
            specs.append(("D", ref, 0, 0, 0, side))
            bump(ref, -1)
            del live[ref]
        else:
            qty = rng.randint(1, remaining)
            specs.append((kind, ref, 0, qty, 0, side))
            live[ref][0] -= qty
            if live[ref][0] == 0:
                bump(ref, -1)
                del live[ref]

    exp_commits, exp_decisions = [], []
    seq = SEQ0
    for start in range(0, len(specs), 8):
        chunk = specs[start:start + 8]
        msgs = []
        for i, (kind, old, new, qty, price, side) in enumerate(chunk):
            ts = (seq + i) * 7
            if kind in "AF":
                msgs.append(itch(kind, ref=new, qty=qty, price=price,
                                 side=b"B" if side == BUY else b"S", ts=ts))
            elif kind == "U":
                msgs.append(itch("U", ref=old, new_ref=new, qty=qty,
                                 price=price, ts=ts))
            elif kind == "D":
                msgs.append(itch("D", ref=old, ts=ts))
            else:
                msgs.append(itch(kind, ref=old, qty=qty, ts=ts))
        data = frame(mold_body(msgs, seq=seq))
        result = oracle.process_frame(data)
        assert result.accepted and not result.quarantined, result
        exp_commits += shadow.apply_result(result)
        exp_decisions += decisions_from(result)
        seq += len(chunk)
        await b.send_frame(data)
        await b.wait_commits(len(exp_commits))
        await b.wait_seq(oracle.framing_state.expected_sequence)
        await b.wait_cycles(10)  # parser drain -> header capture
        check_sequence("random commits", exp_commits, b.commits)
        check_sequence("random decisions", exp_decisions, b.decisions)
        b.check_state(oracle, shadow)
        assert not b.errors
        assert int(dut.recovery_required.value) == 0
    assert len(exp_commits) == 200
    await b.wait_cycles(10)
    assert int(dut.event_fifo_occupancy.value) == 0
    dut._log.info(
        f"random oracle stream: 200 events, {len(exp_commits)} commits, "
        f"{len(exp_decisions)} decisions, totals {b.totals()}, "
        f"fifo high-water {int(dut.event_fifo_high_water.value)}, "
        f"0 mismatches")


@cocotb.test()
async def test_negative_control_checker_catches_corruption(dut):
    """The scoreboard must reject corrupted, dropped and reordered
    commit/decision expectations; otherwise the oracle tests are vacuous."""
    good_commits = [(SEQ0, 1, 12, 0), (SEQ0 + 1, 2, 12, 5)]
    good_decisions = [(BUY, SEQ0, 1, 12)]
    check_sequence("control-commits", good_commits, list(good_commits))
    check_sequence("control-decisions", good_decisions, list(good_decisions))
    for corrupted in ([(SEQ0, 1, 13, 0), (SEQ0 + 1, 2, 12, 5)],  # aggregate
                      [(SEQ0, 1, 12, 0)],                        # dropped
                      [(SEQ0 + 1, 2, 12, 5), (SEQ0, 1, 12, 0)]):  # reordered
        try:
            check_sequence("control-corrupt", corrupted, good_commits)
        except AssertionError:
            pass
        else:
            raise AssertionError(f"checker accepted corrupted {corrupted}")
    for corrupted in ([(SELL, SEQ0, 1, 12)],        # wrong action
                      [(BUY, SEQ0, 1, 11)],         # wrong imbalance
                      []):                          # dropped decision
        try:
            check_sequence("control-corrupt-decision", corrupted,
                           good_decisions)
        except AssertionError:
            pass
        else:
            raise AssertionError(f"checker accepted corrupted {corrupted}")
