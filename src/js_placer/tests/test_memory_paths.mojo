# =============================================================================
# test_memory_paths.mojo: the paths that decide by the host's sums besides a
# placement on an open host: a job behind the one a host is held for (its memory
# curve in the host's memory sum from its start), a host not read yet (its sums
# with no host term), and a host the walk did not offer (its sums built for
# `/metrics` all the same). The rig and the classes are those of
# `testing_memory.mojo`: hosts of 88 cores whose agent reports the cap of its jobs
# and a swap with zswap, named for memory, held to `ROOM` of memory, under
# `--placement-curves on`.
#
# The port of crates/js-sched-placer/src/memory_paths_tests.rs.
#
# Differences from Rust:
#
#   - `hold_live` returns what the job books; a refusal is a `MemoryRefusal`
#     whose offset and correction are asserted too.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationId, Booked, JobId, JobRecord
from js_placer.curve_room_book import Ended, LiveJob
from js_placer.engine import Engine
from js_placer.engine_curve import curve_view_of
from js_placer.engine_jobs import take_job
from js_placer.engine_memory_shadow import memory_shadow_view_of
from js_placer.engine_predict import take_refused
from js_placer.sizes_base import key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.testing import Tables, host
from js_placer.testing_curve_room import busy_until, spec_of_class
from js_placer.testing_curves import queued_of, queued_spec, teach
from js_placer.testing_memory import (
    BIG,
    NOW_MS,
    ROOM,
    MemoryRefusal,
    flat_of,
    memory_refusal_at,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sched import RefusalKind
from js_sizing import GIB, Key, MIB


def _bits(value: UInt8) -> AllocationId:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(value)
    return AllocationId.from_bits(bits)


def _shape(cpu_millis: UInt64, memory_bytes: UInt64) -> Booked:
    return Booked.shape(cpu_millis, memory_bytes, 0, 0, 0)


def _hold_live(mut engine: Engine, name: String, var held: LiveJob) raises -> Booked:
    # `held`, the live job `name`, held by the engine and its scheduler on its host, booking its flat CPU and memory: what it books.
    var job = JobId.parse(name)
    var booked = _shape(held.flat_millis, held.memory_bytes)
    take_job(engine, job, held.host.copy(), booked, List[UInt16](), False)
    engine.book.live.insert(job^, held^)
    return booked


def _one_booked(on: String, booked: Booked) -> List[Tuple[String, Booked]]:
    var out = List[Tuple[String, Booked]]()
    out.append(Tuple[String, Booked](on, booked))
    return out^


# Asserts a job behind the one a host is held for is judged by the host's memory sum with the held
# job's memory curve in it from its start: host `a` (never read) runs a job of `compile` and one
# of `short`, both just started (12 GiB for 20 s, then 1 GiB to 60 s); a job of `compile` (10 GiB
# for 20 s) does not fit now (22 GiB) and holds `a` from 20 s, where it fits (11 GiB). A job of
# `spike` behind it (1 GiB, then 10 GiB from 20 s to 30 s) fits beside the running jobs alone but
# meets the held job's 10 GiB at 20 s: it is refused as `memory-curve`, 11 GiB counted at 20 s,
# 10 GiB new, 20 GiB the limit. A job of `link` (1 GiB, then 10 GiB from 40 s) leaves the held
# job room at every moment (12 GiB at most) and is placed on `a`. Catches a held host whose memory
# sum leaves out the held job, and one closed to every job behind it whose end is not told.
def test_a_job_behind_the_held_one_is_judged_by_the_memory_sum_with_the_held_job_in_it() raises:
    var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
    var booked = List[Tuple[String, Booked]]()
    var classes = names_of("compile", "short")
    var names = names_of("run-1", "run-2")
    for n in range(2):
        var model = queued_of(w.tables, names[n] + "-model", classes[n])
        var flat = flat_of(classes[n], BIG)
        var on = running(w.engine, "a", names[n], Optional[JobRecord](model^), flat, Optional[UInt64](0))
        booked.append(Tuple[String, Booked](String("a"), on^))
    var queue = List[JobRecord]()
    queue.append(queued_of(w.tables, "compile-00", "compile"))
    queue.append(queued_of(w.tables, "spike-00", "spike"))
    queue.append(queued_of(w.tables, "link-00", "link"))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    _ = take_refused(w.engine)
    var decided = walk(w.engine, queue, open, booked, NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "link-00@a")
    var refused = memory_refusal_at(w.engine, "a")
    assert_true(Bool(refused))
    var got = refused.take()
    assert_equal(got.job, "spike-00")
    assert_equal(got.counted, 11 * GIB)
    assert_equal(got.new, 10 * GIB)
    assert_equal(got.limit, ROOM)
    assert_equal(got.offset_ms, UInt64(20_000))
    assert_equal(got.correction, Int128(0))


# Asserts a host named for memory that has sent no reading yet is held to its memory by its sum,
# with no host term: host `a`, never read, runs a job of `compile` 30 s old (1 GiB for its next
# 30 s), which books its class's flat figure, above 10 GiB. A job of `compile` (10 GiB for 20 s)
# fits its sum (11 GiB of 20 GiB) and is placed, though the flat bookings would refuse it; a
# second one would take the sum to 21 GiB and is refused as `memory-curve`, 11 GiB counted now.
# Before, a named host never read kept the flat test. Catches a host judged by its flat bookings
# until its first reading.
def test_a_named_host_not_read_yet_is_held_to_its_memory_by_its_sum() raises:
    var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
    var model = queued_of(w.tables, "run-model", "compile")
    var flat = flat_of("compile", BIG)
    assert_true(flat + 10 * GIB > ROOM, String(flat))
    var booked = running(w.engine, "a", "run-1", Optional[JobRecord](model^), flat, Optional[UInt64](30_000))
    var queue = List[JobRecord]()
    queue.append(queued_of(w.tables, "compile-00", "compile"))
    queue.append(queued_of(w.tables, "compile-01", "compile"))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    _ = take_refused(w.engine)
    var decided = walk(w.engine, queue, open, _one_booked("a", booked), NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "compile-00@a")
    var got = memory_refusal_at(w.engine, "a").value().copy()
    assert_equal(got.job, "compile-01")
    assert_equal(got.counted, 11 * GIB)
    assert_equal(got.new, 10 * GIB)
    assert_equal(got.limit, ROOM)
    assert_equal(got.offset_ms, UInt64(0))
    assert_equal(got.correction, Int128(0))


# Asserts a host with no reading yet is held to its cores by its CPU sum: host `a`, never read,
# runs a job that named 80 000 m; a job that names 8000 m fits (88 000 m) and is placed, and one
# that names 1 m behind it is refused as `cpu-curve`, 88 000 m counted. Catches a host with no
# reading booked past its cores.
def test_a_host_not_read_yet_is_held_to_its_cores_by_its_sum() raises:
    var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
    var named = LiveJob(
        _bits(1),
        host("a"),
        80_000,
        GIB,
        Optional[MeanKeys](),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](NOW_MS - 10_000),
        Optional[Ended](),
    )
    var booked = _hold_live(w.engine, "run-1", named^)
    var queue = List[JobRecord]()
    queue.append(queued_spec(w.tables, "fits-00", spec_of_class("fits-00", 8_000, GIB)))
    queue.append(queued_spec(w.tables, "over-00", spec_of_class("over-00", 1, GIB)))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    _ = take_refused(w.engine)
    var decided = walk(w.engine, queue, open, _one_booked("a", booked), NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "fits-00@a")
    var refused = take_refused(w.engine)
    var latest = refused.latest(host("a"), RefusalKind.CpuCurve).value().copy()
    assert_equal(String(latest.job.as_str()), "over-00")
    assert_equal(latest.refusal.counted, UInt64(88_000))
    assert_equal(latest.refusal.new, UInt64(1))
    assert_equal(latest.refusal.limit, UInt64(88_000))


# Asserts what `/metrics` books of a host the walk did not offer (cordoned, draining or held) is
# its sums at offset 0, as for an offered host, not its flat bookings: host `b`, left out of the
# walk, runs a job of `fill` 10 s old that books 9000 m (4000 m now by its curve) and 64 MiB for
# its life, and a job of `compile` 30 s old that books 1000 m for its life and 12 GiB flat (1 GiB
# now by its curve); never read. Its CPU sum now is 5000 m (flat 10 000 m) and its memory sum now
# 1 GiB and 64 MiB (flat 12 GiB and 64 MiB), each also the largest total ahead. Catches the flat
# bookings reported as booked for a host the walk did not offer.
def test_a_host_the_walk_did_not_offer_books_its_sums_now() raises:
    var w = world(Curves.On, naming(names_of("a", "b")), names_of("a", "b"), BIG)
    teach(w.engine.sizes, w.tables, "fill", 24, busy_until(40, 64, 40))
    var fill = queued_of(w.tables, "fill-model", "fill")
    var compile = queued_of(w.tables, "compile-model", "compile")
    var cpu_job = LiveJob(
        _bits(1),
        host("b"),
        9_000,
        64 * MIB,
        Optional[MeanKeys](mean_keys_of(fill)),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](NOW_MS - 10_000),
        Optional[Ended](),
    )
    var memory_job = LiveJob(
        _bits(2),
        host("b"),
        1_000,
        12 * GIB,
        Optional[MeanKeys](),
        Optional[Key](key_of(compile)),
        Optional[MeanKeys](mean_keys_of(compile)),
        Optional[UInt64](NOW_MS - 30_000),
        Optional[Ended](),
    )
    _ = _hold_live(w.engine, "cpu-1", cpu_job^)
    _ = _hold_live(w.engine, "memory-1", memory_job^)
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var decided = walk(w.engine, List[JobRecord](), open, List[Tuple[String, Booked]](), NOW_MS)
    assert_equal(len(decided), 0)
    var cpu = curve_view_of(w.engine).value().host_sums.get(host("b")).value().copy()
    assert_equal(cpu.now, UInt64(5_000))
    assert_equal(cpu.max, UInt64(5_000))
    assert_equal(cpu.max_offset_ms, UInt64(0))
    var seen_b = memory_shadow_view_of(w.engine).value().hosts.get(host("b")).value().copy()
    var memory = seen_b.judged.take()
    assert_equal(memory.now, GIB + 64 * MIB)
    assert_equal(memory.max, GIB + 64 * MIB)
    assert_equal(memory.max_offset_ms, UInt64(0))


def main() raises:
    test_a_job_behind_the_held_one_is_judged_by_the_memory_sum_with_the_held_job_in_it()
    test_a_named_host_not_read_yet_is_held_to_its_memory_by_its_sum()
    test_a_host_not_read_yet_is_held_to_its_cores_by_its_sum()
    test_a_host_the_walk_did_not_offer_books_its_sums_now()
    print("test_memory_paths: PASS")
