# =============================================================================
# test_memory_switch.mojo: which hosts the walk judges by the memory sum and which
# it refuses for want of swap: a judged host whose agent's last hello reported
# swap (`swap-bytes`, more than 0) and zswap on (`zswap`), or a Mac's compressor
# and swap active (`compressor` `true`), takes the memory sum; a judged host whose
# hello said neither has no sum, and every queued job is refused there as
# `memory-no-swap` with the facts the hello stated. The rig is the memory sum's
# own (`testing_memory.mojo`): `compile` holds 10 GiB for 20 s and then 1 GiB to
# its 60th second in each of its 24 runs, which all weigh alike, so its curve from
# age 0 is 10 GiB for 20 s and 1 GiB for 40.
#
# The port of crates/js-sched-placer/src/memory_switch_tests.rs.
#
# Differences from Rust:
#
#   - Facts are `List[Tuple[String, String]]`; a host's held figures are a `_Held`
#     and a walk's answer a `_Placed`.
#   - The refusal for want of swap is read by `no_swap_of`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import COMPRESSOR, FLAG_SET, SWAP_BYTES, ZSWAP
from js_jobs import AllocationRecord, Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_curve import shaped
from js_placer.engine_curve_walk import begin_curve_walk
from js_placer.engine_hosts import host_up
from js_placer.engine_memory import jobs_memory_heard, memory_start
from js_placer.engine_predict import take_refused
from js_placer.job_walk import reservation
from js_placer.memory_charge import HostCharge
from js_placer.room import Room
from js_placer.sizes_base import bounds_of, day_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean_on import set_bounds
from js_placer.sizes_on import sized
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run_at, queued_of, run_booking
from js_placer.testing_engine import unswapped_shape
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    ROOM,
    assert_list,
    bytes_list,
    charge,
    flat_of,
    hear,
    ms_list,
    naming,
    names_of,
    offer_a,
    offer_ab,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_placer.sizes_observe_on import observe
from js_placer.walker import walker
from js_sched import RefusalKind
from js_sched.ordered import OrderedMap
from js_sizing import GIB
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched import FarmTime

comptime NOW_MS: UInt64 = 5_000_000
comptime SWAP = "68719476736"
"""The swap the farm's nodes have: a 64 GiB file."""
comptime NO_FACTS = "swap-bytes=none zswap=none compressor=none"
"""The swap facts of a hello that states none, as a `memory-no-swap` refusal says them."""


def _fact(key: String, value: String) -> Tuple[String, String]:
    return Tuple[String, String](key, value)


def _none() -> List[Tuple[String, String]]:
    return List[Tuple[String, String]]()


def _swapped() -> List[Tuple[String, String]]:
    # The facts of a host with a 64 GiB swap file and zswap on.
    var out = List[Tuple[String, String]]()
    out.append(_fact(String(SWAP_BYTES), SWAP))
    out.append(_fact(String(ZSWAP), String(FLAG_SET)))
    return out^


def _shape_with(facts: List[Tuple[String, String]]) raises -> Shape:
    # A host of `BIG` whose agent reports its memory cap and `facts` beside it: with no facts, a host that reports no swap.
    var unswapped = unswapped_shape(88_000, BIG)
    var caps = unswapped.capabilities()
    for fact in facts:
        _ = caps.insert(fact[0], fact[1])
    return Shape.new(Resources.new(88_000, BIG, 0, Optional[String]()), caps^)


def _mac_shape(compressor: String) raises -> Shape:
    # A Mac of `BIG`: its agent reports the compressor as `compressor` and no memory cap.
    var caps = TextMap()
    _ = caps.insert("arch", "aarch64")
    _ = caps.insert(String(COMPRESSOR), compressor)
    return Shape.new(Resources.new(88_000, BIG, 0, Optional[String]()), caps^)


def _hello(mut engine: Engine, on: String, facts: List[Tuple[String, String]]) raises:
    # Host `on` says hello again reporting `facts` (none: no swap) beside its memory cap.
    host_up(engine, host(on), _shape_with(facts), at(0))


struct _Held(Copyable, Movable):
    # What a host's sum shows of its jobs: what they alone hold at offsets 0, 19 999, 20 000, 59 999 and 60 000 ms and at the end of time, and what the readings add at offset 0.
    var jobs: List[UInt64]
    var correction: Int64

    def __init__(out self, var jobs: List[UInt64], correction: Int64):
        self.jobs = jobs^
        self.correction = correction


def _held_of(held: HostCharge) -> _Held:
    var jobs = List[UInt64]()
    var offsets = List[UInt64]()
    offsets.append(0)
    offsets.append(19_999)
    offsets.append(20_000)
    offsets.append(59_999)
    offsets.append(60_000)
    offsets.append(UInt64(1) << 40)
    for ms in offsets:
        jobs.append(UInt64(Int128(held.total_at(ms)) - Int128(held.correction_at(ms))))
    return _Held(jobs^, held.correction_at(0))


def _same(got: Optional[_Held], jobs: List[UInt64], correction: Int64, label: String) raises:
    assert_true(Bool(got), label)
    var held = got.value().copy()
    assert_equal(len(held.jobs), len(jobs), label)
    for n in range(len(jobs)):
        assert_equal(held.jobs[n], jobs[n], label + " at " + String(n))
    assert_equal(held.correction, correction, label)


def _same_jobs(got: Optional[_Held], jobs: List[UInt64], label: String) raises:
    assert_true(Bool(got), label)
    var held = got.value().copy()
    assert_equal(len(held.jobs), len(jobs), label)
    for n in range(len(jobs)):
        assert_equal(held.jobs[n], jobs[n], label + " at " + String(n))


def _gibs(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v * GIB)
    return out^


def _compile_new() -> List[UInt64]:
    # What a job of `compile` that just started holds at the offsets of `_Held`: 10 GiB for 20 s, 1 GiB to the 60th second and nothing after.
    return _gibs(10, 10, 1, 1, 0, 0)


def _mean_charged() -> List[UInt64]:
    # What `a` or `b` of `_charges_of` holds when it takes the sum: a job of `compile` that just started (10 GiB for 20 s, 1 GiB to 60 s), a job that named 3 GiB for its life, a job of nothing that ran in the reading.
    return _gibs(13, 13, 4, 4, 3, 3)


def _keeper(mut engine: Engine, on: String) raises:
    # Host `on` runs `keeper-<on>`, a job of nothing that started 100 s before `NOW_MS`, so before any reading the tests take: a job that ran in the reading, so the reading counts in full as the host's term.
    _ = running(engine, on, "keeper-" + on, Optional[JobRecord](), 0, Optional[UInt64](100_000))


struct _Pair(Movable):
    var a: Optional[_Held]
    var b: Optional[_Held]

    def __init__(out self, var a: Optional[_Held], var b: Optional[_Held]):
        self.a = a^
        self.b = b^


def _charges_of(curves: Curves, shape_a: Shape, shape_b: Shape) raises -> _Pair:
    # An engine in mode `curves` over hosts `a` and `b`, both named for memory, saying hello as the shapes, each running a job of `compile` that started at `NOW_MS`, one that named 3 GiB and a keeper, and each read 1 s before `NOW_MS` at 1 GiB in use. The sums of `a` and `b` as a walk at `NOW_MS` that places nothing finds them.
    var w = world(curves, naming(names_of("a", "b")), names_of("a", "b"), BIG)
    var model = queued_of(w.tables, "model", "compile")
    var flat = flat_of("compile", BIG)
    var names = names_of("a", "b")
    for n in range(2):
        var on = names[n]
        host_up(w.engine, host(on), shape_a if n == 0 else shape_b, at(0))
        _keeper(w.engine, on)
        _ = running(w.engine, on, "new-" + on, Optional[JobRecord](model.copy()), flat, Optional[UInt64](0))
        _ = running(w.engine, on, "named-" + on, Optional[JobRecord](), 3 * GIB, Optional[UInt64](0))
        hear(w.engine, on, 1, GIB, NOW_MS - 1_000)
    var open = open_of(offer_ab(Optional[UInt64](ROOM), Optional[UInt64](ROOM)))
    assert_equal(len(walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)), 0)
    var a = Optional[_Held]()
    var b = Optional[_Held]()
    var held_a = charge(w.engine, "a")
    if held_a:
        a = Optional[_Held](_held_of(held_a.value()))
    var held_b = charge(w.engine, "b")
    if held_b:
        b = Optional[_Held](_held_of(held_b.value()))
    return _Pair(a^, b^)


def _charges(curves: Curves, facts_a: List[Tuple[String, String]], facts_b: List[Tuple[String, String]]) raises -> _Pair:
    # `_charges_of` for Linux hosts reporting `facts_a` and `facts_b`.
    return _charges_of(curves, _shape_with(facts_a), _shape_with(facts_b))


# Asserts a judged host whose agent reports a 64 GiB swap file and zswap on has the memory sum: on
# `a` and on `b` alike, a `compile` job that just started adds its curve, 10 GiB for 20 s and 1
# GiB for 40 with no margin, and a job that named 3 GiB adds 3 GiB for its life, each compared
# whole, beside a job of nothing that ran in the reading, so the reading's 1 GiB counts in full.
# Catches a host that reports both facts charged by anything but its curves, or kept out of the
# walk's sums.
def test_a_judged_host_reporting_swap_and_zswap_takes_the_memory_sum() raises:
    var got = _charges(Curves.On, _swapped(), _swapped())
    _same(got.a, _mean_charged(), Int64(GIB), "a")
    _same(got.b, _mean_charged(), Int64(GIB), "b")


struct _Placed(Movable):
    var placed: List[String]
    var curve: Optional[MemoryRefusal]
    var no_swap_count: Optional[UInt64]
    var no_swap_job: String
    var no_swap_facts: String

    def __init__(
        out self,
        var placed: List[String],
        var curve: Optional[MemoryRefusal],
        no_swap_count: Optional[UInt64],
        var job: String,
        var facts: String,
    ):
        self.placed = placed^
        self.curve = curve^
        self.no_swap_count = no_swap_count
        self.no_swap_job = job^
        self.no_swap_facts = facts^


def _placed_as(curves: Curves, shape: Shape, queued: List[String]) raises -> _Placed:
    # The jobs of `queued` a walk over host `a` alone, saying hello as `shape`, running a keeper and read 9 GiB in use, places under `curves`, the `memory-curve` refusal of `a` and its refusal for want of swap.
    var w = world(curves, naming(names_of("a")), names_of("a"), BIG)
    host_up(w.engine, host("a"), shape, at(0))
    _keeper(w.engine, "a")
    var jobs = List[JobRecord]()
    for id in queued:
        jobs.append(queued_of(w.tables, id, "compile"))
    hear(w.engine, "a", 1, 9 * GIB, NOW_MS - 1_000)
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var decided = walk(w.engine, jobs, open, List[Tuple[String, Booked]](), NOW_MS)
    var refused = take_refused(w.engine)
    var curve = Optional[MemoryRefusal]()
    var latest = refused.latest(host("a"), RefusalKind.MemoryCurve)
    if latest:
        var found = latest.take()
        curve = Optional[MemoryRefusal](
            MemoryRefusal(
                String(found.job.as_str()), found.refusal.counted, found.refusal.new, found.refusal.limit, 0, 0
            )
        )
    var no_swap = refused.no_swap_of(host("a"))
    if no_swap:
        var tally = no_swap.take()
        return _Placed(
            placed_on(decided), curve^, Optional[UInt64](tally.count), String(tally.job.as_str()), tally.facts
        )
    return _Placed(placed_on(decided), curve^, Optional[UInt64](), String(), String())


def _placed(facts: List[Tuple[String, String]], queued: List[String]) raises -> _Placed:
    # `_placed_as` for a Linux host reporting `facts`.
    return _placed_as(Curves.On, _shape_with(facts), queued)


def _ids(*ids: String) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(String(id))
    return out^


def _assert_no_swap(got: _Placed, job: String, facts: String, label: String) raises:
    assert_true(Bool(got.no_swap_count), label)
    assert_equal(got.no_swap_count.value(), UInt64(1), label)
    assert_equal(got.no_swap_job, job, label)
    assert_equal(got.no_swap_facts, facts, label)


# Asserts a judged host that reports no swap is refused for memory and has no sum: `b`, named for
# memory and capped, whose hello states neither swap nor zswap, has no sum in the walk (`a`,
# reporting both, keeps its sum), and a walk of a queued job over a host like it places nothing,
# books no `memory-curve` refusal, and counts 1 refusal for want of swap, of job `c-1`, with the
# facts text `swap-bytes=none zswap=none compressor=none`. Catches a host that reports no swap
# summed by any terms, or its jobs placed on it.
def test_a_judged_host_that_reports_no_swap_is_refused_for_memory_and_has_no_sum() raises:
    var got = _charges(Curves.On, _swapped(), _none())
    _same(got.a, _mean_charged(), Int64(GIB), "a")
    assert_false(Bool(got.b))
    var seen = _placed(_none(), _ids("c-1"))
    assert_equal(len(seen.placed), 0)
    assert_false(Bool(seen.curve))
    _assert_no_swap(seen, "c-1", NO_FACTS, "no facts")


# Asserts a host has a sum only when it reports both facts, swap of more than 0 bytes and
# zswap on, and refused for want of swap on any half, with the facts it stated said exactly:
# swap alone, zswap alone, no swap with zswap on, swap with zswap reported as `false`, and a swap
# size that is no number each leave `a` with no sum, every queued job refused there as
# `memory-no-swap` with those facts and none placed. Under `shadow`, which judges no host's
# memory, the same hellos refuse nothing. Catches a switch on half the facts, a host with no
# swap to take what the jobs hold beyond their charge that is charged, wrong facts text, and a
# refusal under `shadow`.
def test_a_judged_host_with_half_the_swap_facts_is_refused_with_the_facts_it_stated() raises:
    for trial in range(5):
        var facts = List[Tuple[String, String]]()
        var text = String()
        if trial == 0:
            facts.append(_fact(String(SWAP_BYTES), SWAP))
            text = "swap-bytes=68719476736 zswap=none compressor=none"
        elif trial == 1:
            facts.append(_fact(String(ZSWAP), String(FLAG_SET)))
            text = "swap-bytes=none zswap=true compressor=none"
        elif trial == 2:
            facts.append(_fact(String(SWAP_BYTES), "0"))
            facts.append(_fact(String(ZSWAP), String(FLAG_SET)))
            text = "swap-bytes=0 zswap=true compressor=none"
        elif trial == 3:
            facts.append(_fact(String(SWAP_BYTES), SWAP))
            facts.append(_fact(String(ZSWAP), "false"))
            text = "swap-bytes=68719476736 zswap=false compressor=none"
        else:
            facts.append(_fact(String(SWAP_BYTES), "lots"))
            facts.append(_fact(String(ZSWAP), String(FLAG_SET)))
            text = "swap-bytes=lots zswap=true compressor=none"
        var label = "case " + String(trial)
        var got = _charges(Curves.On, facts, _swapped())
        assert_false(Bool(got.a), label)
        var seen = _placed(facts, _ids("c-1"))
        assert_equal(len(seen.placed), 0, label)
        assert_false(Bool(seen.curve), label)
        _assert_no_swap(seen, "c-1", text, label)
        var under = _placed_as(Curves.Shadow, _shape_with(facts), _ids("c-1"))
        assert_false(Bool(under.no_swap_count), label)
    var shadow = _charges(Curves.Shadow, _none(), _none())
    _same(shadow.a, _mean_charged(), Int64(GIB), "shadow a")
    _same(shadow.b, _mean_charged(), Int64(GIB), "shadow b")


# Asserts how one node is taken back: `a` reports both facts and a walk sums its job by its
# curve; its agent says hello again with neither (its swap turned off, or the release before) and
# the next walk gives it no sum and refuses a queued job there as `memory-no-swap` with
# `swap-bytes=none zswap=none compressor=none`; it reports both again and the walk after sums
# its job by its curve again. Catches a host held to the sum, or the refusal, of an earlier hello.
def test_a_host_that_stops_reporting_swap_is_refused_from_the_next_walk_and_summed_again() raises:
    var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
    var model = queued_of(w.tables, "model", "compile")
    var flat = flat_of("compile", BIG)
    _ = running(w.engine, "a", "new", Optional[JobRecord](model^), flat, Optional[UInt64](0))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))

    _hello(w.engine, "a", _swapped())
    hear(w.engine, "a", 1, GIB, NOW_MS - 1_000)
    assert_equal(len(walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)), 0)
    _same_jobs(_held_option(w.engine), _compile_new(), "swapped")

    _hello(w.engine, "a", _none())
    hear(w.engine, "a", 1, GIB, NOW_MS - 1_000)
    assert_equal(len(walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)), 0)
    assert_false(Bool(charge(w.engine, "a")))
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "c-1", "compile"))
    assert_equal(len(walk(w.engine, queued, open, List[Tuple[String, Booked]](), NOW_MS)), 0)
    var tally = take_refused(w.engine).no_swap_of(host("a")).value().copy()
    assert_equal(tally.count, UInt64(1))
    assert_equal(String(tally.job.as_str()), "c-1")
    assert_equal(tally.facts, NO_FACTS)

    _hello(w.engine, "a", _swapped())
    hear(w.engine, "a", 1, GIB, NOW_MS - 1_000)
    assert_equal(len(walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)), 0)
    _same_jobs(_held_option(w.engine), _compile_new(), "swapped again")


def _held_option(engine: Engine) raises -> Optional[_Held]:
    var found = charge(engine, "a")
    if found:
        return Optional[_Held](_held_of(found.value()))
    return Optional[_Held]()


# Asserts a queued job is tested by its curve on a host that takes the sum, and the walk counts
# what it placed there by the same curve from age 0: `a`, held to 20 GiB and read at 9 GiB, takes
# `c-1` (9 GiB and its 10 GiB peak is 19 GiB) and refuses `c-2` at offset 0 as `memory-curve`,
# counting 19 GiB and adding 10 GiB, with no refusal for want of swap. Catches a queued job
# tested by a curve with a margin or a cap, and a placement added to the host's sum by any curve
# but its own.
def test_a_queued_job_is_tested_by_its_curve_and_counted_by_it_once_placed() raises:
    var seen = _placed(_swapped(), _ids("c-1", "c-2"))
    assert_equal(len(seen.placed), 1)
    assert_equal(seen.placed[0], "c-1@a")
    assert_true(Bool(seen.curve), "c-2 is refused as memory-curve")
    var found = seen.curve.value().copy()
    assert_equal(found.job, "c-2")
    assert_equal(found.counted, 19 * GIB)
    assert_equal(found.new, 10 * GIB)
    assert_equal(found.limit, ROOM)
    assert_false(Bool(seen.no_swap_count))


# Asserts a host that takes the sum has no class live floor: `long` holds 1 GiB for 320 s (8 s a
# point) in each of its 24 runs; a job of it 10 s old runs on `a` and one 200 s old runs on `b`
# and reports holding 50 GiB. Both report swap and zswap. On `a` the young job is 1 GiB for its
# next 310 s and nothing after, though its older class-mate holds 50 GiB; on `b` the old job is
# its own report, 50 GiB, to the end of its curve, 120 s from now, and nothing after. Catches a
# class floor kept on a host that takes the sum, and a report that does not last to its job's
# predicted end.
def test_a_host_that_takes_the_sum_charges_no_class_floor() raises:
    var names = names_of("a", "b")
    var w = world(Curves.On, naming(names), names, BIG)
    var points = List[UInt32]()
    for _ in range(40):
        points.append(1_024)
    for n in range(24):
        var id = "long-" + (String("0") if n < 10 else String("")) + String(n)
        var job = memory_run_at(w.tables, id, "long", 8, points)
        assert_true(observe(w.engine.sizes, job, run_booking()), id)
    _hello(w.engine, "a", _swapped())
    _hello(w.engine, "b", _swapped())
    var model = queued_of(w.tables, "model", "long")
    var flat = flat_of("compile", BIG)
    _ = running(w.engine, "a", "young-a", Optional[JobRecord](model.copy()), flat, Optional[UInt64](10_000))
    _ = running(w.engine, "b", "old", Optional[JobRecord](model^), flat, Optional[UInt64](200_000))
    var held = OrderedMap[String, UInt64]()
    held.insert(String("old"), 50 * GIB)
    jobs_memory_heard(w.engine, host("b"), held, at(NOW_MS - 1_000))
    for on in names:
        hear(w.engine, on, 1, GIB, NOW_MS - 1_000)
    var open = open_of(offer_ab(Optional[UInt64](ROOM), Optional[UInt64](BIG)))
    assert_equal(len(walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)), 0)
    var on_a = charge(w.engine, "a").value().copy()
    var young = JobId.parse("young-a")
    assert_equal(on_a.job_at(young, 0).value(), GIB)
    assert_equal(on_a.job_at(young, 309_999).value(), GIB)
    assert_equal(on_a.job_at(young, 310_000).value(), UInt64(0))
    var on_b = charge(w.engine, "b").value().copy()
    var old = JobId.parse("old")
    assert_equal(on_b.job_at(old, 0).value(), 50 * GIB)
    assert_equal(on_b.job_at(old, 119_999).value(), 50 * GIB)
    assert_equal(on_b.job_at(old, 120_000).value(), UInt64(0))


struct _Reserved(Movable):
    var start_a: Optional[UInt64]
    var start_b: Optional[UInt64]
    var held: List[Tuple[HostId, UInt64]]

    def __init__(out self, start_a: Optional[UInt64], start_b: Optional[UInt64], var held: List[Tuple[HostId, UInt64]]):
        self.start_a = start_a
        self.start_b = start_b
        self.held = held^


def _reserved(shape_a: Shape, shape_b: Shape, used_a: UInt64, used_b: UInt64) raises -> _Reserved:
    # What a queued job of `compile` holds when it waits for hosts `a` and `b`, both named for memory and held to 20 GiB, `a` and `b` saying hello as the shapes and read at the `used` GiB: the starts of its memory there, in milliseconds from now, and the host and start it holds, each host running a keeper so its reading counts in full, as the walk's backfill asks at `NOW_MS` of the job in the form the walk offers it.
    var w = world(Curves.On, naming(names_of("a", "b")), names_of("a", "b"), BIG)
    var job = queued_of(w.tables, "c-1", "compile")
    var names = names_of("a", "b")
    for n in range(2):
        var on = names[n]
        host_up(w.engine, host(on), shape_a if n == 0 else shape_b, at(0))
        _keeper(w.engine, on)
        hear(w.engine, on, 1, (used_a if n == 0 else used_b) * GIB, NOW_MS - 1_000)
    var open = open_of(offer_ab(Optional[UInt64](ROOM), Optional[UInt64](ROOM)))
    w.engine.set_room(Room.of(open, List[AllocationRecord]()))
    var a = host("a")
    var b = host("b")
    var hosts = List[HostId]()
    hosts.append(a.copy())
    hosts.append(b.copy())
    var now = at(NOW_MS)
    var queued = List[JobRecord]()
    queued.append(job.copy())
    begin_curve_walk(w.engine, hosts, queued, now)
    var bounds = bounds_of(w.engine.capacities())
    set_bounds(w.engine.sizes, bounds)
    var resized = sized(w.engine.sizes, job, day_of(now))
    var maybe = walker(resized, now, w.engine.sizes.log)
    var offered = maybe.take()
    var shaped_walker = shaped(w.engine, offered^, job, now)
    var start_a = memory_start(w.engine, a, shaped_walker, 0)
    var start_b = memory_start(w.engine, b, shaped_walker, 0)
    var held = reservation(w.engine, shaped_walker, hosts, False)
    return _Reserved(start_a, start_b, held^)


# Asserts a job that waits holds a host that takes the sum, and has no start on a host that
# reports no swap: `compile` adds 10 GiB at its peak by its curve. With both hosts reporting swap
# and zswap, `a` read at 12 GiB does not fit it now (12 GiB and 10 GiB is over 20 GiB) but from
# 2 000 ms, where the reading has faded to 9.12 GiB, and `b` read at 9 GiB fits it from offset 0,
# so it holds `b` from 0. With `b` reporting no swap and both read at 9 GiB, `b` has no start and
# `a` fits from 0, so it holds `a` from 0; with neither reporting swap, neither host has a start.
# Catches a memory start given on a host that is refused for want of swap, a reading held at every
# offset (no start on `a`), and a reservation that holds a host with no start.
def test_a_waiting_job_holds_the_swap_backed_host_it_fits_and_no_host_without_swap_has_a_start() raises:
    var first = _reserved(_shape_with(_swapped()), _shape_with(_swapped()), 12, 9)
    assert_equal(first.start_a.value(), UInt64(2_000))
    assert_equal(first.start_b.value(), UInt64(0))
    assert_equal(len(first.held), 1)
    assert_true(first.held[0][0] == host("b"))
    assert_equal(first.held[0][1], UInt64(0))
    var second = _reserved(_shape_with(_swapped()), _shape_with(_none()), 9, 9)
    assert_equal(second.start_a.value(), UInt64(0))
    assert_false(Bool(second.start_b))
    assert_equal(len(second.held), 1)
    assert_true(second.held[0][0] == host("a"))
    assert_equal(second.held[0][1], UInt64(0))
    var third = _reserved(_shape_with(_none()), _shape_with(_none()), 9, 9)
    assert_false(Bool(third.start_a))
    assert_false(Bool(third.start_b))


# Asserts a Mac is judged by its compressor and summed like a swap-backed Linux host: `a`
# reports `compressor` `true` and no memory cap, `b` reports swap and zswap, and both have the
# same sum (the `compile` job's curve and 3 GiB for its life). A Mac that reports `compressor`
# `false` has no sum, and a queued job is refused there as `memory-no-swap` with
# `swap-bytes=none zswap=none compressor=false`. Catches a Mac not judged without a memory cap, a
# compressor on charged differently, and one off that is charged.
def test_a_mac_reporting_the_compressor_takes_the_sum_and_one_reporting_it_off_is_refused() raises:
    var on = _charges_of(Curves.On, _mac_shape("true"), _shape_with(_swapped()))
    _same(on.a, _mean_charged(), Int64(GIB), "mac on")
    _same(on.b, _mean_charged(), Int64(GIB), "linux")
    var off = _charges_of(Curves.On, _mac_shape("false"), _shape_with(_swapped()))
    assert_false(Bool(off.a))
    _same(off.b, _mean_charged(), Int64(GIB), "linux beside a mac off")
    var refused = _placed_as(Curves.On, _mac_shape("false"), _ids("c-1"))
    assert_equal(len(refused.placed), 0)
    assert_false(Bool(refused.curve))
    _assert_no_swap(refused, "c-1", "swap-bytes=none zswap=none compressor=false", "mac off")
    var placed = _placed_as(Curves.On, _mac_shape("true"), _ids("c-1"))
    assert_equal(len(placed.placed), 1)
    assert_equal(placed.placed[0], "c-1@a")
    assert_false(Bool(placed.no_swap_count))


comptime HELD_TO: UInt64 = 80 * GIB
"""The memory a host of `_farm_class` is held to: 80 GiB."""


struct _Farm(Movable):
    var now: List[UInt64]
    var most: UInt64
    var placed: List[String]

    def __init__(out self, var now: List[UInt64], most: UInt64, var placed: List[String]):
        self.now = now^
        self.most = most
        self.placed = placed^


def _farm_class() raises -> _Farm:
    # A host `a` named for memory and held to `HELD_TO`, reporting swap and zswap, that runs eleven jobs of `exec`: `big`, 200 s old and reporting 22 GiB, and `exec-00` to `exec-09`, 10 s old and reporting 5 GiB each; read at 73 GiB in use. `exec` was taught 24 runs of 320 s: four holding 22 GiB throughout and 20 holding 1.5 GiB, so its runs' 90th percentile is 22 GiB and their mean under 5 GiB; `tiny`, 24 runs holding 200 MiB. What the eleven jobs' terms add to at offsets 0, 119 999, 120 000, 309 999 and 310 000 ms, the most `a`'s sum reaches at any offset, and the jobs a walk then places of one queued job of `tiny`.
    var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
    for n in range(24):
        var tag = (String("0") if n < 10 else String("")) + String(n)
        var mib = UInt32(22_528) if n < 4 else UInt32(1_536)
        var big = List[UInt32]()
        var small = List[UInt32]()
        for _ in range(40):
            big.append(mib)
            small.append(200)
        var id = "exec-run-" + tag
        var job = memory_run_at(w.tables, id, "exec", 8, big)
        assert_true(observe(w.engine.sizes, job, run_booking()), id)
        var tiny_id = "tiny-run-" + tag
        var tiny = memory_run_at(w.tables, tiny_id, "tiny", 8, small)
        assert_true(observe(w.engine.sizes, tiny, run_booking()), tiny_id)
    _hello(w.engine, "a", _swapped())
    var model = queued_of(w.tables, "model", "exec")
    var flat = flat_of("compile", BIG)
    _ = running(w.engine, "a", "big", Optional[JobRecord](model.copy()), flat, Optional[UInt64](200_000))
    var held = OrderedMap[String, UInt64]()
    held.insert(String("big"), 22 * GIB)
    for n in range(10):
        var id = "exec-0" + String(n)
        _ = running(w.engine, "a", id, Optional[JobRecord](model.copy()), flat, Optional[UInt64](10_000))
        held.insert(id^, 5 * GIB)
    jobs_memory_heard(w.engine, host("a"), held, at(NOW_MS - 1_000))
    hear(w.engine, "a", 1, 73 * GIB, NOW_MS - 1_000)
    var open = open_of(offer_a(Optional[UInt64](HELD_TO)))
    assert_equal(len(walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)), 0)
    var charged = charge(w.engine, "a").value().copy()
    var now = List[UInt64]()
    for ms in ms_list(0, 119_999, 120_000, 309_999, 310_000):
        var sum = UInt64(0)
        for n in range(len(held)):
            sum += charged.job_at(JobId.parse(held.key_at(n)), ms).value()
        now.append(sum)
    var most = charged.peak().total
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "t-1", "tiny"))
    var decided = walk(w.engine, queued, open, List[Tuple[String, Booked]](), NOW_MS)
    return _Farm(now^, most, placed_on(decided))


# Asserts that on a host that takes the sum, a job that reports what it holds is the larger of
# its report and its class's curve until the curve ends, never its class's live floor or the
# 90th percentile of its class's runs: `exec`'s ten young jobs (a curve under 5 GiB for 310 s,
# the mean of 4 runs of 22 GiB and 20 of 1.5 GiB) reporting 5 GiB and `big` (the same curve for
# 120 s) reporting 22 GiB add to 72 GiB at offsets 0 and 119 999 ms, to 50 GiB from 120 000 ms,
# where `big`'s curve ends, to 309 999 ms and to 0 from 310 000 ms, and the sum is 73 GiB at
# offset 0 with the reading's 1 GiB and at no offset more, though `big`, in its tail at 22 GiB,
# is the class's live floor for the young jobs' tails, and the class's 90th percentile is 22
# GiB. So a queued job of `tiny` (200 MiB by its curve) is placed, as the reading (73 GiB of
# 80) and the sum allow. Catches the class floor or the curve's 90th percentile setting a
# reported job's figure, a report that fades to the curve (well under 72 GiB at 119 999 ms),
# and a report held past its job's curve end.
def test_on_a_host_with_swap_a_reported_job_is_its_report_to_its_curve_s_end_not_the_class_floor() raises:
    var got = _farm_class()
    assert_list(got.now, bytes_list(72 * GIB, 72 * GIB, 50 * GIB, 50 * GIB, 0))
    assert_equal(got.most, 73 * GIB)
    assert_equal(len(got.placed), 1)
    assert_equal(got.placed[0], "t-1@a")


def main() raises:
    test_a_judged_host_reporting_swap_and_zswap_takes_the_memory_sum()
    test_a_judged_host_that_reports_no_swap_is_refused_for_memory_and_has_no_sum()
    test_a_judged_host_with_half_the_swap_facts_is_refused_with_the_facts_it_stated()
    test_a_host_that_stops_reporting_swap_is_refused_from_the_next_walk_and_summed_again()
    test_a_queued_job_is_tested_by_its_curve_and_counted_by_it_once_placed()
    test_a_host_that_takes_the_sum_charges_no_class_floor()
    test_a_waiting_job_holds_the_swap_backed_host_it_fits_and_no_host_without_swap_has_a_start()
    test_a_mac_reporting_the_compressor_takes_the_sum_and_one_reporting_it_off_is_refused()
    test_on_a_host_with_swap_a_reported_job_is_its_report_to_its_curve_s_end_not_the_class_floor()
    print("test_memory_switch: PASS")
