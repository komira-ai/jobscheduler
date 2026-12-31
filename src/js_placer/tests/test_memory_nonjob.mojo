# =============================================================================
# test_memory_nonjob.mojo: what the memory sum charges for what a host holds
# outside its jobs (`N`, the agent's `nonjob_memory_bytes`), and which hosts it
# judges by curve for it, under `--placement-curves on`: a Linux host whose agent
# reports the figure (with what its jobs hold) is judged by curve whenever a swap
# backs it, with no cap on its jobs, and its sum holds `N` at every offset beside
# the jobs, `L` and the host term; a host whose agent does not report it keeps the
# rule before it (by curve with a cap on its jobs at or below its memory, else
# flat).
#
# The port of crates/js-sched-placer/src/memory_nonjob_tests.rs. The rig is
# `testing_memory.mojo`'s classes: a queued job of `compile` is charged by its
# curve exactly 10 GiB for its first 20 s and 1 GiB to its 60th second, and books
# 12.25 GiB flat. Host `a` has 88 cores and is offered at the memory each test
# names, its shape's memory the same; it is heard 1 s before the walk.
#
# Differences from Rust:
#
#   - `engine_over` returns a `World`; the free functions of the engine take the
#     engine first.
#   - A refusal is a `MemoryRefusal`, compared by `assert_refusal`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import FLAG_SET, SWAP_BYTES, ZSWAP
from js_jobs import Booked, JobRecord
from js_placer.curves import CurveSettings
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import heard, host_gone, host_up
from js_placer.engine_memory import books_memory_by_curve, judges_memory, refuses_unswapped
from js_placer.engine_predict import take_refused
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of
from js_placer.testing_engine import capped_shape
from js_placer.testing_memory import (
    MemoryRefusal,
    World,
    assert_refusal,
    charge,
    charged,
    flat_of,
    memory_refusal,
    naming,
    names_of,
    offer_a,
    open_of,
    running,
    teach,
    walk,
    world,
)
from js_sizing import GIB
from js_types import Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad

comptime NOW_MS: UInt64 = 5_000_000
comptime PEAK: UInt64 = 10 * GIB
"""What a new job of `compile` is charged for its first 20 s, its most."""
comptime SEEN: UInt64 = 66_000_000_000
"""The 66 GB a build host was seen to hold outside its jobs."""
comptime ROOM: UInt64 = 50 * GIB
"""The memory a host offers in the tests of which rule judges it: 50 GiB, five jobs' curves at their most and four of their flat bookings."""


def _uncapped(memory: UInt64, swapped: Bool) raises -> Shape:
    # A Linux host of 88 cores and `memory` whose agent reports no cap on its jobs and, when `swapped`, a swap of 64 GiB with zswap on.
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    if swapped:
        _ = caps.insert(String(SWAP_BYTES), String(64 * GIB))
        _ = caps.insert(String(ZSWAP), String(FLAG_SET))
    return Shape.new(Resources.new(88_000, memory, 0, Optional[String]()), caps^)


def _engine_over(hosts: List[Tuple[String, Shape]]) raises -> World:
    # An engine under `on` that books hosts `a` and `nobody` for memory, told of each of `hosts` as its shape, taught the room's classes.
    var settings = Settings()
    settings.curves = Curves.On
    var engine = Engine.build(settings^, at(0)).with_curve_settings(naming(names_of("a", "nobody")))
    for entry in hosts:
        host_up(engine, host(entry[0]), entry[1], at(0))
    var tables = Tables()
    teach(engine, tables)
    return World(engine^, tables^)


def _one_host(shape: Shape) -> List[Tuple[String, Shape]]:
    var out = List[Tuple[String, Shape]]()
    out.append(Tuple[String, Shape](String("a"), shape.copy()))
    return out^


def _load(seq: UInt64, working: UInt64, jobs: Optional[UInt64], nonjob: Optional[UInt64]) -> NodeLoad:
    # A reading numbered `seq` showing `working` of non-file memory, what the jobs hold and what the host holds outside them, each none when the agent does not send it.
    var out = NodeLoad.default()
    out.seq = seq
    out.mono_usec = seq * 5_000_000
    out.memory_working_set_bytes = working
    out.jobs_memory_bytes = jobs
    out.nonjob_memory_bytes = nonjob
    return out^


def _hear_idle(mut engine: Engine, on: String, nonjob: Optional[UInt64]) raises:
    # Host `on` heard 1 s before the walk with an idle reading: its jobs hold nothing and it holds `nonjob` outside them (none: not sent).
    var reading = _load(1, nonjob.or_else(0), Optional[UInt64](0), nonjob)
    heard(engine, host(on), Optional[NodeLoad](reading^), at(NOW_MS - 1_000))


def _queue(mut tables: Tables, count: Int) raises -> List[JobRecord]:
    var out = List[JobRecord]()
    for n in range(1, count + 1):
        var id = "job-" + (String("0") if n < 10 else String("")) + String(n)
        out.append(queued_of(tables, id, "compile"))
    return out^


def _take(mut w: World, count: Int, memory: UInt64) raises -> Int:
    # Walks `count` queued jobs of `compile` over host `a` offered `memory`: how many it took.
    var open = open_of(offer_a(Optional[UInt64](memory)))
    return len(walk(w.engine, _queue(w.tables, count), open, List[Tuple[String, Booked]](), NOW_MS))


def _refusal(job: String, counted: UInt64, new: UInt64, limit: UInt64) -> Optional[MemoryRefusal]:
    return Optional[MemoryRefusal](MemoryRefusal(job, counted, new, limit, 0, 0))


# Asserts that a swap-backed Linux host whose agent reports no cap on its jobs and reports what
# it holds outside them is judged by curve: of six queued jobs on a host of 50 GiB it takes five
# (their curves at their most, 50 GiB; four fit by their flat bookings), the walk judges its
# memory, and the sixth is refused as `memory-curve` with the sum at 50 GiB, its 10 GiB and the
# limit of 50 GiB. The same host with no swap is not judged by curve: it keeps the flat test
# (four jobs) and is refused nothing for want of swap. Catches a host with no cap kept on the
# flat test however its agent reports what is outside its jobs, which left every Linux host
# without the slice's cap on the flat test, and a host judged by curve with no swap behind it,
# or refused every job once its agent reports the figure.
def test_a_swap_backed_host_with_no_cap_that_reports_its_nonjob_memory_is_judged_by_curve() raises:
    var flat = flat_of("compile", ROOM)
    assert_equal(ROOM // flat, UInt64(4))
    var w = _engine_over(_one_host(_uncapped(ROOM, True)))
    _hear_idle(w.engine, "a", Optional[UInt64](0))
    assert_true(books_memory_by_curve(w.engine, host("a")))
    assert_equal(_take(w, 6, ROOM), 5)
    assert_true(judges_memory(w.engine, host("a")))
    assert_refusal(memory_refusal(w.engine, "a"), _refusal("job-06", ROOM, PEAK, ROOM))

    var plain = _engine_over(_one_host(_uncapped(ROOM, False)))
    _hear_idle(plain.engine, "a", Optional[UInt64](0))
    assert_false(books_memory_by_curve(plain.engine, host("a")))
    assert_equal(_take(plain, 6, ROOM), 4)
    assert_false(refuses_unswapped(plain.engine, host("a")))
    assert_false(judges_memory(plain.engine, host("a")))
    assert_false(Bool(take_refused(plain.engine).no_swap_of(host("a"))))


# Asserts that a host whose agent does not report what it holds outside its jobs keeps the rule
# before it, and that `N` is charged only where it is reported with what the jobs hold and the
# host's memory is not its jobs' slice: with no cap, a reading without the figure, one with it but
# without what the jobs hold (a reading of the whole host, which holds it already), and a reading
# with it followed by a newer one without it each leave the host on the flat test (four of six
# jobs, no `memory-curve` refusal); a host whose agent caps its jobs at its memory is judged by
# curve (five) with or without the figure, and a figure of 20 GiB is charged nothing there; a
# host named for memory that the engine has no shape of is not judged however it is read; and a
# host forgotten and told again is not judged by the figure it reported before it went, until it
# reports it again. Catches the old agents' hosts moved off their rule, a figure counted on top of
# a whole-host reading, a figure that outlives the agent that sent it or the host's own going, and
# memory outside a capped slice charged against the slice.
def test_a_host_whose_agent_does_not_report_its_nonjob_memory_keeps_the_rule_before_it() raises:
    for trial in range(3):
        var w = _engine_over(_one_host(_uncapped(ROOM, True)))
        var readings = List[NodeLoad]()
        if trial == 0:
            readings.append(_load(1, GIB, Optional[UInt64](0), Optional[UInt64]()))
        elif trial == 1:
            readings.append(_load(1, GIB, Optional[UInt64](), Optional[UInt64](0)))
        else:
            readings.append(_load(1, GIB, Optional[UInt64](0), Optional[UInt64](0)))
            readings.append(_load(2, GIB, Optional[UInt64](0), Optional[UInt64]()))
        var times = List[UInt64]()
        times.append(NOW_MS - 2_000)
        times.append(NOW_MS - 1_000)
        for n in range(len(readings)):
            heard(w.engine, host("a"), Optional[NodeLoad](readings[n].copy()), at(times[n]))
        var label = "case " + String(trial)
        assert_false(books_memory_by_curve(w.engine, host("a")), label)
        assert_equal(_take(w, 6, ROOM), 4, label)
        assert_false(judges_memory(w.engine, host("a")), label)
        assert_false(Bool(memory_refusal(w.engine, "a")), label)
    for trial in range(2):
        var nonjob = Optional[UInt64]() if trial == 0 else Optional[UInt64](20 * GIB)
        var w = _engine_over(_one_host(capped_shape(88_000, ROOM)))
        _hear_idle(w.engine, "a", nonjob)
        assert_equal(_take(w, 6, ROOM), 5, String(trial))
        assert_equal(charged(w.engine, "a").nonjob(), UInt64(0), String(trial))
    var nobody = _engine_over(List[Tuple[String, Shape]]())
    _hear_idle(nobody.engine, "nobody", Optional[UInt64](0))
    assert_false(books_memory_by_curve(nobody.engine, host("nobody")))

    var again = _engine_over(_one_host(_uncapped(ROOM, True)))
    _hear_idle(again.engine, "a", Optional[UInt64](0))
    assert_true(books_memory_by_curve(again.engine, host("a")))
    host_gone(again.engine, host("a"))
    host_up(again.engine, host("a"), _uncapped(ROOM, True), at(0))
    assert_false(books_memory_by_curve(again.engine, host("a")))
    _hear_idle(again.engine, "a", Optional[UInt64](0))
    assert_true(books_memory_by_curve(again.engine, host("a")))


# Asserts that a reading of 66 GB outside the jobs refuses a job that fits beside the jobs and the
# host term alone: on a host of 66 GB and 35 GiB, idle, ten queued jobs are taken nine at a time
# when it holds nothing outside its jobs (90 GiB of curves within 96.5 GiB), and three when it
# holds 66 GB (30 GiB beside the 66 GB); the fourth is refused as `memory-curve` with the sum at
# 66 GB and 30 GiB, its 10 GiB and the host's memory, and the sum holds the 66 GB at every offset,
# past the jobs and past the fade. Catches a sum that leaves the memory outside the jobs out,
# which booked a host's whole memory to its jobs while its storage service and system held 66 GB
# of it, and a figure faded like the host term.
def test_a_66_gb_nonjob_reading_refuses_a_job_that_fits_beside_the_jobs_alone() raises:
    var memory = SEEN + 35 * GIB
    var w = _engine_over(_one_host(_uncapped(memory, True)))
    _hear_idle(w.engine, "a", Optional[UInt64](0))
    assert_equal(_take(w, 10, memory), 9)

    var full = _engine_over(_one_host(_uncapped(memory, True)))
    _hear_idle(full.engine, "a", Optional[UInt64](SEEN))
    assert_equal(_take(full, 10, memory), 3)
    assert_refusal(memory_refusal(full.engine, "a"), _refusal("job-04", SEEN + 3 * PEAK, PEAK, memory))
    var held = charged(full.engine, "a")
    assert_equal(held.nonjob(), SEEN)
    assert_equal(held.total_at(0), SEEN + 3 * PEAK)
    assert_equal(held.total_at(20_000), SEEN + 3 * GIB)
    assert_equal(held.total_at(3_600_000), SEEN)


# Asserts that an idle host holding 66 GB outside its jobs takes a job whose curve fits within its
# memory less the 66 GB and refuses one that does not: offered 66 GB and 10 GiB it takes one of
# two queued jobs (its sum then exactly its memory) and refuses the second with the sum at its
# memory; offered a byte less it takes none and refuses the first with the sum at the 66 GB alone,
# its 10 GiB and that limit. Catches the boundary taken the wrong way and an idle host's own
# memory left out of its sum.
def test_an_idle_host_holding_66_gb_outside_its_jobs_takes_a_job_within_its_memory_less_that() raises:
    var memory = SEEN + PEAK
    var w = _engine_over(_one_host(_uncapped(memory, True)))
    _hear_idle(w.engine, "a", Optional[UInt64](SEEN))
    assert_equal(_take(w, 2, memory), 1)
    assert_equal(charged(w.engine, "a").total_at(0), memory)
    assert_refusal(memory_refusal(w.engine, "a"), _refusal("job-02", memory, PEAK, memory))

    var less = _engine_over(_one_host(_uncapped(memory - 1, True)))
    _hear_idle(less.engine, "a", Optional[UInt64](SEEN))
    assert_equal(_take(less, 2, memory - 1), 0)
    assert_refusal(memory_refusal(less.engine, "a"), _refusal("job-01", SEEN, PEAK, memory - 1))


# Asserts that `N` is counted once, beside the host term and not in it: a host running one job of
# `compile` 30 s old (1 GiB for its next 30 s), read 1 s before the walk to have held 4 GiB in its
# jobs and 20 GiB outside them, has the sum 24 GiB now (the job's 1 GiB, the host term's 3 GiB,
# the 20 GiB), a correction of 3 GiB (the host term alone), 20 GiB from 62 s on (the job ended,
# the fade gone, the 20 GiB held), no `L`, and holds the 4 GiB of the jobs' reading where the
# recorder and the stored prediction read it. The same host read by the whole host's non-file
# memory (30 GiB, 2 GiB in swap, no figure of its jobs) with the 20 GiB beside it is charged no
# `N`: its sum now is the 32 GiB its reading holds. Catches `N` taken into the host term (faded,
# or netted from the reading), counted twice beside a whole-host reading, and left in what the
# jobs' readings are compared with.
def test_the_nonjob_figure_is_counted_once_beside_the_host_term() raises:
    for trial in range(2):
        var reading = _load(1, 24 * GIB, Optional[UInt64](4 * GIB), Optional[UInt64](20 * GIB))
        var nonjob = 20 * GIB
        if trial == 1:
            reading = _load(1, 30 * GIB, Optional[UInt64](), Optional[UInt64](20 * GIB))
            reading.host_swap_used_bytes = 2 * GIB
            nonjob = 0
        var w = _engine_over(_one_host(_uncapped(100 * GIB, True)))
        var model = queued_of(w.tables, "model", "compile")
        var flat = flat_of("compile", 100 * GIB)
        _ = running(w.engine, "a", "run-1", Optional[JobRecord](model^), flat, Optional[UInt64](30_000))
        heard(w.engine, host("a"), Optional[NodeLoad](reading^), at(NOW_MS - 1_000))
        var open = open_of(offer_a(Optional[UInt64](100 * GIB)))
        _ = walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)
        var held = charged(w.engine, "a")
        assert_equal(held.nonjob(), nonjob)
        assert_equal(held.leases(), UInt64(0))
        if nonjob == 0:
            assert_equal(held.total_at(0), 32 * GIB)
            continue
        assert_equal(held.total_at(0), 24 * GIB)
        assert_equal(held.correction_at(0), Int64(3 * GIB))
        assert_equal(held.total_at(62_000), 20 * GIB)
        assert_equal(held.held_at(0), 4 * GIB)
        assert_equal(held.held_at(62_000), UInt64(0))
        assert_equal(held.projected()[0], 4 * GIB)


comptime FARM_MEMTOTAL: UInt64 = 263_974_932 * 1024
"""A farm node's `MemTotal` in bytes (251.7 GiB)."""
comptime FARM_SLICE_CAP: UInt64 = 229_763_780_608
"""The `memory.max` the package's former `MemoryMax=85%` gave such a node's jobs' slice (214.0 GiB). The package sets no such limit any longer."""
comptime FARM_NONJOB: UInt64 = 27 * GIB
"""What a farm node was measured to hold outside its jobs at a host-wide OOM."""


# Asserts how much more job memory a farm node admits once its jobs' slice has no limit, against
# the same node with the slice capped at 85% of its memory, at the default
# `memory_schedulable_percent` of 100. By curve: capped, the node offers the cap and is charged
# no `N`, so its jobs may hold the cap, 229763780608 bytes (21 jobs of `compile`, refused at the
# 22nd with the sum at 210 GiB); uncapped and swap-backed, it offers its `MemTotal` and is charged
# the 27 GiB it holds outside its jobs, so its jobs may hold 241319301120 bytes (22 jobs, refused
# at the 23rd with the sum at 27 GiB and 220 GiB): 11555520512 bytes (10.76 GiB) more, which is
# `MemTotal` less the cap less `N`, and less, not more, where `N` is above the 15% the cap left
# (66 GB outside the jobs: 19 jobs). By the flat test (curves off): the node offered its
# `MemTotal` books 20 jobs of 12.25 GiB flat, 245 GiB, where offered the cap it booked 17, 208.25
# GiB. Catches a change of the jobs' room on this change's hosts that the pull request does not
# state, and `N` charged on a capped host or left out of an uncapped one.
def test_a_farm_node_without_the_slices_cap_admits_its_memory_less_what_it_holds_outside_its_jobs() raises:
    var capped = _engine_over(_one_host(capped_shape(88_000, FARM_SLICE_CAP)))
    _hear_idle(capped.engine, "a", Optional[UInt64](FARM_NONJOB))
    assert_equal(_take(capped, 30, FARM_SLICE_CAP), 21)
    assert_equal(charged(capped.engine, "a").nonjob(), UInt64(0))
    assert_refusal(memory_refusal(capped.engine, "a"), _refusal("job-22", 21 * PEAK, PEAK, FARM_SLICE_CAP))

    var open = _engine_over(_one_host(_uncapped(FARM_MEMTOTAL, True)))
    _hear_idle(open.engine, "a", Optional[UInt64](FARM_NONJOB))
    assert_equal(_take(open, 30, FARM_MEMTOTAL), 22)
    assert_equal(charged(open.engine, "a").nonjob(), FARM_NONJOB)
    assert_refusal(
        memory_refusal(open.engine, "a"), _refusal("job-23", FARM_NONJOB + 22 * PEAK, PEAK, FARM_MEMTOTAL)
    )
    assert_equal(FARM_MEMTOTAL - FARM_NONJOB, UInt64(241_319_301_120))
    assert_equal((FARM_MEMTOTAL - FARM_NONJOB) - FARM_SLICE_CAP, UInt64(11_555_520_512))

    var heavy = _engine_over(_one_host(_uncapped(FARM_MEMTOTAL, True)))
    _hear_idle(heavy.engine, "a", Optional[UInt64](SEEN))
    assert_equal(_take(heavy, 30, FARM_MEMTOTAL), 19)

    var flat = flat_of("compile", FARM_MEMTOTAL)
    assert_equal(flat, 12 * GIB + GIB // 4)
    for trial in range(2):
        var memory = FARM_MEMTOTAL if trial == 0 else FARM_SLICE_CAP
        var booked = 20 if trial == 0 else 17
        var w = world(Curves.Off, CurveSettings(), names_of("a"), memory)
        assert_equal(_take(w, 30, memory), booked, String(memory))


def main() raises:
    test_a_swap_backed_host_with_no_cap_that_reports_its_nonjob_memory_is_judged_by_curve()
    test_a_host_whose_agent_does_not_report_its_nonjob_memory_keeps_the_rule_before_it()
    test_a_66_gb_nonjob_reading_refuses_a_job_that_fits_beside_the_jobs_alone()
    test_an_idle_host_holding_66_gb_outside_its_jobs_takes_a_job_within_its_memory_less_that()
    test_the_nonjob_figure_is_counted_once_beside_the_host_term()
    test_a_farm_node_without_the_slices_cap_admits_its_memory_less_what_it_holds_outside_its_jobs()
    print("test_memory_nonjob: PASS")
