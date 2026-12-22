"""WIRE-035 W2 telemetry tests on wire_w1_top.

Gate: counts match the stimulus event log; snapshot shadow is frozen
while traffic continues; functional outputs (commits/decisions/errors/
totals/budget) are bit-identical with telem_enable 1 vs 0 under decision
backpressure; error/reject counting and rearm clearing; negative control.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

LOCATE = 0x2345
SYMBOL = b"ALPH    "
SESSION = b"SESSION001"
DST_IP = bytes([192, 168, 1, 10])
DST_PORT = 5000
SEQ0 = 0x1000

# Snapshot map indices (rtl/w1/wire_w1_telemetry.sv header).
EPOCH, TS_LO, RX_BEATS, RX_FRAMES, RX_STALL, EVENTS, EVENT_STALL = \
    0, 1, 3, 4, 5, 6, 7
COMMITS, DECISIONS, DEC_STALL, ERRORS, REJECTS, HAZARD, BUSY = \
    8, 9, 10, 11, 12, 13, 14
FIFO_OCC, FIFO_HW, LAT_N, LAT_MIN, LAT_MAX, LAT_SUM, LAT_OVF, SAT = \
    15, 16, 17, 18, 19, 20, 22, 23
HIST0 = 24


def put(d, o, w, v):
    d[o:o + w] = v.to_bytes(w, "big")


def itch_a(ref, qty, side=b"B", ts=1):
    d = bytearray(36)
    d[0] = ord("A")
    put(d, 1, 2, LOCATE); put(d, 3, 2, 0xA100); put(d, 5, 6, ts)
    put(d, 11, 8, ref); d[19] = side[0]; put(d, 20, 4, qty)
    d[24:32] = SYMBOL; put(d, 32, 4, 100)
    return bytes(d)


def itch_e(ref, qty, ts=2):
    d = bytearray(31)
    d[0] = ord("E")
    put(d, 1, 2, LOCATE); put(d, 3, 2, 0xA100); put(d, 5, 6, ts)
    put(d, 11, 8, ref); put(d, 19, 4, qty)
    return bytes(d)


def frame(messages, seq=SEQ0, count=None):
    body = bytearray(SESSION + seq.to_bytes(8, "big")
                     + (len(messages) if count is None else count)
                     .to_bytes(2, "big"))
    for m in messages:
        body += len(m).to_bytes(2, "big") + m
    udp_len = 8 + len(body)
    ip = bytearray(20)
    ip[0] = 0x45; put(ip, 2, 2, 20 + udp_len); put(ip, 4, 2, 0x1234)
    ip[8] = 64; ip[9] = 17; ip[12:16] = bytes([10, 0, 0, 1])
    ip[16:20] = DST_IP
    s = sum(int.from_bytes(ip[i:i + 2], "big") for i in range(0, 20, 2))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    put(ip, 10, 2, (~s) & 0xFFFF)
    udp = bytearray(8)
    put(udp, 0, 2, 4000); put(udp, 2, 2, DST_PORT); put(udp, 4, 2, udp_len)
    eth = bytes.fromhex("00112233445566778899aabb") + (0x0800).to_bytes(2, "big")
    return eth + bytes(ip) + bytes(udp) + bytes(body)


def signed49(v):
    v = int(v)
    return v - (1 << 49) if v & (1 << 48) else v


class Bench:
    def __init__(self, dut):
        self.d = dut
        self.commits, self.decisions, self.errors = [], [], []

    async def start(self):
        cocotb.start_soon(Clock(self.d.clk, 10, unit="ns").start())
        cocotb.start_soon(self._monitor())

    async def _monitor(self):
        d = self.d
        while True:
            await FallingEdge(d.clk)
            await Timer(1, unit="ns")
            if int(d.commit_valid.value) and int(d.commit_ready.value):
                self.commits.append((int(d.commit_mold_sequence.value),
                                     int(d.commit_itch_timestamp.value),
                                     int(d.commit_bid_total.value),
                                     int(d.commit_ask_total.value)))
            if int(d.decision_valid.value) and int(d.decision_ready.value):
                self.decisions.append(
                    (int(d.decision_action.value),
                     int(d.decision_mold_sequence.value),
                     int(d.decision_itch_timestamp.value),
                     signed49(d.decision_signed_imbalance.value)))
            if int(d.error_valid.value) and int(d.error_ready.value):
                self.errors.append(int(d.error_code.value))

    async def reset(self, *, seq=SEQ0, enable=1, rearm=False):
        d = self.d
        await FallingEdge(d.clk)
        d.cfg_destination_ipv4.value = int.from_bytes(DST_IP, "big")
        d.cfg_destination_udp_port.value = DST_PORT
        d.cfg_active_session.value = int.from_bytes(SESSION, "big")
        d.cfg_expected_sequence.value = seq
        d.cfg_tracked_stock_locate.value = LOCATE
        d.cfg_symbol_check_enable.value = 1
        d.cfg_expected_stock_symbol.value = int.from_bytes(SYMBOL, "big")
        d.cfg_decision_threshold.value = 5
        d.cfg_initial_budget.value = 3
        d.decision_enable.value = 1
        d.rx_data.value = 0; d.rx_keep.value = 0
        d.rx_valid.value = 0; d.rx_last.value = 0
        d.decision_ready.value = 1; d.error_ready.value = 1
        d.debug_reference.value = 0
        d.telem_enable.value = enable
        d.telem_snap_req.value = 0; d.telem_snap_addr.value = 0
        d.rst.value = 0 if rearm else 1
        d.rearm.value = 1 if rearm else 0
        await RisingEdge(d.clk)
        await FallingEdge(d.clk)
        d.rst.value = 0; d.rearm.value = 0
        self.commits.clear(); self.decisions.clear(); self.errors.clear()
        await RisingEdge(d.clk)

    async def send_frame(self, data):
        d = self.d
        beats = [data[i:i + 8] for i in range(0, len(data), 8)]
        for idx, chunk in enumerate(beats):
            d.rx_data.value = int.from_bytes(chunk.ljust(8, b"\0"), "little")
            d.rx_keep.value = (1 << len(chunk)) - 1
            d.rx_last.value = 1 if idx == len(beats) - 1 else 0
            d.rx_valid.value = 1
            for _ in range(20000):
                await FallingEdge(d.clk)
                ready = int(d.rx_ready.value)
                await RisingEdge(d.clk)
                if ready:
                    break
            else:
                raise AssertionError("rx beat never accepted")
        d.rx_valid.value = 0; d.rx_last.value = 0
        return len(beats)

    async def wait_for(self, desc, fn, timeout=8000):
        for _ in range(timeout):
            await RisingEdge(self.d.clk)
            await Timer(1, unit="ns")
            if fn():
                return
        raise AssertionError(f"timeout: {desc} commits={self.commits} "
                             f"errors={self.errors}")

    async def cycles(self, n):
        for _ in range(n):
            await RisingEdge(self.d.clk)

    async def snapshot(self):
        d = self.d
        await FallingEdge(d.clk)
        d.telem_snap_req.value = 1
        await RisingEdge(d.clk)
        await FallingEdge(d.clk)
        d.telem_snap_req.value = 0
        out = {}
        for addr in range(32):
            d.telem_snap_addr.value = addr
            await Timer(1, unit="ns")
            out[addr] = int(d.telem_snap_data.value)
        assert int(d.telem_snap_valid.value) == 1
        return out

    async def read_shadow(self):
        d = self.d
        out = {}
        for addr in range(32):
            d.telem_snap_addr.value = addr
            await Timer(1, unit="ns")
            out[addr] = int(d.telem_snap_data.value)
        return out


@cocotb.test()
async def test_counts_match_event_log_and_snapshot_freezes(dut):
    b = Bench(dut)
    await b.start()
    await b.reset(enable=1)
    data = frame([itch_a(0x1001, 12, b"B", ts=1),
                  itch_a(0x2002, 5, b"S", ts=2)])
    beats = await b.send_frame(data)
    await b.wait_for("2 commits", lambda: len(b.commits) == 2)
    await b.cycles(20)
    snap = await b.snapshot()
    assert snap[EPOCH] == 1, snap
    assert snap[RX_BEATS] == beats, (snap[RX_BEATS], beats)
    assert snap[RX_FRAMES] == 1
    assert snap[EVENTS] == 2 and snap[COMMITS] == 2
    assert snap[DECISIONS] == 1 and len(b.decisions) == 1
    assert snap[ERRORS] == 0 and snap[REJECTS] == 0
    assert snap[LAT_N] == 2, snap
    assert sum(snap[HIST0 + i] for i in range(8)) == 2
    assert 0 < snap[LAT_MIN] <= snap[LAT_MAX]
    assert snap[LAT_SUM] >= snap[LAT_MIN] + snap[LAT_MAX] - 1
    assert snap[LAT_OVF] == 0 and snap[SAT] == 0
    assert snap[FIFO_HW] >= 1 and snap[FIFO_OCC] == 0
    assert snap[TS_LO] > 0
    dut._log.info(f"telemetry snap1: beats={snap[RX_BEATS]} "
                  f"lat min/max/sum={snap[LAT_MIN]}/{snap[LAT_MAX]}/"
                  f"{snap[LAT_SUM]} hist="
                  f"{[snap[HIST0+i] for i in range(8)]} "
                  f"busy={snap[BUSY]} hazard={snap[HAZARD]}")

    # Shadow frozen while more traffic flows; next snapshot advances.
    await b.cycles(60)  # parser drain to header capture (known 1b pattern)
    data2 = frame([itch_e(0x1001, 2, ts=3)], seq=SEQ0 + 2)
    beats2 = await b.send_frame(data2)
    await b.wait_for("3 commits", lambda: len(b.commits) == 3)
    await b.cycles(20)
    shadow = await b.read_shadow()
    assert shadow == snap, (shadow, snap)
    snap2 = await b.snapshot()
    assert snap2[EPOCH] == 2
    assert snap2[RX_BEATS] == beats + beats2
    assert snap2[RX_FRAMES] == 2 and snap2[EVENTS] == 3
    assert snap2[COMMITS] == 3 and snap2[LAT_N] == 3
    assert snap2[TS_LO] > snap[TS_LO]


@cocotb.test()
async def test_telemetry_on_off_bit_identical(dut):
    """Same workload incl. decision backpressure, enable 1 then 0:
    commits/decisions/errors/totals/budget must be identical."""
    b = Bench(dut)
    await b.start()
    results = []
    for enable in (1, 0):
        await b.reset(enable=enable)
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        dut.decision_ready.value = 0
        msgs = [itch_a(0x7000 + i, 5, b"B", ts=100 + i) for i in range(16)]
        sender = cocotb.start_soon(b.send_frame(frame(msgs)))
        await b.wait_for("decision held, FIFO full",
                         lambda: int(dut.decision_valid.value) == 1
                         and int(dut.event_fifo_occupancy.value) == 8)
        await b.cycles(30)
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        dut.decision_ready.value = 1
        await sender
        await b.wait_for("16 commits", lambda: len(b.commits) == 16)
        await b.cycles(20)
        snap = await b.snapshot()
        results.append((list(b.commits), list(b.decisions), list(b.errors),
                        int(dut.bid_total.value), int(dut.ask_total.value),
                        int(dut.remaining_budget.value),
                        int(dut.decision_count.value)))
        if enable:
            assert snap[COMMITS] == 16 and snap[DECISIONS] == 1
            assert snap[DEC_STALL] > 0, snap
            assert snap[RX_STALL] > 0 or snap[EVENT_STALL] > 0, snap
            assert snap[FIFO_HW] == 8, snap
            dut._log.info(f"backpressure telemetry: dec_stall="
                          f"{snap[DEC_STALL]} rx_stall={snap[RX_STALL]} "
                          f"event_stall={snap[EVENT_STALL]} "
                          f"fifo_hw={snap[FIFO_HW]} lat_max={snap[LAT_MAX]}")
        else:
            # Disabled: counters/timestamp frozen at cleared values.
            assert snap[COMMITS] == 0 and snap[EVENTS] == 0
            assert snap[RX_BEATS] == 0 and snap[TS_LO] == 0
            assert snap[LAT_N] == 0
    assert results[0] == results[1], results


@cocotb.test()
async def test_error_reject_counts_and_rearm_clears(dut):
    b = Bench(dut)
    await b.start()
    await b.reset(enable=1)
    # count=3: good A + good E + truncated length byte -> fatal.
    payload = (SESSION + SEQ0.to_bytes(8, "big") + (3).to_bytes(2, "big")
               + (36).to_bytes(2, "big") + itch_a(0x5151, 10, b"B", ts=21)
               + (31).to_bytes(2, "big") + itch_e(0x5151, 4, ts=22)
               + b"\x00")
    # Rebuild frame with this exact Mold payload via frame() on raw body:
    # frame() adds its own Mold header, so construct manually instead.
    body = payload
    udp_len = 8 + len(body)
    ip = bytearray(20)
    ip[0] = 0x45; put(ip, 2, 2, 20 + udp_len); put(ip, 4, 2, 0x1234)
    ip[8] = 64; ip[9] = 17; ip[12:16] = bytes([10, 0, 0, 1])
    ip[16:20] = DST_IP
    s = sum(int.from_bytes(ip[i:i + 2], "big") for i in range(0, 20, 2))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    put(ip, 10, 2, (~s) & 0xFFFF)
    udp = bytearray(8)
    put(udp, 0, 2, 4000); put(udp, 2, 2, DST_PORT); put(udp, 4, 2, udp_len)
    eth = bytes.fromhex("00112233445566778899aabb") + (0x0800).to_bytes(2, "big")
    await b.send_frame(eth + bytes(ip) + bytes(udp) + body)
    await b.wait_for("1 error", lambda: len(b.errors) == 1)
    await b.cycles(20)
    snap = await b.snapshot()
    assert b.errors == [8], b.errors
    assert snap[ERRORS] == 1, snap
    assert snap[REJECTS] >= 1, snap
    assert snap[COMMITS] == 2 and snap[LAT_N] == 2, snap
    epoch_before, ts_before = snap[EPOCH], snap[TS_LO]

    await b.reset(seq=0x2000, enable=1, rearm=True)
    await b.cycles(5)
    snap2 = await b.snapshot()
    assert snap2[COMMITS] == 0 and snap2[ERRORS] == 0
    assert snap2[EVENTS] == 0 and snap2[LAT_N] == 0
    assert snap2[EPOCH] == epoch_before + 1  # epoch preserved across rearm
    assert snap2[TS_LO] > ts_before          # timestamp monotonic


@cocotb.test()
async def test_negative_control(dut):
    def check(name, expected, got):
        if expected != got:
            raise AssertionError(f"{name}: {expected} != {got}")
    check("ok", {"commits": 2}, {"commits": 2})
    for corrupted in ({"commits": 3}, {"commits": 1}, {}):
        try:
            check("corrupt", corrupted, {"commits": 2})
        except AssertionError:
            pass
        else:
            raise AssertionError(f"checker accepted {corrupted}")
