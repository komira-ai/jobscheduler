# =============================================================================
# test_memory_cap.mojo: which hosts the walk judges by memory curve under
# `--placement-curves on`: a host whose agent reports a memory cap on its jobs'
# slice (`memory-cap-bytes`) at or below the memory the host offers, and a Mac
# whose agent reports macOS's compressor (`compressor`, `true` or `false`). Every
# other host keeps the flat memory test of the room and the scheduler's flat
# memory guard, whatever the curve mode. A judged host is charged by curve when a
# swap backs it (swap and zswap on a Linux host, the compressor on a Mac) and
# refuses every queued job as `memory-no-swap` when not.
#
# The port of crates/js-sched-placer/src/memory_cap_tests.rs. The class `compile`
# is taught 64 runs of 60 s: 60 hold 8400 MiB throughout, and 4 (the 20th, 30th,
# 40th and 50th) hold 8400 MiB for 30 s and 40 000 MiB for the 30 s after. Its
# flat booking is 47 GiB; a new job is charged 8400 MiB for its first 30 s, a
# little under 10 400 MiB for the 30 s after, and nothing after. Every host has 88
# cores and 243 GiB, the room holds it to all of it, and it is heard 1 s before the
# walk to hold 1 GiB.
#
# Differences from Rust:
#
#   - A tuple argument is separate arguments, in order; a host's cap is an
#     `Optional[String]`.
#   - How many jobs each host took is `_Taken`, a list of host names and counts.
#   - The cases of a loop are checked by `_judged`, which names the case in its
#     failure message.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import COMPRESSOR, FLAG_SET, MEMORY_CAP_BYTES, SWAP_BYTES, ZSWAP
from js_jobs import AllocationRecord, Booked, Capacity, JobRecord
from js_placer.curves import CurveSettings
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import host_up
from js_placer.engine_memory import (
    books_memory_by_curve,
    judges_memory,
    queued_memory,
    refuses_unswapped,
    reports_compressor,
)
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run, queued_of, run_booking
from js_placer.testing_memory import charge, hear, held_mib
from js_sched import RefusalKind
from js_sched.ordered import OrderedMap
from js_sched.headroom import MemoryPercent
from js_sizing import GIB, MIB
from js_types import HostId, Resources, Shape, TextMap

comptime NOW_MS: UInt64 = 5_000_000
"""The farm time of the walks, in milliseconds."""
comptime HOST: UInt64 = 243 * GIB
"""The memory of every host."""
comptime FLAT: UInt64 = 47 * GIB
"""What a queued job of `compile` books flat: 40 000 MiB with the margin."""
comptime FIRST: UInt64 = 8_400 * MIB
"""What a new job of `compile` is charged for its first 30 s."""
comptime CURVE: UInt64 = 10_600 * MIB
"""The most a new job of `compile` is charged at any point: a bound the figure stays under."""
comptime WHOLE: UInt64 = 251_388_604_416
"""The memory of a production Linux host as its agent reports it, whole."""
comptime CUT: UInt64 = 226_249_743_974
"""What the pool's 90% books of `WHOLE`, rounded down."""


def _capped() -> Optional[String]:
    # The cap of a host whose jobs' slice is capped at its whole memory.
    return Optional[String](String(HOST))


def _shape(memory: UInt64, cap: Optional[String]) raises -> Shape:
    # A host of 88 cores and `memory` whose agent reports `cap` as its memory cap (none: no cap), and a swap with zswap on.
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert(String(SWAP_BYTES), String(64 * GIB))
    _ = caps.insert(String(ZSWAP), String(FLAG_SET))
    if cap:
        _ = caps.insert(String(MEMORY_CAP_BYTES), cap.value())
    return Shape.new(Resources.new(88_000, memory, 0, Optional[String]()), caps^)


def _mac_shape(compressor: Optional[String]) raises -> Shape:
    # A Mac of 88 cores and `HOST` whose agent reports no memory cap and, as `compressor`, whether macOS's compressor and swap are active (none: it reports nothing of them).
    var caps = TextMap()
    _ = caps.insert("os", "macos")
    _ = caps.insert("arch", "arm64")
    if compressor:
        _ = caps.insert(String(COMPRESSOR), compressor.value())
    return Shape.new(Resources.new(88_000, HOST, 0, Optional[String]()), caps^)


struct _World(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self, var engine: Engine, var tables: Tables):
        self.engine = engine^
        self.tables = tables^


def _taught(var settings: Settings, hosts: List[Tuple[String, Shape]]) raises -> _World:
    # An engine built with `settings` over `hosts`, each told as the shape it is given, taught `compile`.
    var engine = Engine.build(settings^, at(0)).with_curve_settings(CurveSettings())
    for entry in hosts:
        host_up(engine, host(entry[0]), entry[1], at(0))
    var tables = Tables()
    var small = held_mib(60, 8_400)
    var large = held_mib(60, 8_400)
    for i in range(30, 60):
        large[i] = 40_000
    for n in range(64):
        var id = "compile-" + ("0" if n < 10 else "") + String(n)
        var is_large = n % 10 == 9 and n >= 10 and n < 50
        var points = small.copy()
        if is_large:
            points = large.copy()
        var job = memory_run(tables, id, "compile", points)
        assert_true(observe(engine.sizes, job, run_booking()), id)
    return _World(engine^, tables^)


def _world_of(
    var settings: Settings, memory: UInt64, hosts: List[Tuple[String, Optional[String]]]
) raises -> _World:
    # An engine built with `settings` over `hosts`, each told as a host of `memory` with the cap it reports, taught `compile`.
    var shapes = List[Tuple[String, Shape]]()
    for entry in hosts:
        shapes.append((entry[0], _shape(memory, entry[1])))
    return _taught(settings^, shapes)


def _world(curves: Curves, hosts: List[Tuple[String, Optional[String]]]) raises -> _World:
    # An engine in mode `curves` over `hosts` of `HOST`, each with the cap it reports, taught `compile`.
    var settings = Settings()
    settings.curves = curves
    return _world_of(settings^, HOST, hosts)


def _one_host(cap: Optional[String]) -> List[Tuple[String, Optional[String]]]:
    var out = List[Tuple[String, Optional[String]]]()
    out.append((String("a"), cap))
    return out^


def _queue(mut tables: Tables, first: Int, count: Int) raises -> List[JobRecord]:
    # `count` queued jobs of `compile`, `job-<first>` on.
    var out = List[JobRecord]()
    for at_ in range(first, first + count):
        out.append(queued_of(tables, "job-" + ("0" if at_ < 10 else "") + String(at_), "compile"))
    return out^


struct _Taken(Movable):
    # How many jobs each host took, and what each placement books.
    var names: List[String]
    var counts: List[Int]
    var booked: List[Booked]

    def __init__(out self):
        self.names = List[String]()
        self.counts = List[Int]()
        self.booked = List[Booked]()

    def of(self, name: String) raises -> Int:
        for i in range(len(self.names)):
            if self.names[i] == name:
                return self.counts[i]
        raise Error("no host " + name)

    def memories(self) -> List[UInt64]:
        var out = List[UInt64]()
        for b in self.booked:
            out.append(b.memory_bytes)
        return out^


def _walk_within(
    mut engine: Engine, hosts: List[String], queued: List[JobRecord], seq: UInt64, memory: UInt64
) raises -> _Taken:
    # Walks `queued` at `NOW_MS` over `hosts`, each open and held to `memory`, each heard with reading `seq` 1 s before: how many jobs each host took, and what each placement books.
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(cpu_millis=88_000, memory_bytes=memory, disk_bytes=0, accelerators=0, open_files=Optional[UInt64]())
    )
    var open = OrderedMap[HostId, OpenHost]()
    for name in hosts:
        open.insert(host(name), offer.copy())
    for name in hosts:
        hear(engine, name, seq, GIB, NOW_MS - 1_000)
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    var walked = walk_jobs(engine, queued, open, at(NOW_MS))
    var out = _Taken()
    for name in hosts:
        out.names.append(name)
        out.counts.append(0)
    for decided in walked[0]:
        for i in range(len(out.names)):
            if out.names[i] == String(decided.host.as_str()):
                out.counts[i] += 1
        out.booked.append(decided.booked)
    return out^


def _walk(mut engine: Engine, hosts: List[String], queued: List[JobRecord], seq: UInt64) raises -> _Taken:
    return _walk_within(engine, hosts, queued, seq, HOST)


def _names(*values: String) -> List[String]:
    var out = List[String]()
    for v in values:
        out.append(String(v))
    return out^


def _all_flat(taken: _Taken, count: Int) raises:
    var memories = taken.memories()
    assert_equal(len(memories), count)
    for m in memories:
        assert_equal(m, FLAT)


# Asserts the figures these tests rest on: a job of `compile` books `FLAT` (47 GiB) and is
# charged by its curve 8400 MiB for its first 30 s, one figure above that and at most `CURVE`
# for the 30 s after, and nothing from the 60th second on, with no margin and not held to its flat
# booking, so a host of 243 GiB holds 5 of them by their flat bookings (235 GiB; 6 would be
# 282 GiB) and more than 10 by their curves. Catches a class built here whose flat booking or
# curve is not the one the counts below assume.
def test_the_class_books_47_gib_flat_and_is_charged_about_10_gib_by_its_curve() raises:
    var w = _world(Curves.On, _one_host(_capped()))
    var probe = queued_of(w.tables, "probe", "compile")
    var probes = List[JobRecord]()
    probes.append(probe.copy())
    var taken = _walk(w.engine, _names("a"), probes, 1)
    var memories = taken.memories()
    assert_equal(len(memories), 1)
    assert_equal(memories[0], FLAT)
    var curve = queued_memory(w.engine, probe, FLAT, at(NOW_MS))
    assert_equal(curve.value_at(0), FIRST)
    assert_equal(curve.value_at(29_999), FIRST)
    var peak = curve.value_at(30_000)
    assert_true(peak > FIRST and peak <= CURVE, String(peak))
    assert_equal(curve.value_at(59_999), peak)
    assert_equal(curve.value_at(60_000), UInt64(0))
    assert_equal(curve.end_ms(), UInt64(60_000))
    assert_equal(HOST // FLAT, UInt64(5))
    assert_true(10 * CURVE + GIB <= HOST)


# Asserts the case of a pool of two hosts under curves `on`, one whose agent reports a memory
# cap and one whose agent reports none: of ten queued jobs that each book 47 GiB flat and are
# charged about 10 GiB at most by their class's mean charge, on hosts of 243 GiB, the host with
# no cap takes at most 5 (its flat bookings within its memory: the room's flat test and the
# scheduler's flat guard hold it) and the capped host takes the rest, all ten placed, each
# booking 47 GiB. Asserted with each host first in the walk's order, so whichever host the walk
# would fill first; with the capped host closed, so the host with no cap is offered all ten and
# takes exactly 5; and with the host with no cap closed, so the capped host takes all ten by its
# curve (twice what flat bookings allow there). Catches the flat memory guard lifted on a host
# that has no kernel cap on its jobs, which let a host book three times its memory in flat
# bookings and stall when they all ran.
def test_a_host_with_no_memory_cap_takes_at_most_its_flat_number_and_a_capped_host_its_curve_number() raises:
    for order in range(2):
        # The first name has no cap, the second reports one.
        var plain = String("a") if order == 0 else String("b")
        var capped_host = String("b") if order == 0 else String("a")
        var label = plain + "," + capped_host
        var hosts = List[Tuple[String, Optional[String]]]()
        hosts.append((plain, Optional[String]()))
        hosts.append((capped_host, _capped()))
        var w = _world(Curves.On, hosts)
        var queued = _queue(w.tables, 1, 10)
        var taken = _walk(w.engine, _names("a", "b"), queued, 1)
        assert_true(taken.of(plain) <= 5, label)
        assert_equal(taken.of(capped_host), 10 - taken.of(plain), label)
        _all_flat(taken, 10)
        for which in range(2):
            var open = plain if which == 0 else capped_host
            var expected = 5 if which == 0 else 10
            var again = _world(Curves.On, hosts)
            var queued_again = _queue(again.tables, 1, 10)
            var only = _walk(again.engine, _names(open), queued_again, 1)
            assert_equal(only.of(open), expected, label + ": only " + open + " open")


def _judged(curves: Curves, cap: Optional[String], expected: Int, label: String) raises:
    # Asserts a host `a` reporting `cap` takes `expected` of ten jobs under `curves`.
    var w = _world(curves, _one_host(cap))
    var queued = _queue(w.tables, 1, 10)
    var taken = _walk(w.engine, _names("a"), queued, 1)
    assert_equal(taken.of("a"), expected, label)


# Asserts the bound of the cap: a host is judged by curve (takes all ten jobs) when its agent
# reports a cap at its memory (243 GiB) or below it (93% of it); it keeps the flat test
# (takes 5) when the cap is 1 byte above its memory, when the agent reports `max` (no cap), an
# empty value, a value that is no number, a negative number or one past `u64`, and when it
# reports none; and under `shadow` a capped host keeps the flat test too. Catches a cap compared
# the wrong way at its bound, a cap above the host's memory (which bounds nothing the host could
# hold) counted as a cap, and an unreadable value read as one.
def test_only_a_readable_cap_at_or_below_the_hosts_memory_lets_curves_judge_it() raises:
    for cap in [String(HOST), String(HOST // 100 * 93)]:
        _judged(Curves.On, Optional[String](cap), 10, "On " + cap)
    for cap in [
        String(HOST + 1),
        String("max"),
        String(""),
        String("lots"),
        String("-1"),
        String("18446744073709551616"),
    ]:
        _judged(Curves.On, Optional[String](cap), 5, "On " + cap)
    _judged(Curves.On, Optional[String](), 5, "On none")
    _judged(Curves.Shadow, _capped(), 5, "Shadow capped")


def _production(curves: Curves, cap: Optional[String], expected: Int, label: String) raises:
    # Asserts a host told at `WHOLE`, held by the room to `CUT`, whose agent reports `cap`, takes `expected` of ten jobs, each booking `FLAT`, under `curves` and the pool's 90%.
    var settings = Settings()
    settings.curves = curves
    settings.memory = MemoryPercent.new(90)
    var w = _world_of(settings^, WHOLE, _one_host(cap))
    var queued = _queue(w.tables, 1, 10)
    var taken = _walk_within(w.engine, _names("a"), queued, 1, CUT)
    assert_equal(taken.of("a"), expected, label)
    _all_flat(taken, expected)


# Asserts the case of a host as the server tells the engine of one in production: a pool that
# books 90% of each host (the engine's setting), a host told at its whole memory `WHOLE` and
# held by the room to its 90% share `CUT`, whose agent reports its whole memory as its jobs'
# cap. Of ten queued jobs that each book 47 GiB flat and are charged about 10 GiB at most by their
# class's mean charge it takes all ten by its curve, though its share holds 4 by their flat
# bookings (188 GiB; 5 would be 235 GiB). It keeps the flat test (takes 4) when its cap is a
# byte above its whole memory, when it reports none and when it reports a value that is no
# number; a cap of exactly its whole memory, which a memory rebuilt from the cut share by the
# percent would put one byte above it, is judged by curve. Catches a cap compared with the 90%
# share the engine books in place of the whole memory the share is cut from, under which every
# production Linux host, whose agent caps its jobs at its whole memory, was judged by the flat
# memory test.
def test_a_host_capped_at_its_whole_memory_under_a_90_percent_share_is_judged_by_curve() raises:
    assert_equal(MemoryPercent.new(90).of_bytes(WHOLE), CUT)
    assert_equal(CUT * 100 // 90, WHOLE - 1)
    assert_equal(CUT // FLAT, UInt64(4))
    assert_true(10 * CURVE + GIB <= CUT)
    _production(Curves.On, Optional[String](String(WHOLE)), 10, "On whole")
    _production(Curves.On, Optional[String](String(WHOLE + 1)), 4, "On whole+1")
    _production(Curves.On, Optional[String]("lots"), 4, "On lots")
    _production(Curves.On, Optional[String](), 4, "On none")
    _production(Curves.Shadow, Optional[String](String(WHOLE)), 4, "Shadow whole")


def _mac(compressor: Optional[String]) raises -> _World:
    # An engine under `--placement-curves on` over host `a`, a Mac that reports `compressor` (none: none), taught `compile`.
    var settings = Settings()
    settings.curves = Curves.On
    var hosts = List[Tuple[String, Shape]]()
    hosts.append((String("a"), _mac_shape(compressor)))
    return _taught(settings^, hosts)


# Asserts that a Mac whose agent reports an active compressor (`compressor` = `true`) and no
# memory cap is judged by curve and sums the jobs it took by their curves: of ten queued jobs that
# each book 47 GiB flat on a host of 243 GiB it takes all ten (the flat test would take 5), each
# booking 47 GiB; the walk judges its memory and does not refuse it for want of swap; its sum
# exists and holds the ten jobs' curves alone (the 1 GiB the host read is its own use, with no job
# running, so its host term is 0 and the sum is never above the jobs'): 8400 MiB each for the
# first 30 s (offsets 0 and 29 999 ms asserted), the figure of the class's curve at 30 s for the
# 30 s after (30 000 and 59 999 ms asserted), and from the 60th second on nothing of the jobs, so
# the growth is charged where the runs made it. Catches a host with no `memory-cap-bytes` kept on
# the flat test whatever its agent reports, which left every Mac to book 47 GiB per job against
# 243 GiB.
def test_a_mac_reporting_an_active_compressor_is_judged_and_sums_its_jobs_by_their_curves() raises:
    var w = _mac(Optional[String]("true"))
    var a = host("a")
    var probe = queued_of(w.tables, "probe", "compile")
    assert_true(reports_compressor(w.engine, a))
    assert_true(books_memory_by_curve(w.engine, a))
    var queued = _queue(w.tables, 1, 10)
    var taken = _walk(w.engine, _names("a"), queued, 1)
    assert_equal(taken.of("a"), 10)
    _all_flat(taken, 10)
    assert_true(judges_memory(w.engine, a))
    assert_false(refuses_unswapped(w.engine, a))
    var peak = queued_memory(w.engine, probe, FLAT, at(NOW_MS)).value_at(30_000)
    assert_true(peak > FIRST and peak <= CURVE, String(peak))
    var held = charge(w.engine, "a").value().copy()
    var offsets: List[UInt64] = [0, 29_999, 30_000, 59_999, 60_000]
    var expected: List[UInt64] = [10 * FIRST, 10 * FIRST, 10 * peak, 10 * peak, 0]
    for i in range(len(offsets)):
        var jobs = Int128(held.total_at(offsets[i])) - Int128(held.correction_at(offsets[i]))
        assert_equal(jobs, Int128(expected[i]), "at " + String(offsets[i]))
    assert_equal(held.total_at(0), 10 * FIRST)
    assert_equal(held.correction_at(0), Int64(0))
    assert_false(Bool(take_refused(w.engine).no_swap_of(a)))


# Asserts that a Mac whose agent reports an inactive compressor (`compressor` = `false`) is
# judged and refused every queued job for want of swap: of two queued jobs of one size it takes
# none, the walk refuses its memory (it judges no charge of it, and it has none), and the refusal
# is counted as `memory-no-swap` once (the second job waits behind the first, of its size, and is
# not offered the host; the latest job is `job-01`) with the facts `swap-bytes=none zswap=none
# compressor=false`, and not as `memory-curve`. Catches a Mac that reports an inactive
# compressor taken for one with a swap behind it, which was charged the mean charge with nothing
# to take what its jobs hold beyond it.
def test_a_mac_reporting_an_inactive_compressor_is_refused_every_job_for_want_of_swap() raises:
    var w = _mac(Optional[String]("false"))
    var a = host("a")
    assert_true(books_memory_by_curve(w.engine, a))
    var queued = _queue(w.tables, 1, 2)
    var taken = _walk(w.engine, _names("a"), queued, 1)
    assert_equal(taken.of("a"), 0)
    assert_true(refuses_unswapped(w.engine, a))
    assert_false(judges_memory(w.engine, a))
    assert_false(Bool(charge(w.engine, "a")))
    var refused = take_refused(w.engine)
    var tally = refused.no_swap_of(a)
    assert_true(Bool(tally))
    assert_equal(tally.value().count, UInt64(1))
    assert_true(tally.value().job == queued[0].id)
    assert_equal(tally.value().facts, "swap-bytes=none zswap=none compressor=false")
    assert_equal(refused.count(a, RefusalKind.MemoryCurve), UInt64(0))


# Asserts that a Mac whose agent reports no compressor keeps the flat memory test: of ten queued
# jobs that each book 47 GiB flat it takes 5, the walk does not judge its memory and does not
# refuse it for want of swap, and no refusal is counted for it; a host the engine was never told
# of reports no compressor and is not judged either. Catches a host judged because it is a Mac,
# which refused or over-booked every Mac whose agent never reported a compressor.
def test_a_mac_reporting_no_compressor_keeps_the_flat_test() raises:
    var w = _mac(Optional[String]())
    var a = host("a")
    assert_false(reports_compressor(w.engine, a))
    assert_false(books_memory_by_curve(w.engine, a))
    var queued = _queue(w.tables, 1, 10)
    var taken = _walk(w.engine, _names("a"), queued, 1)
    assert_equal(taken.of("a"), 5)
    _all_flat(taken, 5)
    assert_false(judges_memory(w.engine, a))
    assert_false(refuses_unswapped(w.engine, a))
    var refused = take_refused(w.engine)
    assert_false(Bool(refused.no_swap_of(a)))
    assert_equal(refused.count(a, RefusalKind.MemoryCurve), UInt64(0))
    var unknown = host("nobody")
    assert_false(reports_compressor(w.engine, unknown))
    assert_false(books_memory_by_curve(w.engine, unknown))


def main() raises:
    test_the_class_books_47_gib_flat_and_is_charged_about_10_gib_by_its_curve()
    test_a_host_with_no_memory_cap_takes_at_most_its_flat_number_and_a_capped_host_its_curve_number()
    test_only_a_readable_cap_at_or_below_the_hosts_memory_lets_curves_judge_it()
    test_a_host_capped_at_its_whole_memory_under_a_90_percent_share_is_judged_by_curve()
    test_a_mac_reporting_an_active_compressor_is_judged_and_sums_its_jobs_by_their_curves()
    test_a_mac_reporting_an_inactive_compressor_is_refused_every_job_for_want_of_swap()
    test_a_mac_reporting_no_compressor_keeps_the_flat_test()
    print("test_memory_cap: PASS")
