# =============================================================================
# test_memory_rest_of_life.mojo: a host's jobs summed over the rest of their lives,
# under `--placement-curves on`: each job on a host is, at each offset ahead, the
# mean of what its class's kept runs still running at the age it will be there held
# then (a run that has ended is left out), so the growth a compile has still to
# make is in the sum at the offset it makes it at, and a queued job is placed only
# when that sum and its own curve fit the host together at every point. The tests
# model the class in the test itself (`_full`, `_short` and `_curve_half_mib`) and
# compare the sum with it second by second, so the sum is exact.
#
# The port of crates/js-sched-placer/src/memory_rest_of_life_tests.rs: the tests
# the_model_of_the_class_is_the_sum_s_curve,
# a_compile_is_refused_where_the_compiles_on_the_host_will_grow_past_its_room,
# a_compile_is_refused_at_once_where_the_compiles_curves_with_the_reading_fill_the_host and
# a_compile_is_placed_where_the_growth_to_come_fits.
#
# The rig is the farm's: Mojo compiles of one class, `so`, on a host that books
# 219,119 MiB and whose reading shows 16,445 MiB beyond what its jobs hold. The
# class's 64 kept runs are compiles that grow from 2 GiB for as long as they run, a
# point every 32 s: 32 full compiles of 3,008 s (94 points) that grow to 20,480 MiB
# at their end and 32 short ones of 1,216 s (38 points) that grow to 12,288 MiB at
# theirs. Compiles of the class run on the host, placed two minutes apart, and each
# is a full one: each reports what a full compile holds at its age.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
#   - The first point over of `_first_over` is a `_Over` struct, the figures of a refusal.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_memory import jobs_memory_heard
from js_placer.memory_charge import HostCharge
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run_at, queued_of, run_booking
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    assert_refusal,
    charge,
    hear,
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
from js_sched.ordered import OrderedMap
from js_sizing import GIB, MIB, faded

# The farm time of the walks, in milliseconds.
comptime NOW_MS: UInt64 = 5_000_000
# What host `a` books: its schedulable memory, as the farm's hosts booked it.
comptime ROOM: UInt64 = 219_119 * MIB
# What `a`'s reading shows beyond what its jobs hold, in MiB.
comptime RESIDUAL_MIB: UInt64 = 16_445
# The seconds of a point of the class's memory series.
comptime EVERY: UInt32 = 32
# What each job of the class on `a` books flat.
comptime FLAT: UInt64 = 20 * GIB


def _compile_point(n: UInt64, points: UInt64, peak: UInt64) -> UInt64:
    # Point `n` of a compile of `points` points, in MiB: 2,048 MiB at its first, growing evenly to `peak` at its last.
    return 2_048 + (peak - 2_048) * n // (points - 1)


def _compile(points: UInt32, peak: UInt32) -> List[UInt32]:
    # The series of a compile of `points` points a point every `EVERY` seconds, in MiB.
    var out = List[UInt32]()
    for n in range(Int(points)):
        out.append(UInt32(_compile_point(UInt64(n), UInt64(points), UInt64(peak))))
    return out^


def _full(j: UInt64) -> UInt64:
    # What a full compile holds at point `j` of its series, in MiB, 0 once it has ended.
    if j >= 94:
        return 0
    return _compile_point(j, 94, 20_480)


def _short(j: UInt64) -> UInt64:
    # What a short compile holds at point `j` of its series, in MiB, 0 once it has ended.
    if j >= 38:
        return 0
    return _compile_point(j, 38, 12_288)


def _full_at(age_s: UInt64) -> UInt64:
    # What a full compile holds `age_s` seconds old, in MiB; 0 once it has ended.
    return _full(age_s // UInt64(EVERY))


def _teach(mut engine: Engine, mut tables: Tables) raises:
    # Teaches the engine's history `so`: 64 runs, a full compile and a short one by turns.
    for n in range(64):
        var points = _compile(94, 20_480) if n % 2 == 0 else _compile(38, 12_288)
        var id = "so-" + (String("0") if n < 10 else String("")) + String(n)
        var job = memory_run_at(tables, id, "so", EVERY, points)
        assert_true(observe(engine.sizes, job, run_booking()), id)


def _ages(count: UInt64) -> List[UInt64]:
    # The ages of `count` compiles on `a` at `NOW_MS`, in seconds: placed two minutes apart, the youngest two minutes old.
    var out = List[UInt64]()
    for n in range(1, Int(count) + 1):
        out.append(120 * UInt64(n))
    return out^


struct _Host(Movable):
    # Host `a`, whose memory the walk judges by its charge, with full compiles of `so` of `ages` running on it, each reporting what a full compile holds at its age, and the reading of `a` showing `RESIDUAL_MIB` beside them, both heard 1 s before `NOW_MS`; and one compile of the class queued.
    var engine: Engine
    var booked: List[Tuple[String, Booked]]
    var queued: JobRecord

    def __init__(out self, ages: List[UInt64]) raises:
        var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
        _teach(w.engine, w.tables)
        var model = queued_of(w.tables, "model", "so")
        self.booked = List[Tuple[String, Booked]]()
        var reports = OrderedMap[String, UInt64]()
        var used = UInt64(0)
        for n in range(len(ages)):
            var name = "so-on-a-" + (String("0") if n < 10 else String("")) + String(n)
            var on = running(
                w.engine, "a", name, Optional[JobRecord](model.copy()), FLAT, Optional[UInt64](ages[n] * 1_000)
            )
            self.booked.append(Tuple[String, Booked](String("a"), on^))
            var bytes = _full_at(ages[n]) * MIB
            reports.insert(name^, bytes)
            used += bytes
        used += RESIDUAL_MIB * MIB
        hear(w.engine, "a", 1, used, NOW_MS - 1_000)
        jobs_memory_heard(w.engine, host("a"), reports, at(NOW_MS - 1_000))
        self.queued = queued_of(w.tables, "so-next", "so")
        var spare = Tables()
        self.engine = w^.split(spare)

    def walk(mut self) raises -> Tuple[List[String], Optional[MemoryRefusal]]:
        # Walks the queued compile over `a` at `NOW_MS`: where it was placed, and the `memory-curve` refusal of `a`.
        var open = open_of(offer_a(Optional[UInt64](ROOM)))
        var queued = List[JobRecord]()
        queued.append(self.queued.copy())
        var decided = walk(self.engine, queued, open, self.booked, NOW_MS)
        return Tuple[List[String], Optional[MemoryRefusal]](placed_on(decided), memory_refusal_at(self.engine, "a"))

    def charge(mut self) raises -> HostCharge:
        # `a`'s sum as a walk at `NOW_MS` that places nothing finds it.
        var open = open_of(offer_a(Optional[UInt64](ROOM)))
        var decided = walk(self.engine, List[JobRecord](), open, self.booked, NOW_MS)
        assert_equal(len(decided), 0)
        return charge(self.engine, "a").value().copy()


def _curve_half_mib(age_s: UInt64, t_s: UInt64) -> UInt64:
    # What a job of the class `age_s` seconds old is, `t_s` seconds on, in half MiB: the mean of the class's runs still running at the point its age is in then (all 64 before the short runs' 38th point ends at 1,216 s, the 32 full ones after), whatever the job's age now.
    var point = (age_s + t_s) // UInt64(EVERY)
    if point < 38:
        return _full(point) + _short(point)
    return 2 * _full(point)


def _modelled(ages: List[UInt64], t_s: UInt64) -> UInt64:
    # The sum of the jobs of `ages`, `t_s` seconds ahead, in bytes, from the model.
    var half = UInt64(0)
    for age in ages:
        half += _curve_half_mib(age, t_s)
    return half * MIB // 2


struct _Over(Copyable, Movable):
    var counted: UInt64
    var new: UInt64
    var offset_ms: UInt64

    def __init__(out self, counted: UInt64, new: UInt64, offset_ms: UInt64):
        self.counted = counted
        self.new = new
        self.offset_ms = offset_ms


def _residual_at(t_s: UInt64) -> UInt64:
    # What the residual adds to the host's sum `t_s` seconds ahead, in bytes: the reading's `RESIDUAL_MIB` beyond the jobs, faded to nothing from the 62nd second (`faded`).
    return UInt64(faded(Int64(RESIDUAL_MIB * MIB), t_s * 1_000))


def _first_over(ages: List[UInt64]) -> Optional[_Over]:
    # The sum of the compiles and the refusal of the queued compile, by the model: the first 32 s point of the queued compile at which the fullest the compiles on the host get over it, the residual faded in, and the point itself do not fit `ROOM`, as the counted figure, the new one and the offset in ms, or none when every point fits. Each compile is at least what it reports (a full compile's figure at its age) while its curve runs, which its curve, the mean of the runs, is never below.
    for point in range(0, 94):
        var new = _curve_half_mib(0, UInt64(point) * 32) * MIB // 2
        var from_ = UInt64(point) * 32
        var most = UInt64(0)
        var first = UInt64(0)
        for k in range(32):
            var total = _modelled(ages, from_ + UInt64(k)) + _residual_at(from_ + UInt64(k))
            if total > most:
                most = total
                first = UInt64(k)
        if most + new > ROOM:
            return Optional[_Over](_Over(most, new, (from_ + first) * 1_000))
    return Optional[_Over]()


# Asserts the rig and the model: a job of the class new, and jobs 120 s, 1,200 s and 1,320 s old
# (the last of which the short runs did not reach), are the model's curves at each of the
# seconds a point of 32 s starts at, a point before and a point after, to the end of the runs; the
# full compiles' 20,480 MiB at the 3,008th second is the last point. Catches a curve that counts a
# run that had ended as holding what it held, or as holding 0 (half a full compile after the short
# runs' end for a job younger than them), and a point read at the wrong age.
def test_the_model_of_the_class_is_the_sum_s_curve() raises:
    var ages = List[UInt64]()
    ages.append(120)
    ages.append(1_200)
    ages.append(1_320)
    var a = _Host(ages)
    var held = a.charge()
    var jobs = names_of("so-on-a-00", "so-on-a-01", "so-on-a-02")
    for n in range(3):
        var job = JobId.parse(jobs[n])
        for t in range(62, 3_100, 7):
            var found = held.job_at(job, UInt64(t) * 1_000).value()
            assert_equal(found, _curve_half_mib(ages[n], UInt64(t)) * MIB // 2, jobs[n] + " " + String(t))
    assert_equal(_full(93), UInt64(20_480))
    assert_equal(_short(37), UInt64(12_288))


def _refused_by_the_model(ages: List[UInt64]) raises -> _Over:
    # Walks the queued compile over a host with the compiles of `ages` and returns the figures of its `memory-curve` refusal, the counted figure, the new one and the offset in ms, after asserting they are the model's (`_first_over`), that its correction there is the residual's, faded, and that the host's sum is the model's, second by second, from the 62nd to the end of the runs.
    var a = _Host(ages)
    var walked = a.walk()
    assert_equal(len(walked[0]), 0)
    var over = _first_over(ages).value().copy()
    var correction = Int128(_residual_at(over.offset_ms // 1_000))
    assert_refusal(
        walked[1],
        Optional[MemoryRefusal](
            MemoryRefusal(String("so-next"), over.counted, over.new, ROOM, over.offset_ms, correction)
        ),
    )
    var held = charge(a.engine, "a").value().copy()
    for t in range(62, 3_100):
        assert_equal(held.total_at(UInt64(t) * 1_000), _modelled(ages, UInt64(t)), String(t))
    return over^


# Asserts a compile is refused on a host whose compiles, each over the rest of its life, will fill
# it: the host's sum is the model's, second by second from the 62nd to the end of the runs (the 19
# compiles, each the mean of the runs still running at each point, the ended left out), and the
# twentieth is refused as `memory-curve` at the first point of its own curve where that sum and its
# figure do not fit 219,119 MiB, the 8th (offset 248 s, past the fade, so with no correction), with
# the model's figures there, 226,053,586,944 bytes beside its 3,890,216,960. Catches a running job
# charged the most its class held from an age to its end at every offset, the growth still to
# come after an offset charged at it, and the first point over mistaken for the largest.
def test_a_compile_is_refused_where_the_compiles_on_the_host_will_grow_past_its_room() raises:
    var over = _refused_by_the_model(_ages(19))
    assert_equal(over.counted, UInt64(226_053_586_944))
    assert_equal(over.new, UInt64(3_890_216_960))
    assert_equal(over.offset_ms, UInt64(248_000))


# Asserts a report is held and never below the curve: the 20 compiles, 2 to 40 minutes old, each
# charged the larger of its curve and what it reports (a full compile's figure at its age, which
# the curve, the mean of all the runs, is never under while it runs), hold 230,603,358,208 bytes
# at once with the reading's 16,445 MiB beside them, over the 219,119 MiB the host books before
# the twenty-first compile's 2,048 MiB: it is refused as `memory-curve` at the first point of its
# curve, offset 0, the correction there the residual's 16,445 MiB whole. The sum from the 62nd
# second is the model's. Where a report lowered a term by fading (the compiles under 1,216 s old
# reported less than their curve) the sum at offset 0 was 222,283,431,936 bytes and the refusal
# came at the fourth point, 120 s ahead. Catches a report that lowers a term below its curve.
def test_a_compile_is_refused_at_once_where_the_compiles_curves_with_the_reading_fill_the_host() raises:
    var over = _refused_by_the_model(_ages(20))
    assert_equal(over.counted, UInt64(230_603_358_208))
    assert_equal(over.new, UInt64(2_147_483_648))
    assert_equal(over.offset_ms, UInt64(0))


# Asserts the boundary: a host with six of the compiles (2 to 12 minutes old), whose growth to
# come and the new compile's curve fit its room (no point of the model is over), places the queued
# compile, and refuses nothing. Catches a sum that refuses every compile beside growing ones.
def test_a_compile_is_placed_where_the_growth_to_come_fits() raises:
    var ages = _ages(6)
    assert_false(Bool(_first_over(ages)))
    var a = _Host(ages)
    var walked = a.walk()
    assert_equal(len(walked[0]), 1)
    assert_equal(walked[0][0], "so-next@a")
    assert_false(Bool(walked[1]))


def main() raises:
    test_the_model_of_the_class_is_the_sum_s_curve()
    test_a_compile_is_refused_where_the_compiles_on_the_host_will_grow_past_its_room()
    test_a_compile_is_refused_at_once_where_the_compiles_curves_with_the_reading_fill_the_host()
    test_a_compile_is_placed_where_the_growth_to_come_fits()
    print("test_memory_rest_of_life: PASS")
