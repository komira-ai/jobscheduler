# =============================================================================
# test_sizes_profile_more.mojo: the second half of the tests of the profiles a
# class learns in shadow: what a run that did not succeed, a series the learner
# cannot trust, a slowed run and a phased class teach, and what the check line
# says about them.
#
# Ported from crates/js-sched-placer/src/sizes_profile_tests.rs
# The first eight tests of that file (the modes, off, shadow, a run observed
# from the history and the four teaching tests) are in test_sizes_profile.mojo.
# Not ported: the_engine_builds_its_history_with_the_curves_setting (it builds
# an `Engine`, which has no Mojo port).
#
# Differences from the Rust code:
#   - The `tweak` closure of `run_with` is `run_output` (what the run ends
#     with) changed in place and given to `run_ended`.
#   - The tracing subscriber is the `PlaceLog` of the history (`sizes.log`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.sizes_base import bounds_of, key_of, millis
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import freed_run, observe
from js_placer.sizes_on import set_bounds, sized, sized_from
from js_placer.testing import Tables
from js_placer.testing_curves import queued_of
from js_placer.testing_profile import (
    PREFIX,
    bk,
    checked,
    class_of,
    cpu_series,
    good,
    good_like,
    memory_series,
    phased,
    run_ended,
    run_output,
    run_with,
    sizes_with,
)
from js_placer.testing_sizes import GIB, capacity
from js_jobs import CpuThrottle, JobRecord, Output, ResourceUsage, SizedFrom
from js_sizing import Day
from js_types import CpuSeries, MemorySeries
from js_types.sched import Resources as Capacity


def _u16s(value: UInt16, count: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(count):
        out.append(value)
    return out^


def _u32s(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _padded(n: Int, width: Int) -> String:
    var text = String(n)
    while text.byte_length() < width:
        var joined = "0" + text
        text = joined^
    return text^


def _no_cpu() -> Optional[CpuSeries]:
    return Optional[CpuSeries]()


def _no_memory() -> Optional[MemorySeries]:
    return Optional[MemorySeries]()


def _cpu(points: List[UInt16], partial: Bool) raises -> Optional[CpuSeries]:
    return Optional[CpuSeries](cpu_series(points, partial))


def _memory(points: List[UInt32], partial: Bool) raises -> Optional[MemorySeries]:
    return Optional[MemorySeries](memory_series(points, partial))


# The tweaks of the Rust tests, each changing what the host reported.
def _pressure(mut output: Output, ns: UInt64):
    var usage = output.usage.value().copy()
    usage.cpu_pressure_some_ns = Optional[UInt64](ns)
    output.usage = Optional[ResourceUsage](usage^)


def _contended(mut output: Output):
    _pressure(output, 5_000_000_000)


def _held_at_a_ceiling(mut output: Output):
    var usage = output.usage.value().copy()
    usage.cpu_throttle = Optional[CpuThrottle](CpuThrottle(100, 100))
    output.usage = Optional[ResourceUsage](usage^)


def _cpu_run(
    mut tables: Tables, id: String, class_: String, points: List[UInt16], tweak: Int
) raises -> JobRecord:
    # tweak: 0 none, 1 contended, 2 held at a ceiling.
    var output = run_output(0, _cpu(points, False), _no_memory())
    if tweak == 1:
        _contended(output)
    elif tweak == 2:
        _held_at_a_ceiling(output)
    return run_ended(tables, id, class_, 0, output^)


# Asserts that a run that did not succeed teaches no profile and logs `not-a-success` for both
# dimensions, and starts no class. Catches a failed run learned as a sample of what the class
# uses.
def test_a_run_that_did_not_succeed_is_not_learned() raises:
    var tables = Tables()
    var failed = run_with(
        tables,
        "f0",
        "f",
        1,
        _cpu(_u16s(16, 10), False),
        _memory(_u32s(1024, 10), False),
    )
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    freed_run(sizes, failed^, bk())
    var logged = checked(log)
    assert_equal(len(logged), 1)
    assert_equal(
        logged[0],
        PREFIX
        + " job=f0 class=f cpu=\"not-a-success\" memory=\"not-a-success\""
        + " memory_peak_offset_ms=0",
    )
    assert_equal(sizes.profiles.value().classes.len(), 0)


# Asserts that a series the learner cannot trust is skipped and says why: none recorded, one
# that misses the run's start (for CPU and for memory), a CPU series whose total is far from
# the run's exact CPU time, and a run with no exact CPU time; the dimension with a whole
# series is learned beside the skipped one. Catches a partial series learned as a run with an
# idle start, and a CPU series learned that the run's own CPU time contradicts.
def test_a_series_that_is_missing_partial_or_disagreeing_is_skipped() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var skipped = List[JobRecord]()
    skipped.append(run_with(tables, "s0", "s", 0, _no_cpu(), _no_memory()))
    skipped.append(
        run_with(
            tables,
            "s1",
            "s",
            0,
            _cpu(_u16s(16, 10), True),
            _memory(_u32s(1024, 10), True),
        )
    )
    var out2 = run_output(0, _cpu(_u16s(16, 10), False), _memory(_u32s(1024, 10), False))
    var usage2 = out2.usage.value().copy()
    usage2.cpu_time_ns = 20_000_000_000
    out2.usage = Optional[ResourceUsage](usage2^)
    skipped.append(run_ended(tables, "s2", "s", 0, out2^))
    var out3 = run_output(0, _cpu(_u16s(16, 10), False), _memory(_u32s(1024, 10), False))
    out3.usage = Optional[ResourceUsage]()
    skipped.append(run_ended(tables, "s3", "s", 0, out3^))
    for i in range(len(skipped)):
        freed_run(sizes, skipped[i].copy(), bk())
    var logged = checked(log)
    var statuses = List[String]()
    statuses.append("cpu=\"no-series\"")
    statuses.append("cpu=\"partial\"")
    statuses.append("cpu=\"disagrees\"")
    statuses.append("cpu=\"disagrees\"")
    var memory = List[String]()
    memory.append("memory=\"no-series\"")
    memory.append("memory=\"partial\"")
    memory.append("memory=\"learned\"")
    memory.append("memory=\"learned\"")
    assert_equal(len(logged), 4)
    for i in range(4):
        assert_true(statuses[i] in logged[i] and memory[i] in logged[i], logged[i])
        assert_false("cpu_runs" in logged[i], logged[i])
        assert_false("cpu_recorded_mean" in logged[i], logged[i])
        assert_false("cpu_squeeze" in logged[i], logged[i])
    var profile = class_of(sizes, skipped[0])
    assert_equal(profile.cpu.runs(), 0)
    assert_equal(profile.memory.runs(), 2)


# Asserts that a run slowed by contention (its group waited for a CPU in half its wall time) or
# held at a ceiling (throttled in every period) teaches its class's CPU only when it used more
# than the class's level, and that a clean run is always learned, below the level too; an
# unclean run of a class with no run teaches nothing. Catches a slowed run that lowers its
# class's profile, and one that is never learned.
def test_a_run_slowed_by_contention_or_held_at_a_ceiling_may_only_raise_its_class() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var steady = List[JobRecord]()
    for n in range(3):
        steady.append(good(tables, "c" + String(n), "c", _u16s(16, 10)))
    var runs = List[JobRecord]()
    runs.append(_cpu_run(tables, "c3", "c", _u16s(8, 10), 1))
    runs.append(_cpu_run(tables, "c4", "c", _u16s(8, 10), 2))
    runs.append(_cpu_run(tables, "c5", "c", _u16s(32, 10), 1))
    runs.append(_cpu_run(tables, "c6", "c", _u16s(8, 10), 0))
    runs.append(_cpu_run(tables, "e0", "e", _u16s(16, 10), 1))
    for i in range(len(steady)):
        freed_run(sizes, steady[i].copy(), bk())
    for i in range(len(runs)):
        freed_run(sizes, runs[i].copy(), bk())
    var logged = checked(log)
    var learned_at = List[Int]()
    var learned = List[String]()
    learned_at.append(3)
    learned.append("cpu=\"not-learned\" cpu_runs=3 ")
    learned_at.append(4)
    learned.append("cpu=\"not-learned\" cpu_runs=3 ")
    learned_at.append(5)
    learned.append("cpu=\"learned\" cpu_runs=4 ")
    learned_at.append(6)
    learned.append("cpu=\"learned\" cpu_runs=5 ")
    learned_at.append(7)
    learned.append("cpu=\"not-learned\" cpu_runs=0 ")
    for i in range(len(learned)):
        assert_true(learned[i] in logged[learned_at[i]], logged[learned_at[i]])
    var steady_class = class_of(sizes, steady[0])
    assert_equal(steady_class.cpu.runs(), 5)
    var other = class_of(sizes, runs[4])
    assert_equal(other.cpu.runs(), 0)


# Asserts what a run is checked against once its class has eight runs: nine runs of a class
# that is idle but for a burst from the 20th second to the 24th, the ninth with a burst half
# as high again, log the ninth's level (4 sixteenths, 250 millicores), its mean and peak, the
# largest 90th percentile the profile had over the 2 second slots it reached (the burst's
# 32 sixteenths, 2000 millicores), and the error of the curve (64) against the error of the
# flat level (280), as millicore-seconds, with the share of the two. Catches a check made
# before eight runs, or one that does not log what the profile predicted.
def test_a_run_checked_against_eight_runs_logs_its_predicted_level_and_peak_and_both_errors() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    for n in range(8):
        var job = good(tables, "p" + String(n), "p", phased(32))
        freed_run(sizes, job^, bk())
    var ninth = good(tables, "p8", "p", phased(48))
    freed_run(sizes, ninth^, bk())
    var logged = checked(log)
    assert_false("cpu_curve_error" in logged[7], logged[7])
    assert_equal(
        logged[8],
        PREFIX
        + " job=p8 class=p cpu=\"learned\" cpu_runs=9 cpu_shaped=false "
        + "cpu_mean_millicores=375 cpu_level_millicores=250 cpu_peak_millicores=3000 "
        + "cpu_predicted_peak_millicores=2000 cpu_curve_error=4000 cpu_flat_error=17500 "
        + "cpu_fit_permille=228 cpu_overruns=1 cpu_usable_series=9 "
        + "memory=\"no-series\" cpu_recorded_mean_millicores=375 cpu_squeeze_permille=1000",
    )


# Asserts that a class whose runs are all idle but for a burst at the same seconds turns shaped
# when 16 runs have been scored (the 24th run), not before, with the curve's error nil against
# the flat level's; and that a class whose runs are the same all through but differ from run to
# run (16 and 32 sixteenths of a core in turn) stays flat, its curve's error the flat level's
# (1000 permille). Catches a class that is shaped too early, and one that is shaped though its
# curve predicts no better than its level.
def test_a_phased_class_turns_shaped_after_sixteen_scored_runs_and_a_flat_one_does_not() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var phased_jobs = List[JobRecord]()
    for n in range(24):
        phased_jobs.append(good(tables, "p" + _padded(n, 2), "phased", phased(32)))
    var flat_jobs = List[JobRecord]()
    for n in range(24):
        var level = UInt16(16 * (1 + n % 2))
        flat_jobs.append(good(tables, "f" + _padded(n, 2), "flat", _u16s(level, 10)))
    for i in range(len(phased_jobs)):
        freed_run(sizes, phased_jobs[i].copy(), bk())
    for i in range(len(flat_jobs)):
        freed_run(sizes, flat_jobs[i].copy(), bk())
    var logged = checked(log)
    assert_true("cpu_shaped=false" in logged[22], logged[22])
    assert_true("cpu_shaped=true" in logged[23], logged[23])
    assert_true("cpu_fit_permille=0" in logged[23], logged[23])
    assert_true("cpu_shaped=false" in logged[47], logged[47])
    assert_true("cpu_fit_permille=1000" in logged[47], logged[47])
    var phased_class = class_of(sizes, phased_jobs[0])
    assert_true(phased_class.cpu.shaped())
    var phased_fit = phased_class.cpu.window().fit_permille()
    assert_true(Bool(phased_fit))
    assert_equal(phased_fit.value(), 0)
    var flat_class = class_of(sizes, flat_jobs[0])
    assert_false(flat_class.cpu.shaped())
    var flat_fit = flat_class.cpu.window().fit_permille()
    assert_true(Bool(flat_fit))
    assert_equal(flat_fit.value(), 1000)


# Asserts that a class's `last_ended_ms` is the end of its latest run whatever order the runs
# are observed in. Catches an eviction order that follows the order runs were read.
def test_a_class_remembers_the_end_of_its_latest_run() raises:
    var tables = Tables()
    var early = good(tables, "l0", "l", _u16s(16, 10))
    var late = good(tables, "l1", "l", _u16s(16, 10))
    var sizes = sizes_with(Curves.Shadow)
    assert_true(observe(sizes, late, bk()))
    assert_true(observe(sizes, early, bk()))
    var early_ended = millis(early.result.value().timing.ended_at.ns)
    var late_ended = millis(late.result.value().timing.ended_at.ns)
    assert_true(early_ended < late_ended)
    var cls = class_of(sizes, early)
    assert_equal(cls.last_ended_ms, late_ended)


# Asserts that a class keeps what it learned while a busy hour's classes run once each after
# it: a phased class shaped by its 24 runs, then 4,096 other classes of one run each (twice the
# 2,047 classes the farm ran in its busiest hour measured, most of them once), and the phased
# class still holds its 24 runs and its shape, with every class kept. Catches a cap that drops
# a class within the hour, which is how the farm's compile classes lost their 64 runs.
def test_a_shaped_class_keeps_its_profile_while_an_hours_classes_run_once_after_it() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var phased_jobs = List[JobRecord]()
    for n in range(24):
        phased_jobs.append(good(tables, "p" + _padded(n, 2), "phased", phased(32)))
    for i in range(len(phased_jobs)):
        freed_run(sizes, phased_jobs[i].copy(), bk())
    var first = good(tables, "o" + _padded(0, 4), "once-" + _padded(0, 4), _u16s(16, 10))
    for n in range(4096):
        var once = good_like(
            first,
            "o" + _padded(n, 4),
            "once-" + _padded(n, 4),
            UInt64(n) * 10_000_000_000,
        )
        freed_run(sizes, once^, bk())
    assert_equal(sizes.profiles.value().classes.len(), 4097)
    var kept = sizes.profiles.value().classes.get(key_of(phased_jobs[0]))
    assert_true(Bool(kept), "the phased class is kept")
    var phased_class = kept.value().copy()
    assert_equal(phased_class.cpu.runs(), 24)
    assert_true(phased_class.cpu.shaped())


# Asserts that the sizes booked are the same with the profiles off, in shadow and on: after the
# same five runs (each with its series) the next job of the class is booked the same, from the
# same history, and each run teaches the same. Catches a profile that changes what a class
# books.
def test_the_sizes_booked_are_the_same_with_the_profiles_off_and_in_shadow() raises:
    var tables = Tables()
    var jobs = List[JobRecord]()
    for n in range(5):
        jobs.append(
            run_with(
                tables,
                "u" + String(n),
                "u",
                0,
                _cpu(_u16s(48, 10), False),
                _memory(_u32s(2048, 10), False),
            )
        )
    var queued = Tables()
    var next_job = queued_of(queued, "next", "u")
    var caps = List[Capacity]()
    caps.append(capacity(32_000, 16 * GIB))
    var bounds = bounds_of(caps)
    var modes = List[Curves]()
    modes.append(Curves.Off)
    modes.append(Curves.Shadow)
    modes.append(Curves.On)
    var sized_jobs = List[JobRecord]()
    var sources = List[Optional[SizedFrom]]()
    for m in range(len(modes)):
        var sizes = sizes_with(modes[m])
        set_bounds(sizes, bounds.copy())
        for i in range(len(jobs)):
            assert_true(observe(sizes, jobs[i], bk()))
        sized_jobs.append(sized(sizes, next_job, Day(0)))
        sources.append(sized_from(sizes, next_job, Day(0)))
    assert_true(sized_jobs[0] == sized_jobs[1])
    assert_true(sized_jobs[0] == sized_jobs[2])
    assert_true(Bool(sources[0]) and Bool(sources[1]) and Bool(sources[2]))
    assert_true(sources[0].value() == sources[1].value())
    assert_true(sources[0].value() == sources[2].value())
    assert_false(sized_jobs[0] == next_job, "the class's runs size it")
    assert_true(sources[0].value() == SizedFrom.Class)


def main() raises:
    test_a_run_that_did_not_succeed_is_not_learned()
    test_a_series_that_is_missing_partial_or_disagreeing_is_skipped()
    test_a_run_slowed_by_contention_or_held_at_a_ceiling_may_only_raise_its_class()
    test_a_run_checked_against_eight_runs_logs_its_predicted_level_and_peak_and_both_errors()
    test_a_phased_class_turns_shaped_after_sixteen_scored_runs_and_a_flat_one_does_not()
    test_a_class_remembers_the_end_of_its_latest_run()
    test_a_shaped_class_keeps_its_profile_while_an_hours_classes_run_once_after_it()
    test_the_sizes_booked_are_the_same_with_the_profiles_off_and_in_shadow()
    print("test_sizes_profile_more: PASS")
