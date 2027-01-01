# =============================================================================
# test_memory_room.mojo: what the walk does with a host's memory sum under
# `--placement-curves on` on the hosts that book memory by curve: the sum of the
# jobs' memory curves at their own ages, the leases and the host's reading, what
# it lets a queued job do beside them, and which hosts it judges.
#
# The port of crates/js-sched-placer/src/memory_room_tests.rs. Four classes are
# taught 24 runs each (16 scored), as one second a point of memory in MiB:
# `compile` holds 10 GiB for 20 s, then 1 GiB to its 60th second; `link` 1 GiB
# for 40 s, then 10 GiB to its 60th second; `spike` 1 GiB for 20 s, 10 GiB for
# the next 10 s, then 1 GiB to its 100th second; `short` 2 GiB for 20 s. The
# rig is js_placer/testing_memory.mojo.
#
# Differences from Rust:
#
#   - The closures and tuples of the Rust tests are module functions and
#     structs; a list of figures is a `List[UInt64]` built by `bytes_list`.
#   - A refusal and where it was found are one `MemoryRefusal`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.curves import CurveHosts, CurveSettings
from js_placer.engine_memory import jobs_memory_heard
from js_placer.engine_predict import take_refused
from js_placer.memory_charge import HostCharge
from js_placer.sizes_class import Curves
from js_placer.testing import at, host
from js_placer.testing_curves import queued_of
from js_placer.testing_engine import share
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    NOW_MS,
    ROOM,
    Scene,
    assert_list,
    assert_refusal,
    bytes_list,
    charge,
    charged,
    flat_of,
    hear,
    memory_of,
    memory_refusal,
    memory_refusal_at,
    ms_list,
    naming,
    names_of,
    offer_a,
    offer_ab,
    one_job,
    open_of,
    placed_on,
    running,
    take_action,
    totals,
    walk,
    without_readings,
    world,
)
from js_placer.walker import Decided
from js_sched import RefusalKind
from js_sched.ordered import OrderedMap, set_of
from js_sched.scheduler.view import leases_held
from js_sizing import GIB, MIB, faded
from js_types import HostId


def _hosts(*names: String) raises -> List[HostId]:
    # The sorted set of the hosts `names`.
    var out = List[HostId]()
    for name in names:
        out.append(host(name))
    return set_of(out)


def _sort(mut items: List[String]):
    # Insertion sort: the lists here hold two names.
    for i in range(1, len(items)):
        var j = i
        while j > 0 and items[j] < items[j - 1]:
            var held = items[j]
            items[j] = items[j - 1]
            items[j - 1] = held^
            j -= 1


def _repeat(value: UInt64, count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _cat(a: List[UInt64], b: List[UInt64]) -> List[UInt64]:
    var out = a.copy()
    for v in b:
        out.append(v)
    return out^


def _held_of(class_: String, age_ms: UInt64) raises -> List[UInt64]:
    var scene = Scene(Curves.On, class_, age_ms, GIB)
    assert_equal(len(scene.walk(List[JobRecord](), NOW_MS)), 0)
    var held = charged(scene.engine, "a")
    var run = JobId.parse("run-1")
    var out = List[UInt64]()
    for ms in [0, 1_999, 2_000, 9_999, 10_000, 29_999, 30_000, 61_999, 62_000, 79_999, 80_000]:
        out.append(held.job_at(run, UInt64(ms)).value())
    return out^


# Asserts each class with a kept run is charged its curve from the age of its
# job on, a class with none its flat figure for as long as the job runs. A job of
# `compile` 30 s old holds 1 GiB for its next 30 s; 58 s old, 1 GiB for 2 s; 60 s
# old (as old as its longest run) and 61 s old (outlived every run), its flat
# figure, 10 GiB, for as long as it runs, as no curve of its class has a point at
# its age. A job of `link` 50 s old holds 10 GiB for 10 s; of `spike` 20 s old,
# 10 GiB for 10 s and then 1 GiB for 70; of `short` 10 s old, 2 GiB for 10 s; and
# a job of a class never taught holds the cold 4 GiB for as long as it runs. No
# term has a margin, a 90th percentile or a floor. Catches a class charged a flat
# line where its curve is read, a margin left in a term, a class with no profile
# charged a curve, and a job whose memory is not known charged nothing from the
# 62nd second or from the end of its class's longest run.
def test_every_class_with_a_kept_run_is_charged_its_curve_from_its_age() raises:
    var g = GIB
    var none = UInt64(0)
    # offsets 0, 1_999, 2_000, 9_999, 10_000, 29_999, 30_000, 61_999, 62_000, 79_999, 80_000
    var compile_30 = bytes_list(g, g, g, g, g, g, none, none, none, none, none)
    assert_list(_held_of("compile", 30_000), compile_30, "compile 30")
    var compile_58 = bytes_list(g, g, none, none, none, none, none, none, none, none, none)
    assert_list(_held_of("compile", 58_000), compile_58, "compile 58")
    var ten = 10 * g
    assert_list(_held_of("compile", 60_000), _repeat(ten, 11), "compile 60")
    assert_list(_held_of("compile", 61_000), _repeat(ten, 11), "compile 61")
    var link_50 = bytes_list(ten, ten, ten, ten, none, none, none, none, none, none, none)
    assert_list(_held_of("link", 50_000), link_50, "link 50")
    var spike_20 = bytes_list(ten, ten, ten, ten, g, g, g, g, g, g, none)
    assert_list(_held_of("spike", 20_000), spike_20, "spike 20")
    var two = 2 * g
    var short_10 = bytes_list(two, two, two, two, none, none, none, none, none, none, none)
    assert_list(_held_of("short", 10_000), short_10, "short 10")
    assert_list(_held_of("untaught", 5_000), _repeat(4 * g, 11), "untaught")


def _two(mut scene: Scene, a: String, ca: String, b: String, cb: String) raises -> List[JobRecord]:
    var out = List[JobRecord]()
    out.append(scene.queue(a, ca))
    out.append(scene.queue(b, cb))
    return out^


# Asserts a job past its peak: a job of `compile` 30 s old, read at the 1 GiB it
# holds, is charged 1 GiB for its next 30 s, not its 12.25 GiB flat booking, so a
# queued job of `compile` fits beside it on a host held to 20 GiB and is placed
# on `a`, booked flat, where the flat booking (12.25 GiB and 12.25 GiB) queues it
# under `shadow`. The host's sum is then the running job's 1 GiB for 30 s plus the
# placed job's curve from age 0 (10 GiB for 20 s, 1 GiB for 40): 11 GiB for 20 s,
# 2 GiB for 10, 1 GiB for 30 and nothing after, with no correction. A second
# queued job is refused as `memory-curve` at offset 0, the first point over (11
# GiB counted, 10 GiB new, 20 GiB the limit, no correction), while `shadow`
# refuses the first by the flat bookings (12.25 GiB counted), and the job behind
# it, the same size, is not offered the host. Catches a running job held at its
# flat booking to its end, a placement booked by its curve, and a walk whose
# placements are not counted in the room.
def test_a_job_past_its_peak_is_charged_less_than_flat_and_a_queued_job_fits_beside_it() raises:
    var on = Scene(Curves.On, "compile", 30_000, GIB)
    var flat = on.flat
    var queued = _two(on, "c-1", "compile", "c-2", "compile")
    var placed = on.walk(queued, NOW_MS)
    var lines = placed_on(placed)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "c-1@a")
    assert_equal(memory_of(placed[0].booked), flat)
    var held = charged(on.engine, "a")
    var offsets = ms_list(0, 19_999, 20_000, 29_999, 30_000, 59_999, 60_000)
    var expected = bytes_list(11 * GIB, 11 * GIB, 2 * GIB, 2 * GIB, GIB, GIB, 0)
    assert_list(totals(held, offsets), expected)
    assert_equal(held.correction_at(0), 0)
    var refused = memory_refusal_at(on.engine, "a")
    assert_refusal(refused, Optional[MemoryRefusal](MemoryRefusal("c-2", 11 * GIB, 10 * GIB, ROOM, 0, 0)))

    var shadow = Scene(Curves.Shadow, "compile", 30_000, GIB)
    var shadow_queue = _two(shadow, "c-1", "compile", "c-2", "compile")
    assert_equal(len(shadow.walk(shadow_queue, NOW_MS)), 0)
    var book = take_refused(shadow.engine)
    assert_equal(book.count(host("a"), RefusalKind.BookedMemory), UInt64(1))
    assert_equal(book.count(host("a"), RefusalKind.MemoryCurve), UInt64(0))
    var latest = book.latest(host("a"), RefusalKind.BookedMemory).value().copy()
    assert_equal(String(latest.job.as_str()), "c-1")
    assert_equal(latest.refusal.counted, flat)
    assert_equal(latest.refusal.new, flat)
    assert_equal(latest.refusal.limit, ROOM)


# Asserts a job before its peak: a job of `compile` 4 s old, read at the 10 GiB it
# holds, is charged 10 GiB for its next 16 s and 1 GiB for 40 more (what its
# class's runs still hold from its age), so a queued job of `compile`, whose curve
# holds 10 GiB from its first point, fits beside it exactly (20 GiB for 16 s, the
# limit) and is placed on `a`, and the host's sum is the two curves added: 20 GiB
# for 16 s, 11 GiB for 4, 2 GiB for 36, 1 GiB for 4 and nothing after. A second
# queued job is refused as `memory-curve` at offset 0 with 20 GiB counted, its 10
# GiB new and 20 GiB the limit. Catches a charge read at the job's age alone,
# which would charge the 1 GiB it holds later and place the second job, and a job
# that fills the host exactly refused.
def test_a_job_before_its_peak_is_charged_its_peak_and_one_that_fills_the_host_exactly_fits() raises:
    var on = Scene(Curves.On, "compile", 4_000, 10 * GIB)
    var queued = _two(on, "c-1", "compile", "c-2", "compile")
    var placed = on.walk(queued, NOW_MS)
    var lines = placed_on(placed)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "c-1@a")
    var held = charged(on.engine, "a")
    var offsets = ms_list(0, 15_999, 16_000, 19_999, 20_000, 55_999, 56_000, 59_999, 60_000)
    var full = 20 * GIB
    var two = 2 * GIB
    var expected = bytes_list(full, full, 11 * GIB, 11 * GIB, two, two, GIB, GIB, 0)
    assert_list(totals(held, offsets), expected)
    var refused = memory_refusal(on.engine, "a")
    assert_refusal(refused, Optional[MemoryRefusal](MemoryRefusal("c-2", full, 10 * GIB, ROOM, 0, 0)))


# Asserts that jobs whose peaks come at different ages share a host, which one
# remaining-peak number could not tell: a job of `compile` 4 s old holds 10 GiB for
# 16 s and 1 GiB for 40, and a queued job of `link` holds 1 GiB for 40 s and 10 GiB
# for the next 20, so on a host held to 20 GiB the two never hold their peaks
# together (11 GiB for 16 s, 2 GiB to 40 s, 11 GiB to 56 s, 10 GiB to 60 s). The
# `link` job is placed on `a`, booked flat (12.25 GiB and 12.25 GiB, which the flat
# booking would refuse), and the host's sum then counts it by its curve from age
# 0: the same totals. Catches a running job charged one remaining peak at every
# offset, which would count the two peaks together and refuse the `link` job, and
# the `link` job charged its late peak from its first point once placed (20 GiB
# for 16 s).
def test_jobs_whose_peaks_come_at_different_ages_share_a_host() raises:
    var on = Scene(Curves.On, "compile", 4_000, 10 * GIB)
    var queued = one_job(on.queue("l-1", "link"))
    var placed = on.walk(queued, NOW_MS)
    var lines = placed_on(placed)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "l-1@a")
    assert_equal(memory_of(placed[0].booked), on.flat)
    var held = charged(on.engine, "a")
    var offsets = ms_list(0, 15_999, 16_000, 39_999, 40_000, 55_999, 56_000, 59_999, 60_000)
    var hi = 11 * GIB
    var lo = 2 * GIB
    var expected = bytes_list(hi, hi, lo, lo, hi, hi, 10 * GIB, 10 * GIB, 0)
    assert_list(totals(held, offsets), expected)
    assert_false(Bool(memory_refusal(on.engine, "a")))


struct _Slow(Movable):
    var placed: List[String]
    var held: HostCharge
    var refused: Optional[MemoryRefusal]

    def __init__(out self, var placed: List[String], var held: HostCharge, var refused: Optional[MemoryRefusal]):
        self.placed = placed^
        self.held = held^
        self.refused = refused^


# The walk of a queued job of `class_` over host `a`, held to 20 GiB, which runs a
# job of `spike` 45 s old (its class peaks at 20 to 30 s, but the job runs at half
# its speed, so its own peak is coming at 40 to 60 s) and whose last reading shows
# `used`: the placements, the host's sum and the refusal of the queued job, with
# its offset and the readings' correction there.
def _slow(class_: String, used: UInt64) raises -> _Slow:
    var scene = Scene(Curves.On, "spike", 45_000, used)
    var queued = one_job(scene.queue("q-1", class_))
    var placed = scene.walk(queued, NOW_MS)
    var held = charged(scene.engine, "a")
    var refused = memory_refusal_at(scene.engine, "a")
    return _Slow(placed_on(placed), held^, refused^)


# Asserts a slow job: a job of `spike` that runs at half its class's speed has its
# peak still coming at 45 s, but its age puts it past the class's peak, so it is
# charged 1 GiB for its next 55 s (below the 10 GiB it will hold), and while a
# reading shows it at 1 GiB a queued job of `compile` is placed. Once a reading
# shows 11 GiB in use, the 10 GiB beyond the job's 1 GiB are the host term, which
# fades over 62 s (10 GiB at offset 0, 1.5 GiB at 20 s, nothing from 62 s), and the
# next walk refuses the queued job of `compile` at offset 0 (11 GiB counted, 10 GiB
# new, 20 GiB the limit, the readings' correction in it +10 GiB) while a queued job
# of `link`, whose 10 GiB peak comes after the excess has faded, is placed. Catches
# a reading's excess left out of the sum, which would book the host below its
# memory until the job ends, and one carried at every offset, which would refuse
# the `link` job for memory the host no longer shows then.
def test_a_slow_job_is_charged_below_its_coming_peak_and_the_next_walk_refuses_once_its_memory_rises() raises:
    var first = _slow("compile", GIB)
    assert_equal(len(first.placed), 1)
    assert_equal(first.placed[0], "q-1@a")
    assert_false(Bool(first.refused))
    assert_equal(first.held.correction_at(0), 0)

    var second = _slow("compile", 11 * GIB)
    assert_equal(len(second.placed), 0)
    assert_equal(second.held.correction_at(0), Int64(10 * GIB))
    assert_equal(second.held.correction_at(62_000), 0)
    var jobs = List[UInt64]()
    for ms in [0, 20_000, 54_000, 56_000, 62_000]:
        jobs.append(without_readings(second.held, UInt64(ms)))
    assert_list(jobs, bytes_list(GIB, GIB, GIB, 0, 0))
    assert_equal(second.held.total_at(0), 11 * GIB)
    assert_refusal(
        second.refused,
        Optional[MemoryRefusal](MemoryRefusal("q-1", 11 * GIB, 10 * GIB, ROOM, 0, Int128(10 * GIB))),
    )

    var third = _slow("link", 11 * GIB)
    assert_equal(len(third.placed), 1)
    assert_equal(third.placed[0], "q-1@a")
    assert_false(Bool(third.refused))


def _div_ceil(a: UInt64, b: UInt64) -> UInt64:
    return (a + b - 1) // b


# Asserts the host's sum is the jobs' terms plus the leases plus the readings'
# correction at every offset: with a job of `compile` 30 s old, one of `link` 10 s
# old and one of `spike` 45 s old on host `a`, the three terms added are 3 GiB for
# 30 s (1 GiB each), 11 GiB for the 20 s after (the `link` job's 10 GiB peak comes
# at 40 s of its age) and 1 GiB for 5 s, nothing after; the leases are 0; and the
# correction is what a reading shows beyond the jobs' figures at their ages now (3
# GiB): 0 for a reading of 3 GiB, and for one of 5 GiB the 2 GiB beyond them at
# offset 0, faded to 0.3 GiB at 20 s, 0.2 GiB at 30 s and nothing from 62 s. The
# jobs' part is the same in both. Catches a sum that counts every job's peak at
# every offset, or a job's later peak from its first point (12 GiB at 0), and a
# correction measured against the wrong sum.
def test_the_sum_is_the_jobs_terms_plus_the_leases_and_the_readings_correction_at_every_offset() raises:
    var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
    var flat = flat_of("compile", BIG)
    var booked = List[Tuple[String, Booked]]()
    var specs = List[Tuple[String, String, UInt64]]()
    specs.append(Tuple[String, String, UInt64](String("run-1"), String("compile"), UInt64(30_000)))
    specs.append(Tuple[String, String, UInt64](String("run-2"), String("link"), UInt64(10_000)))
    specs.append(Tuple[String, String, UInt64](String("run-3"), String("spike"), UInt64(45_000)))
    for spec in specs:
        var model = queued_of(w.tables, "model-" + spec[0], spec[1])
        var held = running(w.engine, "a", spec[0], Optional[JobRecord](model^), flat, Optional[UInt64](spec[2]))
        booked.append(Tuple[String, Booked](String("a"), held^))
    var open = open_of(offer_a(Optional[UInt64](2 * ROOM)))
    var offsets = ms_list(0, 29_999, 30_000, 49_999, 50_000, 54_999, 55_000, 62_000)
    var low = 3 * GIB
    var high = 11 * GIB
    var jobs = bytes_list(low, low, high, high, GIB, GIB, 0, 0)
    for seq in range(1, 3):
        var excess = UInt64(0) if seq == 1 else 2 * GIB
        var used = 3 * GIB + excess
        hear(w.engine, "a", UInt64(seq), used, NOW_MS - 1_000 + UInt64(seq))
        assert_equal(len(walk(w.engine, List[JobRecord](), open, booked, NOW_MS)), 0)
        var held = charged(w.engine, "a")
        assert_equal(held.leases(), UInt64(0))
        assert_equal(held.limit(), 2 * ROOM)
        var parts = List[UInt64]()
        for ms in offsets:
            parts.append(without_readings(held, ms))
        assert_list(parts, jobs)
        assert_equal(UInt64(held.correction_at(0)), excess)
        assert_equal(UInt64(held.correction_at(20_000)), _div_ceil(excess * 150, 1_000))
        assert_equal(UInt64(held.correction_at(30_000)), _div_ceil(excess * 100, 1_000))
        assert_equal(held.correction_at(62_000), 0)
        assert_equal(held.total_at(0), low + excess)
        assert_equal(held.peak().total, high + _div_ceil(excess * 100, 1_000))


# Asserts a job above its curve raises the sum and stays live: a job of `compile`
# 30 s old reads 1 GiB in its class's runs but a reading shows 11 GiB in use, so
# the 10 GiB beyond it are the host term, and the next queued job of `compile` is
# refused as `memory-curve` at offset 0 (11 GiB counted, its 10 GiB new, 20 GiB the
# limit, +10 GiB of correction) and placed nowhere, while the running job stays live
# in the engine and the scheduler holds its lease. A later reading of 1 GiB, heard
# with the job 33 s old, takes the term back to 0 and the same job is placed.
# Catches a job stopped or dropped for exceeding its curve, an excess that does not
# reach the next walk, and one kept after the reading falls.
def test_a_job_above_its_profile_raises_the_sum_and_stays_live() raises:
    var scene = Scene(Curves.On, "compile", 30_000, 11 * GIB)
    var queued = one_job(scene.queue("c-1", "compile"))
    assert_equal(len(scene.walk(queued, NOW_MS)), 0)
    var held = charged(scene.engine, "a")
    assert_equal(held.correction_at(0), Int64(10 * GIB))
    assert_equal(held.total_at(0), 11 * GIB)
    var refused = memory_refusal_at(scene.engine, "a")
    assert_refusal(
        refused,
        Optional[MemoryRefusal](MemoryRefusal("c-1", 11 * GIB, 10 * GIB, ROOM, 0, Int128(10 * GIB))),
    )
    assert_true(scene.engine.book.live.contains(JobId.parse("run-1")))
    assert_equal(leases_held(scene.engine.sched), 1)

    hear(scene.engine, "a", 2, GIB, NOW_MS + 2_000)
    var placed = scene.walk(queued, NOW_MS + 3_000)
    var lines = placed_on(placed)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "c-1@a")
    var after = charged(scene.engine, "a")
    assert_equal(after.correction_at(0), 0)


struct _Walked(Movable):
    var placed: List[String]
    var held: HostCharge
    var refused: Optional[MemoryRefusal]

    def __init__(out self, var placed: List[String], var held: HostCharge, var refused: Optional[MemoryRefusal]):
        self.placed = placed^
        self.held = held^
        self.refused = refused^


def _walked_with_action(used: UInt64) raises -> _Walked:
    var scene = Scene(Curves.On, "compile", 30_000, used)
    take_action(scene.engine, "a", "tool", 10 * GIB)
    var queued = one_job(scene.queue("c-1", "compile"))
    var placed = scene.walk(queued, NOW_MS)
    var held = charged(scene.engine, "a")
    var refused = memory_refusal_at(scene.engine, "a")
    return _Walked(placed_on(placed), held^, refused^)


# Asserts that a lease that is no job counts at its flat memory, and that a reading
# which does not show it lowers the sum: an action lease of 10 GiB on host `a`,
# beside a job of `compile` 30 s old, makes the host's `L` 10 GiB. When the reading
# shows both (11 GiB) the host term is 0, the sum is 11 GiB for the job's 30 s and
# the next job of `compile` is refused as `memory-curve` at offset 0 (11 GiB
# counted, its 10 GiB new, 20 GiB the limit). When the reading shows the job alone
# (1 GiB) the host term is -10 GiB, so the sum starts at 1 GiB, 10 GiB below `L`
# plus the job, and the job is placed. A VM is not given to the scheduler here: the
# rig takes action leases only, and the VM's booked memory reaches `L` by the same
# sum. Catches a lease that is no job left out of the sum, one counted again in the
# host term, and a term that cannot go below 0.
def test_an_action_lease_counts_at_its_flat_memory_and_a_reading_that_misses_it_lowers_the_sum() raises:
    var first = _walked_with_action(GIB + 10 * GIB)
    assert_equal(len(first.placed), 0)
    assert_equal(first.held.leases(), 10 * GIB)
    assert_equal(first.held.correction_at(0), 0)
    assert_equal(first.held.total_at(0), 11 * GIB)
    assert_refusal(first.refused, Optional[MemoryRefusal](MemoryRefusal("c-1", 11 * GIB, 10 * GIB, ROOM, 0, 0)))

    var second = _walked_with_action(GIB)
    assert_equal(len(second.placed), 1)
    assert_equal(second.placed[0], "c-1@a")
    assert_false(Bool(second.refused))
    assert_equal(second.held.leases(), 10 * GIB)
    assert_equal(second.held.correction_at(0), -Int64(10 * GIB))
    assert_equal(second.held.correction_at(62_000), 0)
    assert_equal(without_readings(second.held, 0), 21 * GIB)
    assert_equal(second.held.total_at(0), 11 * GIB)


# Asserts the stop level: a reading of host `a` at its schedulable memory (20 GiB)
# makes its sum 20 GiB at offset 0 (the running job's 1 GiB and the rest the host
# term), and every queued job is refused as `memory-curve` at offset 0 with that
# counted, what it is charged there new and 20 GiB the limit: a job of `compile`
# (10 GiB), a job of `short` (2 GiB) and a job that names its 1 GiB. A reading above
# the memory (24 GiB) refuses the same, counting the reading. Catches a job a full
# host still takes because it books little, and a limit that goes below zero.
def test_a_reading_at_the_memory_of_the_host_refuses_every_job() raises:
    var scene = Scene(Curves.On, "compile", 30_000, ROOM)
    var named = share(scene.tables, "n-1")
    var queued = List[JobRecord]()
    var news = List[UInt64]()
    queued.append(scene.queue("c-1", "compile"))
    news.append(10 * GIB)
    queued.append(named^)
    news.append(GIB)
    queued.append(scene.queue("s-1", "short"))
    news.append(2 * GIB)
    for i in range(len(queued)):
        var id = String(queued[i].id.as_str())
        assert_equal(len(scene.walk(one_job(queued[i].copy()), NOW_MS)), 0)
        var full = charged(scene.engine, "a")
        assert_equal(full.total_at(0), ROOM)
        assert_equal(full.correction_at(0), Int64(ROOM - GIB))
        var refused = memory_refusal_at(scene.engine, "a")
        assert_refusal(
            refused,
            Optional[MemoryRefusal](MemoryRefusal(id, ROOM, news[i], ROOM, 0, Int128(ROOM - GIB))),
        )
    hear(scene.engine, "a", 2, ROOM + 4 * GIB, NOW_MS - 500)
    var more = one_job(scene.queue("c-2", "compile"))
    assert_equal(len(scene.walk(more, NOW_MS)), 0)
    assert_refusal(
        memory_refusal(scene.engine, "a"),
        Optional[MemoryRefusal](MemoryRefusal("c-2", ROOM + 4 * GIB, 10 * GIB, ROOM, 0, 0)),
    )


struct _After(Movable):
    var job: List[UInt64]
    var total: List[UInt64]

    def __init__(out self, var job: List[UInt64], var total: List[UInt64]):
        self.job = job^
        self.total = total^


def _after(mut scene: Scene, on: String, heard_ms: UInt64, bytes: UInt64) raises -> _After:
    var run = JobId.parse("run-1")
    var memory = OrderedMap[String, UInt64]()
    memory.insert(String("run-1"), bytes)
    jobs_memory_heard(scene.engine, host(on), memory, at(heard_ms))
    assert_equal(len(scene.walk(List[JobRecord](), NOW_MS)), 0)
    var held = charged(scene.engine, "a")
    var offsets = ms_list(0, 2_000, 20_000, 29_999, 30_000, 62_000)
    var jobs = List[UInt64]()
    for ms in offsets:
        jobs.append(held.job_at(run, ms).value())
    return _After(jobs^, totals(held, offsets))


def _same(a: List[UInt64], b: List[UInt64]) -> Bool:
    # Whether the lists hold the same figures.
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _near(a: UInt64, b: UInt64) -> Bool:
    # Whether the figures differ by at most a byte.
    return (a - b if a > b else b - a) <= 1


# Asserts what a job's fresh report does to its term and to the sum: a job of
# `compile` 30 s old read at 3 GiB in use is 1 GiB for its next 30 s by its class
# and the other 2 GiB are the host term. Once its agent's beat on `a` reports it
# holding 3 GiB, 1 s old, its term is 3 GiB at every offset before its class's runs
# end (up to 29 999 ms) and 0 from 30 s, not 1 GiB plus a correction fading over 62
# s; the host term is 0, so the sum is 3 GiB up to 29 999 ms and 0 from 30 s. A
# report 15 000 ms old is still fresh and one 15 001 ms old is not, and a report
# heard from another host is not its own: each leaves the term as without a report.
# A report below the curve (0.5 GiB beside a reading of 3 GiB) leaves the term at
# the curve, 1 GiB for 30 s, and the host term takes the 2.5 GiB beyond the report:
# the sum is the one without a report plus the 0.5 GiB faded. Catches a report not
# read, one kept past its freshness, one taken from the wrong host, a report faded
# away after 62 s or held past the curve's end, one that lowers the term, and one
# added to the curve or to the host term.
def test_a_fresh_report_from_the_jobs_own_host_holds_its_term_at_the_report_to_the_curves_end() raises:
    var scene = Scene(Curves.On, "compile", 30_000, 3 * GIB)
    var unreported = _after(scene, "b", NOW_MS - 1_000, 3 * GIB)
    assert_equal(unreported.job[0], GIB)
    assert_equal(unreported.total[0], 3 * GIB)
    assert_equal(unreported.total[5], UInt64(0))
    var own = _after(scene, "a", NOW_MS - 1_000, 3 * GIB)
    var held = bytes_list(3 * GIB, 3 * GIB, 3 * GIB, 3 * GIB, 0, 0)
    assert_list(own.job, held, "own job")
    assert_list(own.total, held, "own total")
    assert_true(not _same(own.total, unreported.total), "the report changes the sum")
    var edge = _after(scene, "a", NOW_MS - 15_000, 3 * GIB)
    assert_list(edge.job, own.job, "report 15 000 ms old")
    assert_list(edge.total, own.total, "report 15 000 ms old")
    var stale = _after(scene, "a", NOW_MS - 15_001, 3 * GIB)
    assert_list(stale.job, unreported.job, "report 15 001 ms old")
    assert_list(stale.total, unreported.total, "report 15 001 ms old")

    var lower = _after(scene, "a", NOW_MS - 1_000, GIB // 2)
    assert_list(lower.job, bytes_list(GIB, GIB, GIB, GIB, 0, 0), "lower job")
    assert_equal(lower.total[0], 3 * GIB + GIB // 2)
    # `faded` rounds up for either sign, so the two sums differ by at most a byte
    # where they fade.
    var shortfall = Int64(GIB // 2)
    var offsets = ms_list(0, 2_000, 20_000, 29_999, 30_000)
    for i in range(5):
        var kept = UInt64(faded(shortfall, offsets[i]))
        assert_true(_near(lower.total[i], unreported.total[i] + kept), "the sums differ at " + String(offsets[i]))
    assert_equal(lower.total[5], UInt64(0))


# Asserts which jobs a reading is netted of: a reading of 2 GiB heard 1 s before the
# walk shows no memory of a job of `compile` that started 500 ms before the walk
# (after the reading), so the host term is the whole 2 GiB and the sum starts at 12
# GiB (the job's 10 GiB beside it); one that started 2 s before the walk (before the
# reading) is netted of its figure now (10 GiB, above the reading), so the host term
# is -8 GiB and the sum starts at the reading, 2 GiB. Catches a job started after
# the reading netted from it, which would hide the memory the reading shows, and a
# job the reading saw not netted. `a` also runs a job of nothing, started before the
# reading, so the reading saw a job and counts in full.
def test_a_job_started_after_the_reading_is_not_netted_from_it() raises:
    for trial in range(2):
        var age_ms = UInt64(500) if trial == 0 else UInt64(2_000)
        var correction = Int64(2 * GIB) if trial == 0 else -Int64(8 * GIB)
        var total = 12 * GIB if trial == 0 else 2 * GIB
        var scene = Scene(Curves.On, "compile", age_ms, 2 * GIB)
        _ = running(scene.engine, "a", "keeper", Optional[JobRecord](), 0, Optional[UInt64](10_000))
        assert_equal(len(scene.walk(List[JobRecord](), NOW_MS)), 0)
        var held = charged(scene.engine, "a")
        assert_equal(held.correction_at(0), correction)
        assert_equal(held.total_at(0), total)


struct _Canary(Movable):
    var placed: List[String]
    var a: Bool
    var b: Bool

    def __init__(out self, var placed: List[String], a: Bool, b: Bool):
        self.placed = placed^
        self.a = a
        self.b = b


# The walk of two queued jobs of `compile` over hosts `a` and `b`, each held to 20
# GiB, each running a job of `compile` 30 s old and heard to show 1 GiB, under
# `curves` and `curve`, with the reading of `a` heard at `heard_ms` and `a` held to
# `capacity_a`: where each job was placed, and whether `a` and `b` have a charge.
def _canary(curves: Curves, var curve: CurveSettings, heard_ms: UInt64, capacity_a: Optional[UInt64]) raises -> _Canary:
    var w = world(curves, curve^, names_of("a", "b"), BIG)
    var flat = flat_of("compile", BIG)
    var model = queued_of(w.tables, "model", "compile")
    var booked = List[Tuple[String, Booked]]()
    for name in names_of("a", "b"):
        var job = "run-" + name
        var held = running(w.engine, name, job, Optional[JobRecord](model.copy()), flat, Optional[UInt64](30_000))
        booked.append(Tuple[String, Booked](name.copy(), held^))
    hear(w.engine, "a", 1, GIB, heard_ms)
    hear(w.engine, "b", 1, GIB, NOW_MS - 1_000)
    var open = open_of(offer_ab(capacity_a, Optional[UInt64](ROOM)))
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "c-1", "compile"))
    queued.append(queued_of(w.tables, "c-2", "compile"))
    var placed = walk(w.engine, queued, open, booked, NOW_MS)
    return _Canary(placed_on(placed), Bool(charge(w.engine, "a")), Bool(charge(w.engine, "b")))


def _is(got: _Canary, placed: List[String], a: Bool, b: Bool) -> Bool:
    if len(got.placed) != len(placed):
        return False
    for i in range(len(placed)):
        if got.placed[i] != placed[i]:
            return False
    return got.a == a and got.b == b


def _lines(*lines: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        out.append(line)
    return out^


# Asserts which hosts are judged: with host `a` named for memory under `on` and a
# reading of it 1 s old, a queued job of `compile` is placed on `a` beside the
# running job (the charge fits it) and the second is refused there; naming `b`
# instead places the first job on `b` and none on `a`; and every host with a
# reading and a capacity has a charge whether it is named or not. With no host
# named, both hosts are judged, so the second job is placed on the host the first
# did not fill, and the two hosts hold one job each. Catches a judgement that
# reaches a host not named, one that reaches none, and an absent list that judges no
# host.
def test_only_the_named_host_is_judged_by_its_charge() raises:
    var fresh = NOW_MS - 1_000
    var named_a = _canary(Curves.On, naming(names_of("a")), fresh, Optional[UInt64](ROOM))
    assert_true(_is(named_a, _lines("c-1@a"), True, True), "a named")
    var named_b = _canary(Curves.On, naming(names_of("b")), fresh, Optional[UInt64](ROOM))
    assert_true(_is(named_b, _lines("c-1@b"), True, True), "b named")

    var none_named = _canary(Curves.On, CurveSettings(), fresh, Optional[UInt64](ROOM))
    assert_true(none_named.a and none_named.b)
    assert_equal(len(none_named.placed), 2)
    var hosts = List[String]()
    for line in none_named.placed:
        var parts = line.split("@")
        hosts.append(String(parts[1]))
    _sort(hosts)
    assert_equal(len(hosts), 2)
    assert_equal(hosts[0], "a")
    assert_equal(hosts[1], "b")


# Asserts what leaves a host on its flat booking: a host not named (another host
# named, or a name that no host answers to), a named host that books no CPU by
# curve (the curve hosts name `b` alone), and a named host under `shadow` and under
# `off` each place nothing, as the flat bookings (12.25 GiB and 12.25 GiB on 20 GiB)
# leave no room. A named host under `on` is judged by its last reading whether it
# is 15 s old (15 000 ms) or older (15 001 ms): the reading stands until a newer
# one comes, and the job is placed on it by its charge. The host has a charge
# wherever it has a fresh reading and a capacity, under `shadow` as under `on`, and
# under no mode `off`; under `shadow`, which judges no host, a reading 15 001 ms old
# gives it none. Catches the judgement of a host the settings leave out, of a mode
# that only watches, a judged host put back on the flat booking by a late reading,
# and a late reading taken into the shadow's charge of a host the walk does not
# judge.
def test_a_host_not_named_or_not_booking_by_curve_is_booked_flat_and_a_late_reading_stands() raises:
    var fresh = NOW_MS - 1_000
    var room = Optional[UInt64](ROOM)
    var flat_hosts = naming(names_of("a"))
    flat_hosts.hosts = CurveHosts(_hosts("b"))
    var nothing = List[String]()
    var another = _canary(Curves.On, naming(names_of("z")), fresh, room)
    assert_true(_is(another, nothing, True, True), "another host")
    var not_curve = _canary(Curves.On, flat_hosts^, fresh, room)
    assert_true(_is(not_curve, nothing, True, True), "not a curve host")
    var shadowed = _canary(Curves.Shadow, naming(names_of("a")), fresh, room)
    assert_true(_is(shadowed, nothing, True, True), "shadow")
    var off = _canary(Curves.Off, naming(names_of("a")), fresh, room)
    assert_true(_is(off, nothing, False, False), "off")
    var edge = _canary(Curves.Shadow, naming(names_of("a")), NOW_MS - 15_000, room)
    assert_true(_is(edge, nothing, True, True), "shadow, 15 000 ms")
    var late = _canary(Curves.Shadow, naming(names_of("a")), NOW_MS - 15_001, room)
    assert_true(_is(late, nothing, False, True), "shadow, 15 001 ms")

    for trial in range(2):
        var heard_ms = NOW_MS - 15_000 if trial == 0 else NOW_MS - 15_001
        var judged = _canary(Curves.On, naming(names_of("a")), heard_ms, room)
        assert_true(_is(judged, _lines("c-1@a"), True, True), "on, heard " + String(heard_ms))


# Asserts a host the room does not hold to a memory capacity: with no capacity
# offered for `a`, it has no charge and no memory judgement, so both queued jobs are
# placed on it when only `a` is named (the room does not limit it, and the flat
# bookings of `b` leave it no room). With no host named, `b` is judged too and has
# its charge while `a` has none, and both jobs are placed. Catches a charge made for
# a host with no capacity to hold it to.
def test_a_named_host_with_no_capacity_has_no_charge() raises:
    var unheld = NOW_MS - 1_000
    var none = Optional[UInt64]()
    var named = _canary(Curves.On, naming(names_of("a")), unheld, none)
    assert_true(_is(named, _lines("c-1@a", "c-2@a"), False, True), "a named")
    var every = _canary(Curves.On, CurveSettings(), unheld, none)
    assert_equal(len(every.placed), 2)
    assert_false(every.a)
    assert_true(every.b)


struct _Line(Copyable, Movable):
    var job: String
    var host: String
    var memory: UInt64

    def __init__(out self, var job: String, var host: String, memory: UInt64):
        self.job = job^
        self.host = host^
        self.memory = memory


# The walk of a queue of five jobs of four classes over hosts `a` and `b`, each held
# to 40 GiB and running a job (of `compile` and of `link`) and heard to show 1 GiB,
# under `on` with `curve`: each placement as job, host and flat memory.
def _queue_under(var curve: CurveSettings) raises -> List[_Line]:
    var w = world(Curves.On, curve^, names_of("a", "b"), BIG)
    var flat = flat_of("compile", BIG)
    var booked = List[Tuple[String, Booked]]()
    var specs = List[Tuple[String, String, String, UInt64]]()
    specs.append(Tuple[String, String, String, UInt64](String("a"), String("run-a"), String("compile"), UInt64(30_000)))
    specs.append(Tuple[String, String, String, UInt64](String("b"), String("run-b"), String("link"), UInt64(10_000)))
    for spec in specs:
        var model = queued_of(w.tables, "model-" + spec[0], spec[2])
        var held = running(w.engine, spec[0], spec[1], Optional[JobRecord](model^), flat, Optional[UInt64](spec[3]))
        booked.append(Tuple[String, Booked](spec[0], held^))
        hear(w.engine, spec[0], 1, GIB, NOW_MS - 1_000)
    var open = open_of(offer_ab(Optional[UInt64](2 * ROOM), Optional[UInt64](2 * ROOM)))
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "c-1", "compile"))
    queued.append(queued_of(w.tables, "l-1", "link"))
    queued.append(queued_of(w.tables, "p-1", "spike"))
    queued.append(queued_of(w.tables, "h-1", "short"))
    queued.append(queued_of(w.tables, "c-2", "compile"))
    var placed = walk(w.engine, queued, open, booked, NOW_MS)
    var out = List[_Line]()
    for one in placed:
        out.append(_Line(String(one.job.as_str()), String(one.host.as_str()), memory_of(one.booked)))
    return out^


def _same_queue(a: List[_Line], b: List[_Line]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i].job != b[i].job or a[i].host != b[i].host or a[i].memory != b[i].memory:
            return False
    return True


# Asserts that an absent memory host list is every host: with `memory_hosts`
# absent, with the curve hosts named and no memory host, and with both hosts named
# for memory, the queue of five jobs is placed job for job as with the default
# settings, each on the same host with the same flat booking, and the queue is not
# empty. Catches an absent list that judges fewer hosts than naming every one.
def test_with_no_memory_host_every_curve_host_is_judged_as_when_all_are_named() raises:
    var base = _queue_under(CurveSettings())
    assert_true(len(base) > 0)
    var curve_hosts = CurveSettings()
    curve_hosts.hosts = CurveHosts(_hosts("a", "b"))
    assert_true(_same_queue(_queue_under(curve_hosts^), base), "curve hosts named")
    assert_true(_same_queue(_queue_under(naming(names_of("a", "b"))), base), "memory hosts named")


# The walk of two queued jobs of `compile` over hosts `a` and `b`, each of 16 GiB at
# the scheduler and held to 40 GiB by the room, each running a job of `compile` 30 s
# old (12.25 GiB booked) and heard to show 1 GiB, under `on` with `curve`: the
# placements, and what the scheduler refused of `a` and of `b` for memory (its
# booked-memory guard and its predicted-memory test).
def _squeeze(var curve: CurveSettings) raises -> Tuple[List[String], Tuple[UInt64, UInt64]]:
    var w = world(Curves.On, curve^, names_of("a", "b"), 16 * GIB)
    var flat = flat_of("compile", 16 * GIB)
    var booked = List[Tuple[String, Booked]]()
    for name in names_of("a", "b"):
        var job = "run-" + name
        var model = queued_of(w.tables, "model-" + name, "compile")
        var held = running(w.engine, name, job, Optional[JobRecord](model^), flat, Optional[UInt64](30_000))
        booked.append(Tuple[String, Booked](name.copy(), held^))
        hear(w.engine, name, 1, GIB, NOW_MS - 1_000)
    var open = open_of(offer_ab(Optional[UInt64](40 * GIB), Optional[UInt64](40 * GIB)))
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "c-1", "compile"))
    queued.append(queued_of(w.tables, "c-2", "compile"))
    var placed = walk(w.engine, queued, open, booked, NOW_MS)
    var refused = take_refused(w.engine)
    var on_a = refused.count(host("a"), RefusalKind.BookedMemory) + refused.count(host("a"), RefusalKind.PredictedMemory)
    var on_b = refused.count(host("b"), RefusalKind.BookedMemory) + refused.count(host("b"), RefusalKind.PredictedMemory)
    return Tuple[List[String], Tuple[UInt64, UInt64]](placed_on(placed), Tuple[UInt64, UInt64](on_a, on_b))


# Asserts that the scheduler is told to leave a host's memory to the walk only for
# the hosts the walk judges: on two hosts of 16 GiB at the scheduler, each running a
# job that books 12.25 GiB, with the room holding each to 40 GiB, a queued job of
# `compile` that the scheduler's flat memory guard would refuse on either host (24.5
# GiB on 16 GiB) is placed on `a` when `a` is named, both jobs of the walk with it,
# while `b`, not named, still refuses each for memory at the scheduler. With no host
# named both hosts are judged: both jobs are placed and the scheduler refuses
# neither host for memory. Catches a scheduler told to skip a host the walk does not
# judge, and one never told.
def test_the_scheduler_leaves_memory_to_the_walk_only_on_the_hosts_the_walk_judges() raises:
    var named = _squeeze(naming(names_of("a")))
    assert_equal(len(named[0]), 2)
    assert_equal(named[0][0], "c-1@a")
    assert_equal(named[0][1], "c-2@a")
    assert_equal(named[1][0], UInt64(0))
    assert_true(named[1][1] > 0)
    var every = _squeeze(CurveSettings())
    assert_equal(len(every[0]), 2)
    assert_equal(every[1][0], UInt64(0))
    assert_equal(every[1][1], UInt64(0))


# Asserts the jobs the sum counts as the pass holds them: on a host `a` named for
# memory, a job of `compile` 30 s old (1 GiB for 30 s), a job of `short` 10 s old (2
# GiB for 10 s, below its flat booking), a job that names its memory (1 GiB for its
# life, 5 s old) and a job of `compile` placed and not started (10 GiB for 20 s and
# 1 GiB for 40, and nothing seen of it in the reading) make the jobs' part, and a
# reading 512 MiB above what the started jobs show (4 GiB) makes the host term 512
# MiB. The jobs' part is the four terms added: 14 GiB for 10 s, 12 GiB for 10, 3 GiB
# for 10, 2 GiB for 30 s, and the named job's 1 GiB after, for good. Catches a job
# with no class or no start dropped from the sum, a flat-shaped class charged its
# flat booking while it holds less, a named job that ends with a curve, and an
# unstarted job counted in what the reading has seen.
def test_a_job_with_no_class_or_no_start_or_a_flat_shaped_class_is_charged_as_the_pass_holds_it() raises:
    var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
    var flat = flat_of("compile", BIG)
    var short_flat = flat_of("short", BIG)
    var compile = queued_of(w.tables, "model-c", "compile")
    var short = queued_of(w.tables, "model-s", "short")
    var booked = List[Tuple[String, Booked]]()
    var b1 = running(w.engine, "a", "run-1", Optional[JobRecord](compile.copy()), flat, Optional[UInt64](30_000))
    booked.append(Tuple[String, Booked](String("a"), b1^))
    var b2 = running(w.engine, "a", "run-2", Optional[JobRecord](short^), short_flat, Optional[UInt64](10_000))
    booked.append(Tuple[String, Booked](String("a"), b2^))
    var b3 = running(w.engine, "a", "run-3", Optional[JobRecord](), GIB, Optional[UInt64](5_000))
    booked.append(Tuple[String, Booked](String("a"), b3^))
    var b4 = running(w.engine, "a", "run-4", Optional[JobRecord](compile^), flat, Optional[UInt64]())
    booked.append(Tuple[String, Booked](String("a"), b4^))
    assert_true(2 * GIB < short_flat)
    var seen = GIB + 2 * GIB + GIB
    hear(w.engine, "a", 1, seen + 512 * MIB, NOW_MS - 1_000)
    var open = open_of(offer_a(Optional[UInt64](2 * ROOM)))
    assert_equal(len(walk(w.engine, List[JobRecord](), open, booked, NOW_MS)), 0)
    var held = charged(w.engine, "a")
    assert_equal(held.leases(), UInt64(0))
    assert_equal(held.correction_at(0), Int64(512 * MIB))
    var jobs = List[UInt64]()
    for ms in [0, 9_999, 10_000, 19_999, 20_000, 29_999, 30_000, 59_999, 60_000, 10_000_000]:
        jobs.append(without_readings(held, UInt64(ms)))
    var a = 14 * GIB
    var b = 12 * GIB
    var c = 3 * GIB
    var d = 2 * GIB
    assert_list(jobs, bytes_list(a, a, b, b, c, c, d, d, GIB, GIB))


def main() raises:
    test_every_class_with_a_kept_run_is_charged_its_curve_from_its_age()
    test_a_job_past_its_peak_is_charged_less_than_flat_and_a_queued_job_fits_beside_it()
    test_a_job_before_its_peak_is_charged_its_peak_and_one_that_fills_the_host_exactly_fits()
    test_jobs_whose_peaks_come_at_different_ages_share_a_host()
    test_a_slow_job_is_charged_below_its_coming_peak_and_the_next_walk_refuses_once_its_memory_rises()
    test_the_sum_is_the_jobs_terms_plus_the_leases_and_the_readings_correction_at_every_offset()
    test_a_job_above_its_profile_raises_the_sum_and_stays_live()
    test_an_action_lease_counts_at_its_flat_memory_and_a_reading_that_misses_it_lowers_the_sum()
    test_a_reading_at_the_memory_of_the_host_refuses_every_job()
    test_a_fresh_report_from_the_jobs_own_host_holds_its_term_at_the_report_to_the_curves_end()
    test_a_job_started_after_the_reading_is_not_netted_from_it()
    test_only_the_named_host_is_judged_by_its_charge()
    test_a_host_not_named_or_not_booking_by_curve_is_booked_flat_and_a_late_reading_stands()
    test_a_named_host_with_no_capacity_has_no_charge()
    test_with_no_memory_host_every_curve_host_is_judged_as_when_all_are_named()
    test_the_scheduler_leaves_memory_to_the_walk_only_on_the_hosts_the_walk_judges()
    test_a_job_with_no_class_or_no_start_or_a_flat_shaped_class_is_charged_as_the_pass_holds_it()
    print("test_memory_room: PASS")
