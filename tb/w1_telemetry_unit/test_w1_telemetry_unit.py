"""WIRE-035 unit tests: saturation (COUNTER_W=3 via -G), histogram bin
edges, latency queue overflow/flush, snapshot epoch. Direct module DUT."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

EPOCH, RX_BEATS, EVENTS, COMMITS, ERRORS = 0, 3, 6, 8, 11
LAT_N, LAT_MIN, LAT_MAX, LAT_OVF, SAT, HIST0 = 17, 18, 19, 22, 23, 24

PULSES = ["rx_accept", "rx_frame_accept", "rx_stall", "event_accept",
          "event_stall", "commit_hs", "decision_hs", "decision_stall",
          "error_hs", "reject_cycle", "hazard_stall", "pipeline_busy"]


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for name in PULSES:
        getattr(dut, name).value = 0
    dut.fifo_occupancy.value = 0
    dut.fifo_high_water.value = 0
    dut.snap_req.value = 0
    dut.snap_addr.value = 0
    dut.enable.value = 1
    dut.rearm.value = 0
    dut.rst.value = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


async def pulse(dut, name, cycles=1):
    for _ in range(cycles):
        await FallingEdge(dut.clk)
        getattr(dut, name).value = 1
        await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
        getattr(dut, name).value = 0


async def idle(dut, cycles):
    for _ in range(cycles):
        await RisingEdge(dut.clk)


async def snapshot(dut):
    await FallingEdge(dut.clk)
    dut.snap_req.value = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.snap_req.value = 0
    out = {}
    for addr in range(32):
        dut.snap_addr.value = addr
        await Timer(1, unit="ns")
        out[addr] = int(dut.snap_data.value)
    return out


@cocotb.test()
async def test_saturation_and_epoch(dut):
    await setup(dut)
    await pulse(dut, "rx_accept", cycles=12)  # COUNTER_W=3 saturates at 7
    snap = await snapshot(dut)
    assert snap[RX_BEATS] == 7, snap
    assert snap[SAT] & 1, snap  # counter 0 saturation flag sticky
    assert snap[EPOCH] == 1
    snap2 = await snapshot(dut)
    assert snap2[EPOCH] == 2 and snap2[RX_BEATS] == 7


@cocotb.test()
async def test_histogram_bins_and_latency_stats(dut):
    await setup(dut)
    # Latency = cycles from event_accept cycle to commit_hs cycle.
    # Drive event, idle k cycles, commit: sample approx k+1..k+2; use
    # wide separations and check bin placement by min/max instead of
    # exact cycle accounting here (exact matching is covered at top).
    for gap in (0, 20, 300):
        await pulse(dut, "event_accept")
        await idle(dut, gap)
        await pulse(dut, "commit_hs")
    snap = await snapshot(dut)
    assert snap[EVENTS] == 3 and snap[COMMITS] == 3
    assert snap[LAT_N] == 3, snap
    hist = [snap[HIST0 + i] for i in range(8)]
    assert sum(hist) == 3, hist
    assert hist[0] == 1, hist          # immediate commit, bin <=4
    assert hist[7] == 1, hist          # 300-cycle gap, bin >256
    assert snap[LAT_MIN] <= 4 and snap[LAT_MAX] > 256, snap
    dut._log.info(f"hist={hist} min={snap[LAT_MIN]} max={snap[LAT_MAX]}")


@cocotb.test()
async def test_latency_queue_flush_on_error_and_overflow(dut):
    await setup(dut)
    # 20 events, no commits: queue depth 16 -> 4 overflow drops.
    await pulse(dut, "event_accept", cycles=20)
    snap = await snapshot(dut)
    assert snap[LAT_OVF] == 4, snap
    # Error flushes queue: subsequent commit yields no sample.
    await pulse(dut, "error_hs")
    await pulse(dut, "commit_hs")
    snap = await snapshot(dut)
    assert snap[ERRORS] == 1 and snap[LAT_N] == 0, snap
    # Fresh event/commit after flush samples normally.
    await pulse(dut, "event_accept")
    await pulse(dut, "commit_hs")
    snap = await snapshot(dut)
    assert snap[LAT_N] == 1, snap
