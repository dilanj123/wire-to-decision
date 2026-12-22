"""W1 milestone 1c: pipelined book + risk-budget decision vs Python oracle.

The DUT is wire_w1_book_decision_top (pipelined book feeding the unchanged
decision engine). Events are driven back-to-back on the normalised event
interface; commits, decisions and errors are collected by monitors that
also check payload stability under backpressure. P / other-locate messages
produce no normalised event upstream (proven in tb/w1_parser), so they
cannot reach this interface; F-source ADD is covered here.
"""

import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "model" / "python"))
from wire_to_decision.book import BookErrorCode, OrderBook  # noqa: E402
from wire_to_decision.decision import DecisionModel  # noqa: E402
from wire_to_decision.hash import order_set_index  # noqa: E402
from wire_to_decision.types import (  # noqa: E402
    FieldValidity,
    ModelConfig,
    MutationKind,
    NormalizedEvent,
    Side,
    SourceMessageType,
)

BUY, SELL = 0, 1
ADD, EXEC, EXEC_PRICE, CANCEL, DELETE, REPLACE = range(6)
SRC = {ADD: ord("A"), EXEC: ord("E"), EXEC_PRICE: ord("C"),
       CANCEL: ord("X"), DELETE: ord("D"), REPLACE: ord("U")}
ERR = {"contract": 0, "duplicate": 1, "capacity": 2, "unknown": 3,
       "execute": 4, "cancel": 5, "conflict": 6, "aggregate": 7,
       "upstream": 8}
LOCATE = 0x2345


def ev(kind, *, old=0, new=0, qty=0, price=0, side=BUY, seq=0, ts=0,
       source=None):
    valid = {
        ADD: (0, 1, 1, 1, 1), EXEC: (1, 0, 1, 0, 0),
        EXEC_PRICE: (1, 0, 1, 0, 0), CANCEL: (1, 0, 1, 0, 0),
        DELETE: (1, 0, 0, 0, 0), REPLACE: (1, 1, 1, 1, 0),
    }[kind]
    return dict(kind=kind, source=SRC[kind] if source is None else source,
                seq=seq, ts=ts, old=old, new=new, qty=qty, price=price,
                side=side, valid=valid)


def check_sequence(name, expected, got):
    """Scoreboard comparison; the negative control corrupts `expected`."""
    if list(expected) != list(got):
        raise AssertionError(
            f"{name} mismatch:\n  expected {list(expected)}\n  got      {list(got)}")


def signed49(value):
    value = int(value)
    return value - (1 << 49) if value & (1 << 48) else value


class Bench:
    def __init__(self, dut):
        self.d = dut
        self.commits = []    # (seq, ts, bid, ask)
        self.decisions = []  # (action, seq, ts, imbalance)
        self.errors = []     # code
        self.hazard_stall_cycles = 0
        self.cycle = 0
        self._prev_stalled = {}
        self._monitor_on = False

    async def start(self):
        cocotb.start_soon(Clock(self.d.clk, 10, unit="ns").start())
        cocotb.start_soon(self._monitor())
        self._monitor_on = True

    async def _monitor(self):
        d = self.d
        while True:
            await FallingEdge(d.clk)
            await Timer(1, unit="ns")
            self.cycle += 1
            if int(d.hazard_stall.value):
                self.hazard_stall_cycles += 1
            channels = {
                "commit": (int(d.commit_valid.value), int(d.commit_ready.value),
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

    async def reset(self, *, threshold=10, budget=2, enable=1, rearm=False):
        d = self.d
        await FallingEdge(d.clk)
        d.cfg_decision_threshold.value = threshold
        d.cfg_initial_budget.value = budget
        d.decision_enable.value = enable
        d.upstream_recovery_required.value = 0
        d.event_valid.value = 0
        d.decision_ready.value = 1
        d.error_ready.value = 1
        d.debug_reference.value = 0
        for name in ("event_kind", "source_type", "mold_sequence",
                     "itch_timestamp", "stock_locate", "old_order_reference",
                     "new_order_reference", "quantity", "price", "side",
                     "old_reference_valid", "new_reference_valid",
                     "quantity_valid", "price_valid", "side_valid"):
            getattr(d, name).value = 0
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
        self.hazard_stall_cycles = 0

    def _drive(self, e):
        d = self.d
        pins = {"event_kind": e["kind"], "source_type": e["source"],
                "mold_sequence": e["seq"], "itch_timestamp": e["ts"],
                "stock_locate": LOCATE,
                "old_order_reference": e["old"],
                "new_order_reference": e["new"],
                "quantity": e["qty"], "price": e["price"], "side": e["side"],
                "old_reference_valid": e["valid"][0],
                "new_reference_valid": e["valid"][1],
                "quantity_valid": e["valid"][2],
                "price_valid": e["valid"][3],
                "side_valid": e["valid"][4]}
        for name, value in pins.items():
            getattr(d, name).value = value
        d.event_valid.value = 1

    async def send_stream(self, events, *, max_wait_per_event=200):
        """Drive events back-to-back, holding each until accepted.

        Returns (accepted_count, accept_cycle_offsets). Stops early (and
        deasserts valid) if an event is not accepted within the bound,
        e.g. a younger event behind a quarantining error.
        """
        d = self.d
        offsets = []
        start_cycle = self.cycle
        for e in events:
            await FallingEdge(d.clk)
            self._drive(e)
            accepted = False
            for _ in range(max_wait_per_event):
                await Timer(1, unit="ns")
                ready = int(d.event_ready.value)
                await RisingEdge(d.clk)
                if ready:
                    offsets.append(self.cycle - start_cycle)
                    accepted = True
                    break
                await FallingEdge(d.clk)
            if not accepted:
                await FallingEdge(d.clk)
                d.event_valid.value = 0
                return len(offsets), offsets
        await FallingEdge(d.clk)
        d.event_valid.value = 0
        return len(offsets), offsets

    async def wait_drain(self, *, timeout=4000):
        d = self.d
        for _ in range(timeout):
            await RisingEdge(d.clk)
            await Timer(1, unit="ns")
            if (not int(d.pipeline_busy.value)
                    and not int(d.commit_valid.value)
                    and not int(d.decision_valid.value)):
                # Let the monitor record the final handshakes.
                await FallingEdge(d.clk)
                await Timer(2, unit="ns")
                await RisingEdge(d.clk)
                await Timer(1, unit="ns")
                return
        raise AssertionError("pipeline did not drain")

    async def wait_error(self, *, timeout=4000):
        for _ in range(timeout):
            await RisingEdge(self.d.clk)
            await Timer(1, unit="ns")
            if self.errors:
                return self.errors[-1]
        raise AssertionError("no error emitted")

    async def query(self, ref):
        d = self.d
        assert not int(d.pipeline_busy.value), "query while pipeline busy"
        await FallingEdge(d.clk)
        d.debug_reference.value = ref
        await RisingEdge(d.clk)
        await Timer(1, unit="ns")
        if not int(d.debug_found.value):
            return None
        return (int(d.debug_price.value),
                int(d.debug_remaining_quantity.value),
                int(d.debug_side.value), int(d.debug_way.value))

    def totals(self):
        return int(self.d.bid_total.value), int(self.d.ask_total.value)


@cocotb.test()
async def test_lifecycle_all_kinds_and_risk_budget(dut):
    """A/F/E/C/X/D/U (same-set, cross-set, self replace) + budget spend."""
    b = Bench(dut)
    await b.start()
    await b.reset(threshold=10, budget=1)
    r1, r2, r3 = 0x1001, 0x2002, 0x3003
    assert len({order_set_index(r) for r in (r1, r2, r3)}) == 3
    r1b = r1 + 0x40200  # same set as r1, distinct reference
    assert order_set_index(r1b) == order_set_index(r1)
    events = [
        ev(ADD, new=r1, qty=6, price=100, side=BUY, seq=1, ts=11),
        ev(ADD, new=r2, qty=4, price=101, side=BUY, seq=2, ts=12,
           source=ord("F")),                      # bid 10: BUY crossing
        ev(ADD, new=r3, qty=3, price=102, side=SELL, seq=3, ts=13),
        ev(EXEC_PRICE, old=r1, qty=2, price=0xDEAD, seq=4, ts=14),  # C: price kept
        ev(EXEC, old=r1, qty=1, seq=5, ts=15),
        ev(CANCEL, old=r2, qty=4, seq=6, ts=16),  # removes r2
        ev(REPLACE, old=r1, new=r1b, qty=9, price=105, seq=7, ts=17),  # same-set
        ev(REPLACE, old=r3, new=r3, qty=8, price=106, seq=8, ts=18),   # self
        ev(REPLACE, old=r1b, new=0x7777, qty=2, price=107, seq=9, ts=19),  # cross
        ev(DELETE, old=0x7777, seq=10, ts=20),
        ev(DELETE, old=r3, seq=11, ts=21),
    ]
    accepted, _ = await b.send_stream(events)
    assert accepted == len(events)
    await b.wait_drain()
    check_sequence("commits", [
        (1, 11, 6, 0), (2, 12, 10, 0), (3, 13, 10, 3), (4, 14, 8, 3),
        (5, 15, 7, 3), (6, 16, 3, 3), (7, 17, 9, 3), (8, 18, 9, 8),
        (9, 19, 2, 8), (10, 20, 0, 8), (11, 21, 0, 0)], b.commits)
    # Budget 1: only the first crossing decides, later crossings spend none.
    check_sequence("decisions", [(BUY, 2, 12, 10)], b.decisions)
    assert int(dut.remaining_budget.value) == 0
    assert int(dut.decision_count.value) == 1
    assert signed49(dut.previous_imbalance.value) == 0
    assert b.totals() == (0, 0) and not b.errors
    assert int(dut.book_valid.value) == 1
    assert int(dut.last_accepted_stock_locate.value) == LOCATE
    for ref in (r1, r2, r3, r1b, 0x7777):
        assert await b.query(ref) is None


@cocotb.test()
async def test_same_reference_back_to_back_and_throughput(dut):
    """RAW hazard stalls preserve order; independent sets accept 1/cycle."""
    b = Bench(dut)
    await b.start()
    await b.reset(threshold=10**9, budget=0)
    ref = 0xABCDEF
    ref2 = 0x123456  # cross-set replace target
    assert order_set_index(ref) != order_set_index(ref2)
    events = [
        ev(ADD, new=ref, qty=20, price=50, side=SELL, seq=1, ts=1),
        ev(EXEC, old=ref, qty=5, seq=2, ts=2),
        ev(CANCEL, old=ref, qty=5, seq=3, ts=3),
        ev(REPLACE, old=ref, new=ref2, qty=7, price=51, seq=4, ts=4),
        ev(EXEC, old=ref2, qty=7, seq=5, ts=5),
    ]
    accepted, offsets = await b.send_stream(events)
    assert accepted == 5
    await b.wait_drain()
    check_sequence("same-ref commits",
                   [(1, 1, 0, 20), (2, 2, 0, 15), (3, 3, 0, 10),
                    (4, 4, 0, 7), (5, 5, 0, 0)], b.commits)
    assert b.hazard_stall_cycles > 0, "expected same-set hazard stalls"
    same_ref_span = offsets[-1] - offsets[0]
    dut._log.info(f"same-reference accept span {same_ref_span} cycles, "
                  f"hazard stall cycles {b.hazard_stall_cycles}")

    await b.reset(threshold=10**9, budget=0, rearm=True)
    indep = [ev(ADD, new=s, qty=1, price=s, side=BUY, seq=100 + s, ts=s)
             for s in range(32)]  # refs 0..31 hash to distinct sets
    assert len({order_set_index(s) for s in range(32)}) == 32
    accepted, offsets = await b.send_stream(indep)
    assert accepted == 32
    await b.wait_drain()
    assert len(b.commits) == 32 and b.totals() == (32, 0)
    indep_span = offsets[-1] - offsets[0]
    dut._log.info(f"independent-set accept span {indep_span} cycles "
                  f"for 32 events, hazard stalls {b.hazard_stall_cycles}")
    assert indep_span == 31, f"expected 1 accept/cycle, span {indep_span}"
    assert b.hazard_stall_cycles == 0


@cocotb.test()
async def test_collisions_capacity_and_replace_atomicity(dut):
    """Collision/full reporting; every failure leaves state untouched."""
    b = Bench(dut)
    await b.start()

    # Hash collision: third distinct reference into a full set -> capacity,
    # no eviction, occupants and totals unchanged.
    await b.reset(threshold=10**9, budget=0)
    refs = (1, 0x200, 0x40000)
    assert tuple(order_set_index(r) for r in refs) == (1, 1, 1)
    await b.send_stream([
        ev(ADD, new=refs[0], qty=10, price=100, side=BUY, seq=1, ts=1),
        ev(ADD, new=refs[1], qty=11, price=101, side=BUY, seq=2, ts=2),
        ev(ADD, new=refs[2], qty=1, price=1, side=BUY, seq=3, ts=3)])
    assert await b.wait_error() == ERR["capacity"]
    await b.wait_drain()
    assert len(b.commits) == 2 and b.totals() == (21, 0)
    assert await b.query(refs[0]) == (100, 10, BUY, 0)
    assert await b.query(refs[1]) == (101, 11, BUY, 1)
    assert await b.query(refs[2]) is None
    assert int(dut.book_valid.value) == 0
    assert int(dut.recovery_required.value) == 1
    assert int(dut.event_ready.value) == 0

    # Cross-set REPLACE into a full destination set fails atomically:
    # old order, destination occupants and totals all unchanged.
    await b.reset(threshold=10**9, budget=0, rearm=True)
    dest = (5, 5 + 0x40200)
    assert order_set_index(dest[0]) == order_set_index(dest[1]) == 5
    mover = 0x9999
    assert order_set_index(mover) != 5
    new_ref = 5 + 2 * 0x40200  # also set 5, distinct
    assert order_set_index(new_ref) == 5
    await b.send_stream([
        ev(ADD, new=dest[0], qty=3, price=30, side=BUY, seq=1, ts=1),
        ev(ADD, new=dest[1], qty=4, price=31, side=SELL, seq=2, ts=2),
        ev(ADD, new=mover, qty=6, price=32, side=BUY, seq=3, ts=3),
        ev(REPLACE, old=mover, new=new_ref, qty=9, price=33, seq=4, ts=4)])
    assert await b.wait_error() == ERR["capacity"]
    await b.wait_drain()
    assert len(b.commits) == 3 and b.totals() == (9, 4)
    assert (await b.query(mover))[:3] == (32, 6, BUY)
    assert (await b.query(dest[0]))[:3] == (30, 3, BUY)
    assert (await b.query(dest[1]))[:3] == (31, 4, SELL)
    assert await b.query(new_ref) is None

    # Same-set REPLACE in a full set succeeds (old way is reused).
    await b.reset(threshold=10**9, budget=0, rearm=True)
    await b.send_stream([
        ev(ADD, new=refs[0], qty=10, price=100, side=BUY, seq=1, ts=1),
        ev(ADD, new=refs[1], qty=11, price=101, side=SELL, seq=2, ts=2),
        ev(REPLACE, old=refs[0], new=refs[2], qty=12, price=102, seq=3, ts=3)])
    await b.wait_drain()
    assert not b.errors and b.totals() == (12, 11)
    assert await b.query(refs[0]) is None
    assert (await b.query(refs[2]))[:3] == (102, 12, BUY)

    # Remaining error codes, each fail-closed with state unchanged.
    cases = [
        ("duplicate", [ev(ADD, new=7, qty=5, price=1, seq=1, ts=1)],
         ev(ADD, new=7, qty=1, price=2, seq=2, ts=2), (5, 0)),
        ("conflict",
         [ev(ADD, new=7, qty=5, price=1, seq=1, ts=1),
          ev(ADD, new=8, qty=6, price=1, side=SELL, seq=2, ts=2)],
         ev(REPLACE, old=7, new=8, qty=9, price=3, seq=3, ts=3), (5, 6)),
        ("unknown", [], ev(EXEC, old=7, qty=1, seq=1, ts=1), (0, 0)),
        ("execute", [ev(ADD, new=7, qty=5, price=1, seq=1, ts=1)],
         ev(EXEC, old=7, qty=6, seq=2, ts=2), (5, 0)),
        ("cancel", [ev(ADD, new=7, qty=5, price=1, seq=1, ts=1)],
         ev(CANCEL, old=7, qty=6, seq=2, ts=2), (5, 0)),
        ("contract", [], ev(ADD, new=7, qty=0, price=1, seq=1, ts=1), (0, 0)),
    ]
    for name, prefix, bad, totals in cases:
        await b.reset(threshold=10**9, budget=0, rearm=True)
        await b.send_stream(prefix + [bad])
        code = await b.wait_error()
        assert code == ERR[name], (name, code)
        await b.wait_drain()
        assert len(b.commits) == len(prefix), name
        assert b.totals() == totals, name
        assert int(dut.book_valid.value) == 0, name

    # Younger event behind an error is squashed: no commit, no mutation.
    await b.reset(threshold=10**9, budget=0, rearm=True)
    accepted, _ = await b.send_stream([
        ev(ADD, new=7, qty=5, price=1, seq=1, ts=1),
        ev(ADD, new=7, qty=1, price=2, seq=2, ts=2),   # duplicate -> error
        ev(ADD, new=9, qty=3, price=1, seq=3, ts=3)],  # younger, squashed
        max_wait_per_event=30)
    assert await b.wait_error() == ERR["duplicate"]
    await b.wait_drain()
    assert len(b.commits) == 1 and b.totals() == (5, 0)
    assert await b.query(9) is None
    dut._log.info(f"squash case: {accepted}/3 events accepted at interface, "
                  f"1 commit, younger mutation suppressed")


@cocotb.test()
async def test_full_store_1024(dut):
    """Fill all 512x2 ways back-to-back; one more ADD reports capacity."""
    b = Bench(dut)
    await b.start()
    await b.reset(threshold=10**9, budget=0)
    events = []
    seq = 0
    for s in range(512):
        for ref in (s, s + 0x40200):
            assert order_set_index(ref) == s
            seq += 1
            events.append(ev(ADD, new=ref, qty=2, price=s, side=BUY,
                             seq=seq, ts=seq))
    accepted, offsets = await b.send_stream(events)
    assert accepted == 1024
    await b.wait_drain(timeout=8000)
    assert len(b.commits) == 1024 and not b.errors
    assert b.totals() == (2048, 0)
    assert b.commits[-1] == (1024, 1024, 2048, 0)
    dut._log.info(f"full store: 1024 accepts, span "
                  f"{offsets[-1] - offsets[0]} cycles, hazard stalls "
                  f"{b.hazard_stall_cycles} (same-set pairs)")
    assert (await b.query(511))[:3] == (511, 2, BUY)
    assert (await b.query(511 + 0x40200))[:3] == (511, 2, BUY)
    # Store full: a further distinct reference collides in its set.
    await b.send_stream([ev(ADD, new=2 * 0x40200, qty=1, price=1, seq=2000, ts=1)])
    assert order_set_index(2 * 0x40200) == 0
    assert await b.wait_error() == ERR["capacity"]
    await b.wait_drain()
    assert b.totals() == (2048, 0) and len(b.commits) == 1024


@cocotb.test()
async def test_backpressure_stall_stability(dut):
    """Stalled decision backpressures the pipeline; nothing lost/reordered.

    Monitor asserts commit/decision/error payload stability under stall
    throughout every test; here the stall is forced and held.
    """
    b = Bench(dut)
    await b.start()
    await b.reset(threshold=5, budget=3)
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.decision_ready.value = 0
    events = [ev(ADD, new=100 + i, qty=5, price=1, side=BUY,
                 seq=i + 1, ts=i + 1) for i in range(8)]
    sender = cocotb.start_soon(b.send_stream(events, max_wait_per_event=500))
    # Wait for the decision to be created and held, pipeline to fill.
    for _ in range(200):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        if int(dut.decision_valid.value) and not int(dut.event_ready.value):
            break
    else:
        raise AssertionError("pipeline never backpressured")
    held = (int(dut.decision_action.value),
            int(dut.decision_mold_sequence.value),
            signed49(dut.decision_signed_imbalance.value))
    assert held == (BUY, 1, 5), held
    for _ in range(10):  # held stable, budget already spent exactly once
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        assert int(dut.decision_valid.value) == 1
        assert (int(dut.decision_action.value),
                int(dut.decision_mold_sequence.value),
                signed49(dut.decision_signed_imbalance.value)) == held
    assert int(dut.remaining_budget.value) == 2
    assert int(dut.decision_count.value) == 1
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.decision_ready.value = 1
    accepted, _ = await sender
    assert accepted == 8
    await b.wait_drain()
    check_sequence("stall commits",
                   [(i + 1, i + 1, 5 * (i + 1), 0) for i in range(8)],
                   b.commits)
    check_sequence("stall decisions", [(BUY, 1, 1, 5)], b.decisions)
    assert not b.errors

    # Error channel held stable under error_ready stall.
    await b.reset(threshold=10**9, budget=0, rearm=True)
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.error_ready.value = 0
    await b.send_stream([ev(EXEC, old=42, qty=1, seq=1, ts=1)])
    for _ in range(100):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        if int(dut.error_valid.value):
            break
    assert int(dut.error_code.value) == ERR["unknown"]
    for _ in range(8):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        assert int(dut.error_valid.value) == 1
        assert int(dut.error_code.value) == ERR["unknown"]
    assert not b.errors  # not yet handshaken
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.error_ready.value = 1
    assert await b.wait_error() == ERR["unknown"]


@cocotb.test()
async def test_upstream_drain_and_reset_while_busy(dut):
    b = Bench(dut)
    await b.start()
    # Upstream fatal while prefix events are in flight: prefix commits in
    # order, then exactly one upstream error; further events refused.
    await b.reset(threshold=10**9, budget=0)
    events = [ev(ADD, new=200 + i, qty=1, price=1, side=BUY,
                 seq=i + 1, ts=i + 1) for i in range(6)]
    accepted, _ = await b.send_stream(events)
    assert accepted == 6
    await FallingEdge(dut.clk)
    dut.upstream_recovery_required.value = 1
    assert await b.wait_error() == ERR["upstream"]
    await b.wait_drain()
    check_sequence("upstream prefix commits",
                   [(i + 1, i + 1, i + 1, 0) for i in range(6)], b.commits)
    assert b.errors == [ERR["upstream"]]
    assert b.totals() == (6, 0)
    assert int(dut.book_valid.value) == 0
    assert int(dut.event_ready.value) == 0
    # Rearm recovers into a clean epoch.
    await b.reset(threshold=10**9, budget=0, rearm=True)
    assert b.totals() == (0, 0) and int(dut.book_valid.value) == 1
    await b.send_stream([ev(ADD, new=200, qty=2, price=1, seq=1, ts=1)])
    await b.wait_drain()
    assert b.totals() == (2, 0) and not b.errors

    # Reset while busy (stalled decision + in-flight events): epoch flush,
    # no stale commit/decision afterwards, store empty, reuse works.
    await b.reset(threshold=5, budget=3, rearm=True)
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    dut.decision_ready.value = 0
    sender = cocotb.start_soon(b.send_stream(
        [ev(ADD, new=300 + i, qty=5, price=1, side=BUY, seq=i + 1, ts=i + 1)
         for i in range(8)], max_wait_per_event=60))
    for _ in range(200):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        if int(dut.decision_valid.value) and int(dut.pipeline_busy.value):
            break
    else:
        raise AssertionError("never busy with stalled decision")
    await b.reset(threshold=5, budget=3)  # rst while busy
    sender.cancel()
    await b.wait_drain()
    assert not b.commits and not b.decisions and not b.errors
    assert b.totals() == (0, 0)
    assert int(dut.book_valid.value) == 1
    assert int(dut.remaining_budget.value) == 3
    assert await b.query(300) is None
    await b.send_stream([ev(ADD, new=300, qty=5, price=9, side=SELL,
                            seq=1, ts=1)])
    await b.wait_drain()
    assert b.totals() == (0, 5)
    check_sequence("post-reset decisions", [(SELL, 1, 1, -5)], b.decisions)


KIND_MAP = {ADD: MutationKind.ADD, EXEC: MutationKind.EXECUTE,
            EXEC_PRICE: MutationKind.EXECUTE_WITH_PRICE,
            CANCEL: MutationKind.CANCEL, DELETE: MutationKind.DELETE,
            REPLACE: MutationKind.REPLACE}
SOURCE_MAP = {ord("A"): SourceMessageType.ADD_NO_MPID,
              ord("F"): SourceMessageType.ADD_MPID,
              ord("E"): SourceMessageType.EXECUTE,
              ord("C"): SourceMessageType.EXECUTE_WITH_PRICE,
              ord("X"): SourceMessageType.CANCEL,
              ord("D"): SourceMessageType.DELETE,
              ord("U"): SourceMessageType.REPLACE}
RTL_ERROR = {BookErrorCode.DUPLICATE_REFERENCE: ERR["duplicate"],
             BookErrorCode.COLLISION_CAPACITY: ERR["capacity"],
             BookErrorCode.UNKNOWN_REFERENCE: ERR["unknown"],
             BookErrorCode.OVER_EXECUTE: ERR["execute"],
             BookErrorCode.OVER_CANCEL: ERR["cancel"],
             BookErrorCode.NEW_REFERENCE_CONFLICT: ERR["conflict"],
             BookErrorCode.AGGREGATE_RANGE: ERR["aggregate"]}


def oracle_event(e):
    kind = e["kind"]
    return NormalizedEvent(
        kind=KIND_MAP[kind], source_type=SOURCE_MAP[e["source"]],
        mold_sequence=e["seq"], itch_timestamp=e["ts"], stock_locate=LOCATE,
        field_valid=FieldValidity(*[bool(v) for v in e["valid"]]),
        old_order_reference=e["old"] if kind != ADD else None,
        new_order_reference=e["new"] if kind in (ADD, REPLACE) else None,
        quantity=e["qty"] if kind != DELETE else None,
        price=e["price"] if kind in (ADD, REPLACE) else None,
        side=(Side.BUY if e["side"] == BUY else Side.SELL)
        if kind == ADD else None)


@cocotb.test()
async def test_random_stream_against_python_oracle(dut):
    """Seeded random epochs vs OrderBook+DecisionModel, exact per event.

    Mostly-valid operations against live references (small reference pool,
    so same-set/same-reference hazards and collisions are frequent), with
    occasional invalid operations that end the epoch in a checked error,
    after which both sides rearm. Commits (seq/ts/aggregates), decisions,
    budget, decision count and previous imbalance must match exactly.
    """
    b = Bench(dut)
    await b.start()
    rng = random.Random(0xC0FFEE)
    threshold, budget = 25, 6
    total_events = total_commits = total_decisions = total_errors = 0
    epochs = 0
    # Reference pool: structured same-set groups plus wide random refs.
    pool = [s + k * 0x40200 for s in (3, 17, 42, 100, 511) for k in range(4)]
    pool += [rng.getrandbits(64) for _ in range(24)]

    for epoch in range(40):
        epochs += 1
        await b.reset(threshold=threshold, budget=budget, rearm=epoch > 0)
        book = OrderBook()
        decision = DecisionModel(ModelConfig(
            0, 9000, LOCATE, False, None, b"SESSION123", 1,
            threshold, budget, True))
        expected_commits, expected_decisions = [], []
        events, epoch_error = [], None
        seq = epoch * 1000
        for _ in range(120):
            seq += 1
            live = [r for r in pool if book.lookup(r) is not None]
            roll = rng.random()
            if roll < 0.34 or not live:
                fresh = [r for r in pool if r not in live]
                ref = rng.choice(fresh) if fresh and rng.random() < 0.85 \
                    else rng.choice(pool)
                e = ev(ADD, new=ref, qty=rng.randint(1, 30),
                       price=rng.randint(1, 10**6),
                       side=rng.choice((BUY, SELL)), seq=seq, ts=seq * 7,
                       source=rng.choice((ord("A"), ord("F"))))
            elif roll < 0.94:
                ref = rng.choice(live)
                remaining = book.lookup(ref).remaining_quantity
                kind = rng.choice((EXEC, EXEC_PRICE, CANCEL, DELETE, REPLACE))
                if kind == REPLACE:
                    fresh = [r for r in pool if r not in live]
                    target = rng.choice(fresh + [ref]) if fresh \
                        and rng.random() < 0.85 else rng.choice(pool)
                    e = ev(REPLACE, old=ref, new=target,
                           qty=rng.randint(1, 30),
                           price=rng.randint(1, 10**6), seq=seq, ts=seq * 7)
                elif kind == DELETE:
                    e = ev(DELETE, old=ref, seq=seq, ts=seq * 7)
                else:
                    e = ev(kind, old=ref,
                           qty=rng.randint(1, remaining), seq=seq, ts=seq * 7)
            else:  # deliberately invalid: ends the epoch if it errors
                ref = rng.choice(pool)
                kind = rng.choice((EXEC, CANCEL, DELETE, REPLACE))
                if kind == REPLACE:
                    e = ev(REPLACE, old=ref, new=rng.choice(pool),
                           qty=rng.randint(1, 30), price=1, seq=seq, ts=seq * 7)
                elif kind == DELETE:
                    e = ev(DELETE, old=ref, seq=seq, ts=seq * 7)
                else:
                    e = ev(kind, old=ref, qty=rng.randint(31, 60),
                           seq=seq, ts=seq * 7)
            result = decision.apply_and_evaluate(book, oracle_event(e))
            events.append(e)
            total_events += 1
            if not result.book_result.applied:
                epoch_error = RTL_ERROR[result.book_result.error]
                break
            expected_commits.append(
                (e["seq"], e["ts"], book.bid_total, book.ask_total))
            if result.decision_event is not None:
                d = result.decision_event
                expected_decisions.append(
                    (BUY if d.action.value == "BUY" else SELL,
                     d.trigger_mold_sequence, d.itch_timestamp,
                     d.signed_imbalance))
        accepted, _ = await b.send_stream(events)
        assert accepted == len(events), (epoch, accepted, len(events))
        if epoch_error is not None:
            assert await b.wait_error() == epoch_error, epoch
            total_errors += 1
        await b.wait_drain()
        check_sequence(f"epoch {epoch} commits", expected_commits, b.commits)
        check_sequence(f"epoch {epoch} decisions",
                       expected_decisions, b.decisions)
        assert b.totals() == (book.bid_total, book.ask_total), epoch
        assert int(dut.remaining_budget.value) == decision.current_budget
        assert int(dut.decision_count.value) == decision.decision_count
        assert signed49(dut.previous_imbalance.value) == \
            decision.previous_imbalance
        # Spot-check live order state through the debug port.
        for ref in pool:
            entry = book.lookup(ref)
            got = await b.query(ref)
            if entry is None:
                assert got is None, (epoch, ref, got)
            else:
                assert got[:3] == (entry.price, entry.remaining_quantity,
                                   BUY if entry.side is Side.BUY else SELL), \
                    (epoch, ref, got, entry)
        total_commits += len(expected_commits)
        total_decisions += len(expected_decisions)
    dut._log.info(
        f"random oracle stream: {epochs} epochs, {total_events} events, "
        f"{total_commits} commits, {total_decisions} decisions, "
        f"{total_errors} error-terminated epochs, 0 mismatches")
    assert total_events >= 800 and total_errors >= 3


@cocotb.test()
async def test_negative_control_checker_catches_corruption(dut):
    """The scoreboard must reject a corrupted or dropped expectation."""
    good = [(1, 11, 6, 0), (2, 12, 10, 0)]
    check_sequence("control-good", good, list(good))
    for corrupted in ([(1, 11, 6, 0), (2, 12, 11, 0)],   # wrong aggregate
                      [(1, 11, 6, 0)],                    # dropped commit
                      [(2, 12, 10, 0), (1, 11, 6, 0)]):   # reordered
        try:
            check_sequence("control-corrupt", corrupted, good)
        except AssertionError:
            pass
        else:
            raise AssertionError(f"checker accepted corrupted {corrupted}")
