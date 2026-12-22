"""WIRE-031 milestone 1a tests: wide 64-bit ITCH decoder vs hand-derived fields."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

LOCATE = 0x2345
SYMBOL = b"ALPH    "


def put(d, o, w, v):
    d[o:o + w] = v.to_bytes(w, "big")


def itch(kind, ref=0x1122334455667788, new_ref=0x8877665544332211, qty=10,
         price=100, side=b"B", locate=LOCATE):
    size = {"A": 36, "F": 40, "E": 31, "C": 36, "X": 23, "D": 19, "U": 35, "P": 44}[kind]
    d = bytearray(size)
    d[0] = ord(kind)
    put(d, 1, 2, locate); put(d, 3, 2, 0xA100); put(d, 5, 6, 0x010203040500)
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
        put(d, 11, 8, ref); put(d, 19, 8, new_ref); put(d, 27, 4, qty); put(d, 31, 4, price)
    return bytes(d)


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1; dut.rearm.value = 0
    dut.cfg_tracked_stock_locate.value = LOCATE
    dut.cfg_symbol_check_enable.value = 1
    dut.cfg_expected_stock_symbol.value = int.from_bytes(SYMBOL, "big")
    dut.message_valid.value = 0; dut.message_sequence.value = 0
    dut.message_length.value = 0; dut.message_empty.value = 0
    dut.in_data.value = 0; dut.in_keep.value = 0; dut.in_valid.value = 0; dut.in_last.value = 0
    dut.event_ready.value = 1; dut.reject_ready.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def rearm(dut):
    dut.rearm.value = 1
    await RisingEdge(dut.clk)
    dut.rearm.value = 0
    await RisingEdge(dut.clk)


async def send(dut, payload, seq=0x1000, declared=None, stall=False):
    dut.message_sequence.value = seq
    dut.message_length.value = len(payload) if declared is None else declared
    dut.message_empty.value = 0
    dut.message_valid.value = 1
    await RisingEdge(dut.clk)
    dut.message_valid.value = 0
    for i in range(0, len(payload), 8):
        chunk = payload[i:i + 8]
        dut.in_data.value = int.from_bytes(chunk.ljust(8, b"\0"), "little")
        dut.in_keep.value = (1 << len(chunk)) - 1
        dut.in_last.value = 1 if i + 8 >= len(payload) else 0
        dut.in_valid.value = 1
        await RisingEdge(dut.clk)
        if stall:
            dut.in_valid.value = 0
            await RisingEdge(dut.clk)
    dut.in_valid.value = 0; dut.in_last.value = 0


async def wait_event(dut, cycles=20):
    for _ in range(cycles):
        await RisingEdge(dut.clk)
        if int(dut.event_valid.value):
            ev = {n: int(getattr(dut, n).value) for n in
                  ("event_kind", "source_type", "mold_sequence", "itch_timestamp",
                   "stock_locate", "old_order_reference", "new_order_reference",
                   "quantity", "price", "side", "old_reference_valid",
                   "new_reference_valid", "quantity_valid", "price_valid", "side_valid")}
            return ev
    return None


@cocotb.test()
async def test_all_message_types(dut):
    await setup(dut)
    expect = {"A": 0, "F": 0, "E": 1, "C": 2, "X": 3, "D": 4, "U": 5}
    for i, (kind, ek) in enumerate(expect.items()):
        await send(dut, itch(kind, side=b"S" if kind == "A" else b"B"), seq=0x1000 + i)
        ev = await wait_event(dut)
        assert ev is not None, kind
        assert ev["event_kind"] == ek and ev["source_type"] == ord(kind), (kind, ev)
        assert ev["mold_sequence"] == 0x1000 + i
        assert ev["stock_locate"] == LOCATE
        assert ev["itch_timestamp"] == 0x010203040500
        if kind in "AF":
            assert ev["new_order_reference"] == 0x1122334455667788
            assert ev["quantity"] == 10 and ev["price"] == 100
            assert ev["side"] == (1 if kind == "A" else 0)
        if kind == "U":
            assert ev["old_order_reference"] == 0x1122334455667788
            assert ev["new_order_reference"] == 0x8877665544332211
        await RisingEdge(dut.clk)
    # P is non-mutating: no event, no reject
    await send(dut, itch("P"), seq=0x2000)
    assert await wait_event(dut, 6) is None
    assert int(dut.reject_valid.value) == 0
    # other locate: no event
    await send(dut, itch("A", locate=0x9999), seq=0x2001)
    assert await wait_event(dut, 6) is None


@cocotb.test()
async def test_backpressure_and_stalls(dut):
    await setup(dut)
    dut.event_ready.value = 0
    await send(dut, itch("A"), seq=7, stall=True)
    ev = await wait_event(dut)
    assert ev is not None and ev["quantity"] == 10
    # held stable while not ready
    for _ in range(3):
        await RisingEdge(dut.clk)
        assert int(dut.event_valid.value) == 1
        assert int(dut.new_order_reference.value) == 0x1122334455667788
    dut.event_ready.value = 1
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
    assert int(dut.event_valid.value) == 0


@cocotb.test()
async def test_rejects_and_rearm(dut):
    await setup(dut)
    # unsupported type
    bad = bytearray(itch("A")); bad[0] = ord("Z")
    await send(dut, bytes(bad), seq=1)
    await Timer(30, unit="ns")
    assert int(dut.recovery_required.value) == 1
    assert int(dut.reject_code.value) == 1  # ERR_UNSUPPORTED
    await rearm(dut)
    assert int(dut.recovery_required.value) == 0
    # declared length mismatch
    await send(dut, itch("A"), seq=2, declared=35)
    await Timer(30, unit="ns")
    assert int(dut.reject_code.value) == 2  # ERR_LENGTH
    await rearm(dut)
    # truncation: last beat early (send 16 of 36 bytes, declared 36)
    await send(dut, itch("A")[:16], seq=3, declared=36)
    await Timer(30, unit="ns")
    assert int(dut.reject_code.value) == 5  # ERR_BOUNDARY
    await rearm(dut)
    # bad side
    await send(dut, itch("A", side=b"Q"), seq=4)
    await Timer(50, unit="ns")
    assert int(dut.reject_code.value) == 3  # ERR_SIDE
    await rearm(dut)
    # recovery: good message works after rearm
    await send(dut, itch("D"), seq=5)
    ev = await wait_event(dut)
    assert ev is not None and ev["event_kind"] == 4
