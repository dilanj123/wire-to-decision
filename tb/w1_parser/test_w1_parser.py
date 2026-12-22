"""WIRE-032 milestone 1b tests: wide outer parser + event FIFO + wide decoder.

Directed coverage: valid multi-message frame end-to-end (A/P/other-locate/E/D/U
mix, rotating Mold block lane offsets), heartbeat + second frame, backpressure
(FIFO fill, rx_ready drop, stall stability, no loss/reorder), outer filter vs
fatal (wrong destination filter then reuse; bad IPv4 checksum fatal), truncated
frame with prefix event delivered ahead of the fatal token while stalled
(spec 7.3 ordering), bad Mold block length, Mold sequence mismatch, illegal
keep, reset/rearm recovery, and a negative control proving the event checker
catches a corrupted expected event.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge

LOCATE = 0x2345
SYMBOL = b"ALPH    "
SESSION = b"SESSION001"
DST_IP = bytes([192, 168, 1, 10])
DST_PORT = 5000
SEQ0 = 0x1000

EV_FIELDS = ("event_kind", "source_type", "mold_sequence", "itch_timestamp",
             "stock_locate", "old_order_reference", "new_order_reference",
             "quantity", "price", "side", "old_reference_valid",
             "new_reference_valid", "quantity_valid", "price_valid",
             "side_valid")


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
        if isinstance(m, tuple):      # (declared_len, raw_bytes)
            body += m[0].to_bytes(2, "big") + m[1]
        else:
            body += len(m).to_bytes(2, "big") + m
    return bytes(body)


def frame(mold_payload, dst_ip=DST_IP, dst_port=DST_PORT, ethertype=0x0800,
          bad_checksum=False, udp_len_delta=0, padding=b""):
    udp_len = 8 + len(mold_payload) + udp_len_delta
    ip_total = 20 + 8 + len(mold_payload)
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
    cksum = (~s) & 0xFFFF
    if bad_checksum:
        cksum ^= 0x0001
    put(ip, 10, 2, cksum)
    udp = bytearray(8)
    put(udp, 0, 2, 4000)
    put(udp, 2, 2, dst_port)
    put(udp, 4, 2, udp_len)
    eth = bytes.fromhex("00112233445566778899aabb") + ethertype.to_bytes(2, "big")
    return eth + bytes(ip) + bytes(udp) + mold_payload + padding


def expected_event(kind, seq, ref=0x1122334455667788,
                   new_ref=0x8877665544332211, qty=10, price=100, side=0):
    ek = {"A": 0, "F": 0, "E": 1, "C": 2, "X": 3, "D": 4, "U": 5}[kind]
    old = ref if kind in "ECXDU" else 0
    new = ref if kind in "AF" else (new_ref if kind == "U" else 0)
    return (ek, ord(kind), seq, 0x010203040500, LOCATE, old, new,
            qty if kind in "AFECXU" else 0,
            price if kind in "AFU" else 0,
            side if kind in "AF" else 0,
            int(kind in "ECXDU"), int(kind in "AFU"),
            int(kind in "AFECXU"), int(kind in "AFU"), int(kind in "AF"))


def check_events(expected, got):
    """Scoreboard: exact tuple-sequence compare (negative-control target)."""
    assert len(got) == len(expected), \
        f"event count {len(got)} != expected {len(expected)}: {got}"
    for i, (e, g) in enumerate(zip(expected, got)):
        assert tuple(g) == tuple(e), f"event {i}: got {g} expected {e}"


class Bench:
    def __init__(self, dut):
        self.dut = dut
        self.events = []
        self.rx_ready_low_seen = False

    async def setup(self, seq=SEQ0):
        dut = self.dut
        cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
        cocotb.start_soon(self._collect())
        dut.rst.value = 1; dut.rearm.value = 0
        dut.cfg_destination_ipv4.value = int.from_bytes(DST_IP, "big")
        dut.cfg_destination_udp_port.value = DST_PORT
        dut.cfg_active_session.value = int.from_bytes(SESSION, "big")
        dut.cfg_expected_sequence.value = seq
        dut.cfg_tracked_stock_locate.value = LOCATE
        dut.cfg_symbol_check_enable.value = 1
        dut.cfg_expected_stock_symbol.value = int.from_bytes(SYMBOL, "big")
        dut.rx_data.value = 0; dut.rx_keep.value = 0
        dut.rx_valid.value = 0; dut.rx_last.value = 0
        dut.event_ready.value = 1
        for _ in range(3):
            await RisingEdge(dut.clk)
        dut.rst.value = 0
        await RisingEdge(dut.clk)

    async def _collect(self):
        dut = self.dut
        while True:
            await FallingEdge(dut.clk)
            if int(dut.event_valid.value) and int(dut.event_ready.value):
                self.events.append(
                    tuple(int(getattr(dut, n).value) for n in EV_FIELDS))

    async def rearm(self, seq):
        dut = self.dut
        dut.cfg_expected_sequence.value = seq
        dut.rx_valid.value = 0; dut.rx_last.value = 0
        dut.rearm.value = 1
        await RisingEdge(dut.clk)
        dut.rearm.value = 0
        self.events.clear()
        await RisingEdge(dut.clk)

    async def send_frame(self, data, timeout=4000):
        dut = self.dut
        beats = [data[i:i + 8] for i in range(0, len(data), 8)] or [b""]
        for idx, chunk in enumerate(beats):
            dut.rx_data.value = int.from_bytes(chunk.ljust(8, b"\0"), "little")
            dut.rx_keep.value = (1 << len(chunk)) - 1 if chunk else 0x01
            dut.rx_last.value = 1 if idx == len(beats) - 1 else 0
            dut.rx_valid.value = 1
            for _ in range(timeout):
                await FallingEdge(dut.clk)
                ready = int(dut.rx_ready.value)
                if not ready:
                    self.rx_ready_low_seen = True
                await RisingEdge(dut.clk)
                if ready:
                    break
            else:
                raise AssertionError("rx beat never accepted")
        dut.rx_valid.value = 0; dut.rx_last.value = 0

    async def wait_events(self, n, timeout=2000):
        for _ in range(timeout):
            if len(self.events) >= n:
                return
            await RisingEdge(self.dut.clk)
        raise AssertionError(f"only {len(self.events)}/{n} events: {self.events}")

    async def wait_cycles(self, n):
        for _ in range(n):
            await RisingEdge(self.dut.clk)


@cocotb.test()
async def test_multi_message_frame_and_heartbeat(dut):
    b = Bench(dut)
    await b.setup()
    msgs = [itch("A", side=b"S"), itch("P"), itch("A", locate=0x9999),
            itch("E", qty=4), itch("D"), itch("U", qty=7, price=101),
            itch("F"), itch("X", qty=2), itch("C", qty=3)]
    await b.send_frame(frame(mold_body(msgs, seq=SEQ0)))
    await b.wait_events(7)
    await b.wait_cycles(10)
    check_events([
        expected_event("A", SEQ0 + 0, side=1),
        expected_event("E", SEQ0 + 3, qty=4),
        expected_event("D", SEQ0 + 4),
        expected_event("U", SEQ0 + 5, qty=7, price=101),
        expected_event("F", SEQ0 + 6),
        expected_event("X", SEQ0 + 7, qty=2),
        expected_event("C", SEQ0 + 8, qty=3),
    ], b.events)
    assert int(dut.current_expected_sequence.value) == SEQ0 + 9
    assert int(dut.recovery_required.value) == 0
    # Heartbeat: no event, no sequence advance.
    await b.send_frame(frame(mold_body([], seq=SEQ0 + 9, count=0)))
    await b.wait_cycles(30)
    assert len(b.events) == 7
    assert int(dut.current_expected_sequence.value) == SEQ0 + 9
    # Second frame at the advanced sequence, with Ethernet padding.
    await b.send_frame(frame(mold_body([itch("D", ref=0x42)], seq=SEQ0 + 9),
                             padding=b"\x00" * 5))
    await b.wait_events(8)
    check_events([expected_event("D", SEQ0 + 9, ref=0x42)], b.events[7:])
    await b.wait_cycles(10)  # sequence advance registers at packet resolution
    assert int(dut.current_expected_sequence.value) == SEQ0 + 10


@cocotb.test()
async def test_backpressure_fifo_fill_no_loss(dut):
    b = Bench(dut)
    await b.setup()
    dut.event_ready.value = 0
    msgs = [itch("D", ref=0x1000 + i) for i in range(14)]
    sender = cocotb.start_soon(
        b.send_frame(frame(mold_body(msgs, seq=SEQ0))))
    # Let the FIFO fill and backpressure reach rx.
    await b.wait_cycles(300)
    assert int(dut.event_valid.value) == 1
    assert int(dut.event_fifo_occupancy.value) == 8, \
        int(dut.event_fifo_occupancy.value)
    assert b.rx_ready_low_seen, "backpressure never reached rx_ready"
    # Head event stable while stalled.
    head = tuple(int(getattr(dut, n).value) for n in EV_FIELDS)
    await b.wait_cycles(5)
    assert tuple(int(getattr(dut, n).value) for n in EV_FIELDS) == head
    assert head == expected_event("D", SEQ0, ref=0x1000)
    dut.event_ready.value = 1
    await sender
    await b.wait_events(14)
    await b.wait_cycles(10)
    check_events([expected_event("D", SEQ0 + i, ref=0x1000 + i)
                  for i in range(14)], b.events)
    assert int(dut.current_expected_sequence.value) == SEQ0 + 14
    assert int(dut.event_fifo_high_water.value) == 8


@cocotb.test()
async def test_outer_filter_then_fatal_checksum(dut):
    b = Bench(dut)
    await b.setup()
    # Wrong destination IP: non-fatal filter, no event, next frame accepted.
    await b.send_frame(frame(mold_body([itch("A")], seq=SEQ0),
                             dst_ip=bytes([192, 168, 1, 99])))
    await b.wait_cycles(40)
    assert b.events == []
    assert int(dut.recovery_required.value) == 0
    assert int(dut.parser_quarantine.value) == 0
    await b.send_frame(frame(mold_body([itch("D", ref=0x77)], seq=SEQ0)))
    await b.wait_events(1)
    check_events([expected_event("D", SEQ0, ref=0x77)], b.events)
    # Bad IPv4 checksum: fatal, stage 2, sequence does not advance.
    await b.send_frame(frame(mold_body([itch("A")], seq=SEQ0 + 1),
                             bad_checksum=True))
    await b.wait_cycles(60)
    assert int(dut.parser_quarantine.value) == 1
    assert int(dut.recovery_required.value) == 1
    assert int(dut.recovery_stage.value) == 2
    assert int(dut.current_expected_sequence.value) == SEQ0 + 1
    assert len(b.events) == 1


@cocotb.test()
async def test_truncated_suffix_prefix_before_token(dut):
    """Spec 7.3: complete prefix event delivered ahead of fatal token,
    even with event_ready stalled while the fatal suffix is parsed."""
    b = Bench(dut)
    await b.setup()
    dut.event_ready.value = 0
    # count=2, body = good A block + 1 byte of next length field.
    payload = mold_body([itch("A", side=b"S"), (0, b"\x00")], seq=SEQ0,
                        count=2)
    # mold_body wrote a 2-byte length for the tuple; rebuild manually:
    payload = (SESSION + SEQ0.to_bytes(8, "big") + (2).to_bytes(2, "big")
               + len(itch("A")).to_bytes(2, "big") + itch("A", side=b"S")
               + b"\x00")
    await b.send_frame(frame(payload))
    await b.wait_cycles(80)
    # Quarantine visible at detection; recovery waits behind prefix event.
    assert int(dut.parser_quarantine.value) == 1
    assert int(dut.recovery_required.value) == 0
    assert int(dut.event_valid.value) == 1
    assert int(dut.current_expected_sequence.value) == SEQ0  # no advance
    dut.event_ready.value = 1
    await b.wait_events(1)
    check_events([expected_event("A", SEQ0, side=1)], b.events)
    await b.wait_cycles(10)
    assert int(dut.recovery_required.value) == 1
    assert int(dut.recovery_stage.value) == 5  # framer
    assert int(dut.current_expected_sequence.value) == SEQ0


@cocotb.test()
async def test_bad_mold_length_and_sequence_mismatch(dut):
    b = Bench(dut)
    await b.setup()
    # Block declares 36 bytes but only 10 body bytes follow (declared
    # IP/UDP lengths consistent with the physical frame).
    payload = (SESSION + SEQ0.to_bytes(8, "big") + (1).to_bytes(2, "big")
               + (36).to_bytes(2, "big") + itch("A")[:10])
    await b.send_frame(frame(payload))
    await b.wait_cycles(60)
    assert b.events == []
    assert int(dut.recovery_required.value) == 1
    assert int(dut.recovery_stage.value) == 5  # framer, message truncated
    assert int(dut.current_expected_sequence.value) == SEQ0
    # Rearm, then a Mold sequence gap is fatal stage 4.
    await b.rearm(SEQ0)
    assert int(dut.recovery_required.value) == 0
    await b.send_frame(frame(mold_body([itch("A")], seq=SEQ0 + 5)))
    await b.wait_cycles(60)
    assert b.events == []
    assert int(dut.recovery_required.value) == 1
    assert int(dut.recovery_stage.value) == 4  # Mold
    assert int(dut.current_expected_sequence.value) == SEQ0


@cocotb.test()
async def test_illegal_keep_and_rearm_recovery(dut):
    b = Bench(dut)
    await b.setup()
    # Single beat, non-contiguous keep, last: fatal Eth code 3.
    dut.rx_data.value = 0x1122334455667788
    dut.rx_keep.value = 0b10101010
    dut.rx_last.value = 1
    dut.rx_valid.value = 1
    await FallingEdge(dut.clk)
    assert int(dut.rx_ready.value) == 1
    await RisingEdge(dut.clk)
    dut.rx_valid.value = 0; dut.rx_last.value = 0
    await b.wait_cycles(20)
    assert int(dut.recovery_required.value) == 1
    assert int(dut.recovery_stage.value) == 1  # Eth / ingress
    assert int(dut.eth_reject_code.value) == 3
    # Next frame refused while quarantined.
    dut.rx_data.value = 0; dut.rx_keep.value = 0xFF
    dut.rx_last.value = 0; dut.rx_valid.value = 1
    await b.wait_cycles(5)
    assert int(dut.rx_ready.value) == 0
    dut.rx_valid.value = 0
    # Rearm with fresh sequence: valid frame works again.
    await b.rearm(0x2000)
    assert int(dut.recovery_required.value) == 0
    assert int(dut.parser_quarantine.value) == 0
    await b.send_frame(frame(mold_body([itch("A")], seq=0x2000)))
    await b.wait_events(1)
    check_events([expected_event("A", 0x2000)], b.events)
    await b.wait_cycles(10)
    assert int(dut.current_expected_sequence.value) == 0x2001


@cocotb.test()
async def test_negative_control_checker_catches_corruption(dut):
    """The scoreboard must reject a corrupted expected event and a
    dropped event; if it did not, every other test would be vacuous."""
    good = [expected_event("A", SEQ0, side=1)]
    check_events(good, list(good))  # sanity: identical passes
    corrupted = [list(good[0])]
    corrupted[0][7] += 1            # quantity off by one
    try:
        check_events([tuple(corrupted[0])], good)
    except AssertionError:
        pass
    else:
        raise AssertionError("checker accepted corrupted expected event")
    try:
        check_events(good + [expected_event("D", SEQ0 + 1)], good)
    except AssertionError:
        pass
    else:
        raise AssertionError("checker accepted dropped event")
