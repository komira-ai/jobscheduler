# =============================================================================
# test_memory_late.mojo: a host whose jobs' slice sits near its cap with its swap
# full, under `--placement-curves on` on a host judged by the memory sum: its
# reading, the non-file memory and the swap in use together, is past the memory it
# can book, so the walk sees no room there, whether the reading came with the last
# heartbeat or a while ago. The last reading of a host the walk judges stands until
# a newer one comes: a late heartbeat, a heartbeat with no reading and a walk that
# did not hold the host leave it standing, and none of them reads as room.
#
# The port of crates/js-sched-placer/src/memory_late_tests.rs. The figures are the
# farm's: an all-in-one Linux node of 251 GiB whose jobs' slice held 213 GiB, and
# 63 of the node's 64 GiB of swap in use; the 219,119 MiB the rig's host offers is
# a cap kept as a test figure. One job of `compile` 30 s old runs on host `a`, and
# each queued job of `compile` is tested by its curve, 10 GiB for its first 20 s,
# and books 12.25 GiB flat. A reading no job ran in never raises the sum, so each
# host the readings here must count in full also holds a `keeper`, a job of no
# memory, no class and an age well before the first reading.
#
# Differences from Rust:
#
#   - The scene is a `_Scene` struct; a walk's answer is the placements and the
#     `memory-curve` refusal, compared by `_assert_offer`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_hosts import heard, host_gone, host_up
from js_placer.engine_jobs import job_failed
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of
from js_placer.testing_engine import capped_shape
from js_placer.testing_memory import (
    MemoryRefusal,
    assert_refusal,
    charge,
    flat_of,
    memory_refusal,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sizing import GIB, MIB
from js_types.sched.usage import NodeLoad

comptime NOW_MS: UInt64 = 5_000_000
comptime ROOM: UInt64 = 219_119 * MIB
"""The memory the room holds host `a` to: the jobs' slice's cap."""
comptime HOST: UInt64 = 251 * GIB
"""The memory host `a` has."""
comptime SLICE: UInt64 = 213 * GIB
"""The non-file memory the full host shows: what its jobs' slice held."""
comptime SWAPPED: UInt64 = 63 * GIB
"""The swap the full host has in use, of 64 GiB."""
comptime QUEUED = 20
"""How many jobs of `compile` the walks offer."""
comptime KEEPER_AGE_MS: UInt64 = 4_000_000
"""How old the `keeper` is at `NOW_MS`: it started at 1 000 s, before the earliest reading here."""


def _hear(mut engine: Engine, on: String, seq: UInt64, used: UInt64, swapped: UInt64, at_ms: UInt64) raises:
    # Host `on` heard at `at_ms` with reading `seq`, which shows `used` bytes of non-file memory and `swapped` bytes of swap in use.
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.memory_working_set_bytes = used
    load.host_swap_used_bytes = swapped
    heard(engine, host(on), Optional[NodeLoad](load^), at(at_ms))


def _keep(mut engine: Engine, on: String) raises:
    # A job `keeper-<on>` on `on` that books and holds no memory and has no class, started before every reading here.
    _ = running(engine, on, "keeper-" + on, Optional[JobRecord](), 0, Optional[UInt64](KEEPER_AGE_MS))


struct _Scene(Movable):
    var engine: Engine
    var tables: Tables
    var booked: Booked

    def __init__(out self) raises:
        # Hosts `a` and `b`, named for memory, with one job of `compile` 30 s old running on `a`, and the `keeper` on `a`.
        var w = world(Curves.On, naming(names_of("a", "b")), names_of("a", "b"), HOST)
        var flat = flat_of("compile", HOST)
        var model = queued_of(w.tables, "model", "compile")
        self.booked = running(w.engine, "a", "run-1", Optional[JobRecord](model^), flat, Optional[UInt64](30_000))
        _keep(w.engine, "a")
        self.tables = Tables()
        self.engine = w^.split(self.tables)


struct _Offered(Movable):
    var placed: List[String]
    var refused: Optional[MemoryRefusal]

    def __init__(out self, var placed: List[String], var refused: Optional[MemoryRefusal]):
        self.placed = placed^
        self.refused = refused^


def _id(prefix: String, n: Int) -> String:
    return prefix + "-" + ("0" if n < 10 else "") + String(n)


def _offer(mut scene: _Scene, prefix: String) raises -> _Offered:
    # Walks `QUEUED` jobs of `compile`, `<prefix>-<n>`, over host `a` at `NOW_MS`: where they were placed, and the `memory-curve` refusal the walk booked last for `a`, if any.
    var queued = List[JobRecord]()
    for n in range(1, QUEUED + 1):
        queued.append(queued_of(scene.tables, _id(prefix, n), "compile"))
    var open = open_of(offer_a(Optional[UInt64](ROOM)))
    var booked = List[Tuple[String, Booked]]()
    booked.append(Tuple[String, Booked](String("a"), scene.booked))
    var decided = walk(scene.engine, queued, open, booked, NOW_MS)
    return _Offered(placed_on(decided), memory_refusal(scene.engine, "a"))


def _assert_refused(got: _Offered, prefix: String, counted: UInt64) raises:
    # Asserts the walk of `_offer` placed no job and refused the first, `<prefix>-01`, as `memory-curve` at offset 0 with `counted` bytes counted, the job's 10 GiB new and the slice's cap the limit.
    assert_equal(len(got.placed), 0)
    assert_refusal(got.refused, Optional[MemoryRefusal](MemoryRefusal(_id(prefix, 1), counted, 10 * GIB, ROOM, 0, 0)))


def _assert_refused_full(got: _Offered, prefix: String) raises:
    # `_assert_refused` with the host's whole reading counted, 276 GiB.
    _assert_refused(got, prefix, SLICE + SWAPPED)


def _term(engine: Engine) raises -> Int64:
    return charge(engine, "a").value().correction_at(0)


# Asserts the farm's case with a heartbeat on time: host `a` heard 1 s before the walk with its
# slice at 213 GiB and 63 GiB of swap in use takes none of 20 jobs, the first refused as
# `memory-curve` with 276 GiB counted, and the host term of its sum is the reading less the
# running job's 1 GiB, the swap in it. Catches a host whose reading is past its limit seen to have
# room, and a host term that leaves the swap in use out.
def test_a_host_near_its_limit_with_its_swap_full_takes_no_job() raises:
    var full = _Scene()
    _hear(full.engine, "a", 1, SLICE, SWAPPED, NOW_MS - 1_000)
    _assert_refused_full(_offer(full, "c"), "c")
    assert_equal(_term(full.engine), Int64(SLICE + SWAPPED - GIB))


# Asserts the farm's case with a late heartbeat: host `a`, whose last reading (its slice at 213
# GiB, 63 GiB of swap in use) came 20 s before the walk, past the 15 s a reading was fresh for,
# still takes none of 20 jobs, the first refused as `memory-curve` with the same 276 GiB counted;
# so does it when two heartbeats since brought no reading, and when the reading came an hour
# before the walk, with 277 GiB counted (the running job started after that reading, so it is
# charged its 1 GiB on top of it, not netted from it). Catches a host whose agent is late put back
# on the flat sum of its bookings (12.25 GiB each, which leaves room for a dozen jobs on 219,119
# MiB), and a heartbeat with no reading taken as an empty host.
def test_a_late_heartbeat_leaves_the_full_reading_standing() raises:
    var full = SLICE + SWAPPED
    for n in range(2):
        var heard_ms = NOW_MS - 20_000 if n == 0 else NOW_MS - 3_600_000
        var counted = full if n == 0 else full + GIB
        var late = _Scene()
        _hear(late.engine, "a", 1, SLICE, SWAPPED, heard_ms)
        _assert_refused(_offer(late, "c"), "c", counted)
    var unread = _Scene()
    _hear(unread.engine, "a", 1, SLICE, SWAPPED, NOW_MS - 20_000)
    heard(unread.engine, host("a"), Optional[NodeLoad](), at(NOW_MS - 10_000))
    heard(unread.engine, host("a"), Optional[NodeLoad](), at(NOW_MS - 1_000))
    _assert_refused_full(_offer(unread, "c"), "c")


# Asserts that the reading which stood gives way to a newer one, and only to one: host `a`, read
# full 20 s before the walk, then read 18 s before it with 3 GiB of non-file memory and no swap
# (itself late), takes the first job of 20 and is charged by the newer reading (host term 2 GiB:
# 3 GiB less the running job's 1 GiB). Catches a standing reading that outlives a newer one, and
# a newer reading that is not taken because it is itself late.
def test_a_newer_reading_replaces_the_one_that_stood() raises:
    var drained = _Scene()
    _hear(drained.engine, "a", 1, SLICE, SWAPPED, NOW_MS - 20_000)
    _hear(drained.engine, "a", 2, 3 * GIB, 0, NOW_MS - 18_000)
    var offered = _offer(drained, "c")
    assert_true(len(offered.placed) > 0)
    assert_equal(offered.placed[0], "c-01@a")
    assert_equal(_term(drained.engine), Int64(2 * GIB))


# Asserts that a walk which did not hold host `a` does not forget its reading: read full 1 s
# before the first walk, `a` is refused there; a walk that offers `b` alone comes between, and
# the third walk, with no heartbeat since, still refuses `a` the first job with the same 276 GiB
# counted. Catches the reading of a host dropped when one walk did not offer it, which puts the
# host back on the flat sum of its bookings until its next reading.
def test_a_walk_without_the_host_keeps_its_reading() raises:
    var full = _Scene()
    _hear(full.engine, "a", 1, SLICE, SWAPPED, NOW_MS - 1_000)
    _assert_refused_full(_offer(full, "c"), "c")
    var elsewhere = List[JobRecord]()
    elsewhere.append(queued_of(full.tables, "b-1", "short"))
    var only_b = open_of(_offer_b())
    var placed = walk(full.engine, elsewhere, only_b, List[Tuple[String, Booked]](), NOW_MS)
    var names = placed_on(placed)
    assert_equal(len(names), 1)
    assert_equal(names[0], "b-1@b")
    _assert_refused_full(_offer(full, "d"), "d")


def _offer_b() -> List[Tuple[String, Optional[UInt64]]]:
    var out = List[Tuple[String, Optional[UInt64]]]()
    out.append(Tuple[String, Optional[UInt64]](String("b"), Optional[UInt64](ROOM)))
    return out^


def _walk_b(mut scene: _Scene) raises -> _Offered:
    # Walks the queued job `c-01` of `compile` over host `b` alone: where it was placed and `b`'s `memory-curve` refusal.
    var queued = List[JobRecord]()
    queued.append(queued_of(scene.tables, "c-01", "compile"))
    var open = open_of(_offer_b())
    var placed = walk(scene.engine, queued, open, List[Tuple[String, Booked]](), NOW_MS)
    return _Offered(placed_on(placed), memory_refusal(scene.engine, "b"))


# Asserts that a host the engine forgets leaves its reading behind: host `b`, with no job, read
# full (its slice at 213 GiB, 63 GiB of swap in use) 1 s before the walk, is refused the first
# job as `memory-curve` with 276 GiB counted; gone and taken up again with no reading since, it
# is never read, so it keeps the flat test and is placed the job (its flat sum is empty). The host
# holds a `keeper` while it is read, so the reading counts in full (a reading no job ran in never
# raises the sum); in the second half the keeper is let go before the host is, as a host the
# engine still holds a job on is not forgotten. Catches a reading of a host before it went away
# charged to the host that comes back under its name.
def test_a_host_the_engine_forgets_leaves_its_reading_behind() raises:
    var first = _Scene()
    _keep(first.engine, "b")
    _hear(first.engine, "b", 1, SLICE, SWAPPED, NOW_MS - 1_000)
    var walked = _walk_b(first)
    assert_equal(len(walked.placed), 0)
    assert_refusal(walked.refused, Optional[MemoryRefusal](MemoryRefusal("c-01", SLICE + SWAPPED, 10 * GIB, ROOM, 0, 0)))

    var second = _Scene()
    _keep(second.engine, "b")
    _hear(second.engine, "b", 1, SLICE, SWAPPED, NOW_MS - 1_000)
    var keeper = JobId.parse("keeper-b")
    job_failed(second.engine, keeper)
    _ = second.engine.book.live.remove(keeper)
    host_gone(second.engine, host("b"))
    host_up(second.engine, host("b"), capped_shape(88_000, HOST), at(NOW_MS - 500))
    var again = _walk_b(second)
    assert_equal(len(again.placed), 1)
    assert_equal(again.placed[0], "c-01@b")
    assert_true(not Bool(again.refused))


def main() raises:
    test_a_host_near_its_limit_with_its_swap_full_takes_no_job()
    test_a_late_heartbeat_leaves_the_full_reading_standing()
    test_a_newer_reading_replaces_the_one_that_stood()
    test_a_walk_without_the_host_keeps_its_reading()
    test_a_host_the_engine_forgets_leaves_its_reading_behind()
    print("test_memory_late: PASS")
