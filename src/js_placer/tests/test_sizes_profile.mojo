# =============================================================================
# test_sizes_profile.mojo: the profiles a class learns in shadow (`Curves`,
# `JobSizes.with_curves`): the runs of the job tables on the in-memory fake,
# each with the series its host recorded, every clock the test's. What a run is
# checked against is read from the line a run freed while serving logs.
#
# Ported from crates/js-sched-placer/src/sizes_profile_tests.rs
# The rest of that file's tests are in test_sizes_profile_more.mojo:
# a_run_that_did_not_succeed_is_not_learned,
# a_series_that_is_missing_partial_or_disagreeing_is_skipped,
# a_run_slowed_by_contention_or_held_at_a_ceiling_may_only_raise_its_class,
# a_run_checked_against_eight_runs_logs_its_predicted_level_and_peak_and_both_errors,
# a_phased_class_turns_shaped_after_sixteen_scored_runs_and_a_flat_one_does_not,
# a_class_remembers_the_end_of_its_latest_run,
# a_shaped_class_keeps_its_profile_while_an_hours_classes_run_once_after_it and
# the_sizes_booked_are_the_same_with_the_profiles_off_and_in_shadow.
# Ported here as well:
# the_check_line_ends_with_the_offset_of_the_run_s_measured_memory_peak.
# Mojo only: the_peak_offset_saturates_where_the_rust_placer_s_does (the Rust
# placer's `saturating_mul` is the standard library's).
# Not ported: the_engine_builds_its_history_with_the_curves_setting (it builds
# an `Engine`, which has no Mojo port).
#
# Differences from the Rust code:
#   - The tracing subscriber is the `PlaceLog` of the history (`sizes.log`),
#     read through `checked(log)` and `profile_lines(log)`.
#   - The four teaching tests drive `begin_teaching`, `read_page` and `teach`
#     over the history directly; the placer's clock is the `now` argument.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.sizes import JobSizes
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import freed_run, observe
from js_placer.sizes_profile import _offset_ms
from js_placer.sizes_teach_on import begin_teaching, read_page, teach
from js_placer.testing import Tables, at
from js_placer.testing_profile import (
    PREFIX,
    START,
    bk,
    checked,
    class_of,
    cpu_series,
    good,
    memory_series,
    profile_lines,
    run_with,
    sizes_with,
)
from js_jobs import JobRecord
from js_types import CpuSeries, MemorySeries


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


def _parses(word: String, want: Curves) raises:
    var parsed = Curves.parse(word)
    assert_true(Bool(parsed), "the word '" + word + "' names a mode")
    assert_true(parsed.value() == want, "the word '" + word + "' names its own mode")


def _names_none(word: String) raises:
    assert_false(Bool(Curves.parse(word)), "the word '" + word + "' names no mode")


# Asserts that the server's three words name the three modes, that anything else names none,
# and that the mode is off by default. Catches a flag that takes another spelling, and a mode
# that does not round-trip through its word.
def test_the_modes_are_named_off_and_shadow_and_off_is_the_default() raises:
    assert_true(Curves.default() == Curves.Off)
    _parses("off", Curves.Off)
    _parses("shadow", Curves.Shadow)
    _parses("on", Curves.On)
    _names_none("")
    _names_none("Shadow")
    _names_none("off ")
    assert_equal(Curves.Off.as_str(), "off")
    assert_equal(Curves.Shadow.as_str(), "shadow")
    assert_equal(Curves.On.as_str(), "on")


# Asserts that a history with the profiles off keeps none and logs no check for a run freed
# while serving, and that the default history keeps none. Catches profiles learned when the
# server did not ask for them.
def test_off_learns_nothing_and_logs_nothing() raises:
    var tables = Tables()
    var job = good(tables, "a0", "a", _u16s(16, 10))
    var off = sizes_with(Curves.Off)
    var log = off.log.copy()
    freed_run(off, job^, bk())
    assert_false(Bool(off.profiles))
    var fresh = JobSizes.new()
    assert_false(Bool(fresh.profiles))
    assert_equal(len(checked(log)), 0)


def _both(
    mut tables: Tables, id: String, class_: String, cpu: UInt16, memory: UInt32
) raises -> JobRecord:
    return run_with(
        tables,
        id,
        class_,
        0,
        Optional[CpuSeries](cpu_series(_u16s(cpu, 10), False)),
        Optional[MemorySeries](memory_series(_u32s(memory, 10), False)),
    )


def _assert_lines(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Asserts that a history with the profiles in shadow learns a pair of profiles for each class,
# and logs for each run freed while serving one line that says what the run did against what
# its class's profile had: the first run of a class has no level to be checked against, the
# second is checked against the first, and another class starts its own. Catches runs pooled
# across classes, a line for a run that is not freed, and a line that lacks the prediction.
def test_shadow_learns_each_class_and_logs_one_line_per_run_freed() raises:
    var tables = Tables()
    var jobs = List[JobRecord]()
    jobs.append(_both(tables, "a0", "a", 16, 1024))
    jobs.append(_both(tables, "a1", "a", 16, 1024))
    jobs.append(_both(tables, "b0", "b", 32, 2048))
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    for i in range(len(jobs)):
        freed_run(sizes, jobs[i].copy(), bk())
    var expected = List[String]()
    expected.append(
        PREFIX
        + " job=a0 class=a cpu=\"learned\" cpu_runs=1 cpu_shaped=false "
        + "cpu_mean_millicores=1000 cpu_peak_millicores=1000 cpu_overruns=0 "
        + "cpu_usable_series=1 memory=\"learned\" "
        + "memory_runs=1 memory_shaped=false memory_mean_mib=1024 memory_peak_mib=1024 "
        + "cpu_recorded_mean_millicores=1000 cpu_squeeze_permille=1000 memory_peak_offset_ms=0"
    )
    expected.append(
        PREFIX
        + " job=a1 class=a cpu=\"learned\" cpu_runs=2 cpu_shaped=false "
        + "cpu_mean_millicores=1000 cpu_level_millicores=1000 cpu_peak_millicores=1000 "
        + "cpu_overruns=0 cpu_usable_series=2 "
        + "memory=\"learned\" memory_runs=2 memory_shaped=false memory_mean_mib=1024 "
        + "memory_level_mib=1024 memory_peak_mib=1024 cpu_recorded_mean_millicores=1000 "
        + "cpu_squeeze_permille=1000 memory_peak_offset_ms=0"
    )
    expected.append(
        PREFIX
        + " job=b0 class=b cpu=\"learned\" cpu_runs=1 cpu_shaped=false "
        + "cpu_mean_millicores=2000 cpu_peak_millicores=2000 cpu_overruns=0 "
        + "cpu_usable_series=1 memory=\"learned\" "
        + "memory_runs=1 memory_shaped=false memory_mean_mib=2048 memory_peak_mib=2048 "
        + "cpu_recorded_mean_millicores=2000 cpu_squeeze_permille=1000 "
        + "memory_peak_offset_ms=0"
    )
    _assert_lines(checked(log), expected)
    assert_equal(sizes.profiles.value().classes.len(), 2)
    var a = class_of(sizes, jobs[0])
    assert_equal(a.cpu.runs(), 2)
    assert_equal(a.memory.runs(), 2)
    var b = class_of(sizes, jobs[2])
    assert_equal(b.cpu.runs(), 1)
    assert_equal(b.memory.runs(), 1)


# Asserts that a run observed from the history (what `observe` teaches) is learned
# and not logged. Catches a restart that logs a line for every run of the last seven days.
def test_a_run_observed_from_the_history_is_learned_and_not_logged() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var job = good(tables, "h0", "h", _u16s(16, 10))
    assert_true(observe(sizes, job, bk()))
    var cls = class_of(sizes, job)
    assert_equal(cls.cpu.runs(), 1)
    assert_equal(len(checked(log)), 0)


# Asserts what a start teaches: the ended jobs the store holds are learned without a line, and
# the run a pass freed while the teaching read them is learned after them with its line, which
# is checked against all the ended runs. Catches a teaching that logs the history, or that
# drops the held run's line.
def test_a_teaching_logs_the_runs_it_held_and_not_the_ended_jobs_it_read() raises:
    var tables = Tables()
    _ = good(tables, "h0", "h", _u16s(16, 10))
    var first = good(tables, "h1", "h", _u16s(16, 10))
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    assert_false(read_page(teaching, tables.jobs, sizes))
    var held = good(tables, "h2", "h", _u16s(16, 10))
    freed_run(sizes, held^, bk())
    assert_equal(len(checked(log)), 0, "a held run logs when taught")
    _ = teach(sizes, teaching^, at(0))
    var logged = checked(log)
    assert_equal(len(logged), 1)
    assert_true(logged[0].startswith(PREFIX + " job=h2 class=h "))
    assert_true("cpu_runs=3 " in logged[0])
    var cls = class_of(sizes, first)
    assert_equal(cls.cpu.runs(), 3)


# Asserts the line a start's teaching logs in shadow: nothing while the ended jobs are read and
# a run the passes free is held; at the teaching, one line naming the two classes the three
# ended jobs made, the three jobs and the 300 whole seconds the placer's clock moved since the
# teaching began (300.9 s), then the held run's check; and a run a pass frees after it logs its
# check alone. Catches a start whose checks begin with no line, a line logged before the ended
# jobs are taught or after the held runs, and a line logged again by a later pass.
def test_a_teaching_in_shadow_logs_once_that_the_checks_start_before_the_held_runs() raises:
    var tables = Tables()
    _ = good(tables, "h0", "h", _u16s(16, 10))
    _ = good(tables, "h1", "h", _u16s(16, 10))
    _ = good(tables, "g0", "g", _u16s(16, 10))
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var teaching = begin_teaching(tables.jobs, sizes, at(1_000), 0)
    assert_false(read_page(teaching, tables.jobs, sizes))
    var held = good(tables, "h2", "h", _u16s(16, 10))
    freed_run(sizes, held^, bk())
    assert_equal(len(profile_lines(log)), 0)
    # The placer's clock moved 300 900 milliseconds since the teaching began.
    _ = teach(sizes, teaching^, at(1_000 + 300_900))
    var logged = profile_lines(log)
    assert_equal(len(logged), 2)
    assert_equal(logged[0], START + " classes=2 ended_jobs=3 took_secs=300")
    assert_true(logged[1].startswith(PREFIX + " job=h2 class=h "), logged[1])
    var after = good(tables, "h3", "h", _u16s(16, 10))
    freed_run(sizes, after^, bk())
    var later = profile_lines(log)
    assert_equal(len(later), 1)
    assert_true(later[0].startswith(PREFIX + " job=h3 class=h "), later[0])


# Asserts the line of a teaching taught before its read finished (a stop or a failed read):
# it names no class, no ended job and no time, since the clock did not move, and the checks
# start all the same. Catches a line left out when nothing was read, and ended jobs counted
# that were not taught.
def test_a_teaching_not_read_through_logs_that_the_checks_start_from_nothing() raises:
    var tables = Tables()
    _ = good(tables, "h0", "h", _u16s(16, 10))
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    _ = teach(sizes, teaching^, at(0))
    var expected = List[String]()
    expected.append(START + " classes=0 ended_jobs=0 took_secs=0")
    _assert_lines(profile_lines(log), expected)


# Asserts that with the profiles off a teaching logs neither that the checks start nor any
# check, read through or not. Catches the line logged where no check follows it.
def test_a_teaching_with_the_profiles_off_logs_no_start() raises:
    var tables = Tables()
    _ = good(tables, "h0", "h", _u16s(16, 10))
    var sizes = sizes_with(Curves.Off)
    var log = sizes.log.copy()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    assert_false(read_page(teaching, tables.jobs, sizes))
    var held = good(tables, "h1", "h", _u16s(16, 10))
    freed_run(sizes, held^, bk())
    _ = teach(sizes, teaching^, at(60_000))
    var again = begin_teaching(tables.jobs, sizes, at(60_000), 0)
    _ = teach(sizes, again^, at(60_000))
    assert_equal(len(profile_lines(log)), 0)


# Asserts that the check line ends with where the run's memory peak came: a run whose memory
# series, a point a second, holds 512, 2048, 1024, 2048 and 256 MiB is learned and logs, last,
# `memory_peak_offset_ms=1000`, the first of its two points of 2048 MiB; a run with no
# memory series, and one whose series has no point, log no offset. Catches the offset of the
# last point of the peak, an offset in points rather than milliseconds, and an offset logged for
# a run that measured no memory.
def test_the_check_line_ends_with_the_offset_of_the_run_s_measured_memory_peak() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var log = sizes.log.copy()
    var points = List[UInt32]()
    points.append(512)
    points.append(2048)
    points.append(1024)
    points.append(2048)
    points.append(256)
    var peaked = run_with(
        tables,
        "o0",
        "o",
        0,
        Optional[CpuSeries](cpu_series(_u16s(16, 5), False)),
        Optional[MemorySeries](memory_series(points, False)),
    )
    var bare = run_with(
        tables,
        "o1",
        "o",
        0,
        Optional[CpuSeries](cpu_series(_u16s(16, 5), False)),
        Optional[MemorySeries](),
    )
    var empty = run_with(
        tables,
        "o2",
        "o",
        0,
        Optional[CpuSeries](cpu_series(_u16s(16, 5), False)),
        Optional[MemorySeries](memory_series(List[UInt32](), False)),
    )
    freed_run(sizes, peaked^, bk())
    freed_run(sizes, bare^, bk())
    freed_run(sizes, empty^, bk())
    var logged = checked(log)
    assert_equal(len(logged), 3)
    assert_true(" memory=\"learned\" " in logged[0], logged[0])
    assert_true(
        logged[0].endswith(" cpu_squeeze_permille=1000 memory_peak_offset_ms=1000"), logged[0]
    )
    assert_false("memory_peak_offset_ms" in logged[1], logged[1])
    assert_false("memory_peak_offset_ms" in logged[2], logged[2])


# Asserts the offset of a series' point saturates as the Rust placer's does: point 1 at a second a
# point is 1000 ms, point 0 at the largest granularity is 0, the largest product that fits is
# itself, and one point past it is `UInt64.MAX`, not a wrapped figure. Catches a product that wraps.
def test_the_peak_offset_saturates_where_the_rust_placer_s_does() raises:
    assert_equal(_offset_ms(1, 1), UInt64(1000))
    assert_equal(_offset_ms(0, UInt32.MAX), UInt64(0))
    var step_ms = UInt64(UInt32.MAX) * 1000
    var last = Int(UInt64.MAX // step_ms)
    assert_equal(_offset_ms(last, UInt32.MAX), UInt64(last) * step_ms)
    assert_equal(_offset_ms(last + 1, UInt32.MAX), UInt64.MAX)


def main() raises:
    test_the_modes_are_named_off_and_shadow_and_off_is_the_default()
    test_off_learns_nothing_and_logs_nothing()
    test_shadow_learns_each_class_and_logs_one_line_per_run_freed()
    test_a_run_observed_from_the_history_is_learned_and_not_logged()
    test_a_teaching_logs_the_runs_it_held_and_not_the_ended_jobs_it_read()
    test_a_teaching_in_shadow_logs_once_that_the_checks_start_before_the_held_runs()
    test_a_teaching_not_read_through_logs_that_the_checks_start_from_nothing()
    test_a_teaching_with_the_profiles_off_logs_no_start()
    test_the_check_line_ends_with_the_offset_of_the_run_s_measured_memory_peak()
    test_the_peak_offset_saturates_where_the_rust_placer_s_does()
    print("test_sizes_profile: PASS")
