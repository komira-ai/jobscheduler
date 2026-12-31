# =============================================================================
# test_curve_both.mojo: both curves bind under `--placement-curves on`: a job is
# placed on a curve host only when its CPU curve fits the host's CPU sum at
# every point and its memory curve fits the host's memory sum at every point.
# Each pass is one walk over host `a`, 88 cores and 256 GiB held to `ROOM` of
# memory, read once 1 s before the walk (a fresh memory reading, and no CPU
# window yet, so the CPU is judged by the jobs' curves alone). The host holds one
# job of nothing that started before the reading (`_keeper`: no CPU, no memory,
# no class), so the reading has a job in it and its `USED` counts in full as the
# host term; with no job running a reading is the host's own use and never
# raises the sum.
#
# Two classes are taught 24 runs of 60 s that each record both series, flat:
#   - `cpu-heavy` uses 8 cores and holds 1 GiB;
#   - `mem-heavy` uses a quarter core and holds 20 GiB.
#
# The port of crates/js-sched-placer/src/curve_both_tests.rs: the tests
# a_burst_stops_at_the_cpu_curve_or_the_memory_curve_whichever_the_host_fills_first and
# a_job_held_at_start_0_is_in_the_memory_sum_the_jobs_behind_it_are_judged_by.
#
# Differences from the Rust tests: a placement is the text of the job's id; the
# bookings a pass made are a list of pairs; the figures of the latest refusal
# are compared one by one.
#
# Catches a placement that judges a curve host by one of the two curves alone
# (the CPU burst would pass the cores were the CPU table skipped, and the memory
# burst the schedulable memory were the memory charge), a held host whose memory
# sum leaves the held job out, and a hold at start 0 that closes the host to
# every job behind it.
# =============================================================================

from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, JobId, JobRecord
from js_placer.curve_room_book import Ended, LiveJob
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_jobs import take_job
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    NOW_MS,
    declaring,
    forwarding,
    mode,
    port_held,
    table_of_host,
)
from js_placer.testing_curves import queued_of, queued_spec, teach_both
from js_placer.testing_engine import capped_shape
from js_sched.ordered import OrderedMap
from js_sched.refusal import RefusalKind
from js_sizing import JobCurve, Key, faded
from js_types import HostId
from js_types.sched.usage import NodeLoad
from js_placer.sizes_mean import MeanKeys
from std.testing import assert_equal, assert_true

comptime GIB: UInt64 = 1 << 30
comptime MIB: UInt64 = 1 << 20
comptime ROOM: UInt64 = 100 * GIB
"""The memory the room holds host `a` to: its schedulable memory."""
comptime USED: UInt64 = GIB
"""What host `a` reads in use before the walk: 1 GiB, which no job accounts for (its one job, `keeper`, holds nothing)."""
comptime LIMIT: UInt64 = 88_000
"""The CPU host `a` may be summed to: its 88 cores."""
comptime HEAVY_CPU: UInt64 = 8_000
"""The CPU a job of `cpu-heavy` books at every slot."""
comptime LIGHT_CPU: UInt64 = 250
"""The CPU a job of `mem-heavy` books at every slot."""
comptime PORT: UInt16 = 9_000
"""The host port the job at the front of the queue declares in the test of a hold at start 0."""


def _keeper(mut engine: Engine) raises:
    # A live job on `a` that books and holds nothing and has no class, started 10 s before `NOW_MS` (before the reading, 1 s before
    # it): its curves are 0 at every point, and it is a job that ran when the host was read, so the host's reading counts in full
    # beyond the jobs.
    var job = JobId.parse("keeper")
    var on = host("a")
    take_job(engine, job, on, Booked.shape(0, 0, 0, 0, 0), List[UInt16](), False)
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(7)
    var held = LiveJob(
        AllocationId.from_bits(bits),
        on.copy(),
        0,
        0,
        Optional[MeanKeys](),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](NOW_MS - 10_000),
        Optional[Ended](),
    )
    engine.book.live.insert(job^, held^)


struct _HostA(Movable):
    """Host `a` under `--placement-curves on`, taught both classes, holding the keeper and read once: the engine, its job tables and the host as the walk offers it."""

    var engine: Engine
    var tables: Tables
    var open: OrderedMap[HostId, OpenHost]

    def __init__(out self) raises:
        self.engine = Engine.build(mode(Curves.On), at(0)).with_curve_settings(CurveSettings())
        host_up(self.engine, host("a"), capped_shape(88_000, 256 * GIB), at(0))
        self.tables = Tables()
        teach_both(self.engine.sizes, self.tables, "cpu-heavy", 24, 128, 1_024, 60)
        teach_both(self.engine.sizes, self.tables, "mem-heavy", 24, 4, 20_480, 60)
        var reading = NodeLoad.default()
        reading.seq = 1
        reading.mono_usec = 5_000_000
        reading.memory_working_set_bytes = USED
        heard(self.engine, host("a"), Optional[NodeLoad](reading^), at(NOW_MS - 1_000))
        _keeper(self.engine)
        var offer = OpenHost()
        offer.capacity = Optional[Capacity](
            Capacity(cpu_millis=88_000, memory_bytes=ROOM, disk_bytes=0, accelerators=0, open_files=None)
        )
        self.open = OrderedMap[HostId, OpenHost]()
        self.open.insert(host("a"), offer^)


struct _Pass(Movable):
    """What one pass over `a` showed: the jobs it placed with their bookings, and how often it refused a job as `cpu-curve` and as `memory-curve` there."""

    var placed: List[Tuple[JobId, Booked]]
    var cpu_refused: UInt64
    var memory_refused: UInt64

    def __init__(out self):
        self.placed = List[Tuple[JobId, Booked]]()
        self.cpu_refused = 0
        self.memory_refused = 0


def _two_digits(n: Int) -> String:
    return ("0" if n < 10 else "") + String(n)


def _burst(mut rig: _HostA, class_: String, count: Int) raises -> _Pass:
    # One pass of a burst of `count` queued jobs of `class_` over host `a`.
    var queued = List[JobRecord]()
    for n in range(count):
        queued.append(queued_of(rig.tables, class_ + "-q" + _two_digits(n), class_))
    rig.engine.set_room(Room.of(rig.open, List[AllocationRecord]()))
    heard(rig.engine, host("a"), Optional[NodeLoad](), at(NOW_MS))
    var walked = walk_jobs(rig.engine, queued, rig.open, at(NOW_MS))
    var refused = take_refused(rig.engine)
    var out = _Pass()
    for decided in walked[0]:
        out.placed.append((decided.job.copy(), decided.booked.copy()))
    out.cpu_refused = refused.count(host("a"), RefusalKind.CpuCurve)
    out.memory_refused = refused.count(host("a"), RefusalKind.MemoryCurve)
    return out^


def _shape_of(booked: Booked) -> Tuple[UInt64, UInt64]:
    # The CPU and the memory `booked` books.
    if booked.is_shape():
        return (booked.cpu_millis, booked.memory_bytes)
    return (UInt64(0), UInt64(0))


# Asserts that a burst stops at whichever of the two curves the host fills first, the other keeping room, on the same host, one
# pass each.
#
# A burst of 20 jobs of `cpu-heavy` (8000 m and a little memory each) is limited by CPU: the host's CPU table takes 11 of them
# (88 000 m for their 60 s) and refuses the 12th as `cpu-curve` (96 000 m would pass its 88 000 m); its memory is not what stops
# it: no job is refused as `memory-curve`, and the host's memory charge with the 11 placed has room for another job of the class
# at every slot. The jobs behind the refused one, the same size, wait without being offered the host.
#
# A burst of 20 jobs of `mem-heavy` (a quarter core, and 20 GiB held for the first 30 slots, 60 s, then nothing) is limited by
# memory: a queued job is tested by its mean charge from age 0, its 20 GiB (20 480 MiB, no margin) at memory slots 0 to 29 and 0
# from slot 30, and once placed it is charged its remaining charge from age 0, the most it still holds from each slot on (the same
# 20 GiB at slots 0 to 29 and 0 from slot 30, the runs being flat), so the host takes as many as its 100 GiB less the 1 GiB it
# reads in use hold at slot 0 (4: 81 GiB held, and a fifth would make 101 GiB), and refuses the next as `memory-curve`; the host's
# charge then reads the 1 GiB plus the 4 charges at slot 0 and the 1 GiB alone from slot 30 on. Its CPU is not what stops it: no
# job is refused as `cpu-curve`, and the CPU table with the 4 placed has room for another job of the class at every slot.
def test_a_burst_stops_at_the_cpu_curve_or_the_memory_curve_whichever_the_host_fills_first() raises:
    var rig = _HostA()
    var cpu = _burst(rig, "cpu-heavy", 20)
    var fits = Int(LIMIT // HEAVY_CPU)
    assert_equal(len(cpu.placed), fits, "the CPU table takes 11")
    for entry in cpu.placed:
        assert_equal(_shape_of(entry[1])[0], HEAVY_CPU)
    assert_equal(cpu.cpu_refused, UInt64(1))
    assert_equal(cpu.memory_refused, UInt64(0))
    var table = table_of_host(rig.engine, "a")
    assert_equal(table.total_at(0), HEAVY_CPU * 11)
    var heavy_memory = _shape_of(cpu.placed[0][1])[1]
    var charge = rig.engine.remaining.charges.get(host("a")).value().copy()
    var another = JobCurve.held(heavy_memory, 60_000)
    assert_true(charge.fits(another), "memory has room")

    var rig2 = _HostA()
    var memory = _burst(rig2, "mem-heavy", 20)
    assert_equal(_shape_of(memory.placed[0][1])[0], LIGHT_CPU)
    var charged = 20_480 * MIB
    var fits2 = Int((ROOM - USED) // charged)
    assert_equal(fits2, 4, "100 GiB less 1 GiB in use holds four of 20 GiB")
    assert_equal(len(memory.placed), fits2)
    assert_equal(memory.cpu_refused, UInt64(0))
    assert_equal(memory.memory_refused, UInt64(1))
    var charge2 = rig2.engine.remaining.charges.get(host("a")).value().copy()
    var read = Int64(USED)
    assert_equal(charge2.total_at(0), USED + 4 * charged)
    assert_equal(charge2.total_at(59_999), 4 * charged + UInt64(faded(read, 59_999)))
    assert_equal(charge2.total_at(60_000), UInt64(faded(read, 60_000)))
    assert_equal(charge2.total_at(62_000), UInt64(0))
    var table2 = table_of_host(rig2.engine, "a")
    assert_true(table2.peak().total + LIGHT_CPU <= LIMIT, "CPU has room at every offset: " + String(table2.total_at(0)))


# Asserts a job held at start 0 on a host whose memory the walk judges by its sum is in that sum from 0, and a job behind it is
# placed when its memory curve fits the sum with it and refused as `memory-curve` when it does not: a job of `mem-heavy` that
# declares host port 9000, which a job on `a` holds, has no start the walk can tell on `a` (its curves fit there now), so it holds
# `a` at start 0 with its 20 GiB in `a`'s memory sum from 0. Of four jobs of `mem-heavy` behind it, which all fit `a` with no job
# held there (the burst of 20 places four), three are placed (the 1 GiB read in use, the held job and three: 81 GiB), and the
# fourth is refused as `memory-curve` with 81 GiB counted at offset 0, 20 GiB new and the 100 GiB `a` is held to, and as
# `cpu-curve` none is.
def test_a_job_held_at_start_0_is_in_the_memory_sum_the_jobs_behind_it_are_judged_by() raises:
    var rig = _HostA()
    var capacity = rig.open.get(host("a")).value().capacity.copy()
    rig.open.insert(host("a"), forwarding(PORT, capacity))
    port_held(rig.engine, "a", PORT)
    var held = queued_of(rig.tables, "mem-heavy-model", "mem-heavy").spec.copy()
    held = declaring(held^, PORT)
    var queued = List[JobRecord]()
    queued.append(queued_spec(rig.tables, "mem-heavy-held", held^))
    for n in range(4):
        queued.append(queued_of(rig.tables, "mem-heavy-q" + _two_digits(n), "mem-heavy"))
    rig.engine.set_room(Room.of(rig.open, List[AllocationRecord]()))
    heard(rig.engine, host("a"), Optional[NodeLoad](), at(NOW_MS))
    var walked = walk_jobs(rig.engine, queued, rig.open, at(NOW_MS))
    var placed = List[String]()
    for decided in walked[0]:
        placed.append(String(decided.job.as_str()))
    assert_equal(String(", ").join(placed), "mem-heavy-q00, mem-heavy-q01, mem-heavy-q02")
    var waiting = List[String]()
    for w in walked[1]:
        waiting.append(String(w.job.as_str()))
    assert_equal(String(", ").join(waiting), "mem-heavy-held, mem-heavy-q03")
    var refused = take_refused(rig.engine)
    assert_equal(refused.count(host("a"), RefusalKind.CpuCurve), UInt64(0))
    var latest = refused.latest(host("a"), RefusalKind.MemoryCurve)
    assert_true(Bool(latest), "a refusal as memory-curve")
    assert_equal(String(latest.value().job.as_str()), "mem-heavy-q03")
    assert_equal(latest.value().refusal.counted, 81 * GIB)
    assert_equal(latest.value().refusal.new, 20 * GIB)
    assert_equal(latest.value().refusal.limit, ROOM)
    assert_true(Bool(latest.value().refusal.terms), "the refusal names its terms")
    assert_equal(latest.value().refusal.terms.value().offset_ms, UInt64(0))


def main() raises:
    test_a_burst_stops_at_the_cpu_curve_or_the_memory_curve_whichever_the_host_fills_first()
    test_a_job_held_at_start_0_is_in_the_memory_sum_the_jobs_behind_it_are_judged_by()
    print("test_curve_both: PASS")
