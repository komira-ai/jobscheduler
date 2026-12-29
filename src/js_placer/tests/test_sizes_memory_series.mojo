# =============================================================================
# test_sizes_memory_series.mojo: a class books from the peak of its runs'
# non-file memory series when a run reports a whole one with a point, and from
# the group's `memory.peak` (which counts the page cache of the files the job
# read) otherwise. A class of 3 GiB peaks books 3.75 GiB (`1.2 x` plus 128 MiB,
# rounded up to 256 MiB), one of 9 GiB peaks 11 GiB.
#
# Ported from crates/js-sched-placer/src/sizes_memory_series_tests.rs
# All six tests of that file are here.
#
# Differences from the Rust code:
#   - The wall time is nanoseconds (`WALL_NS`), the `end` closure of `booking`
#     is the arguments of `_exit_with` that make each run's end, and the
#     file's own `series` is `memory_series` of the profile test helpers (a
#     series of `points` MiB at one second a point over `len(points)` seconds).
# =============================================================================

from std.testing import assert_equal

from js_placer.testing import Tables
from js_placer.testing_profile import memory_series
from js_placer.testing_sizes import (
    GIB,
    MIB,
    booked,
    needs,
    of_class,
    output,
    queued,
    ran_for,
    size,
    taught,
)
from js_jobs import JobEnd, JobRecord, ResourceUsage
from js_types import MemorySeries

# The wall time of a run: a minute.
comptime WALL_NS: UInt64 = 60_000_000_000


def _u32s(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


# An exit with code 0 that reports `peak` bytes as `memory.peak` and `series`; `keep_usage`
# false leaves no usage.
def _exit_with(peak: UInt64, series: Optional[MemorySeries], keep_usage: Bool) -> JobEnd:
    var out = output(peak, 30_000_000_000)
    out.memory_series = series.copy()
    if not keep_usage:
        out.usage = Optional[ResourceUsage]()
    return JobEnd.exited(0, out^)


# The memory the next job of the class `class_` is booked after five runs of `wall_ns` that
# each end as `_exit_with(peak, series, keep_usage)` gives, booked 16 GiB.
def _booking(
    class_: String,
    wall_ns: UInt64,
    peak: UInt64,
    series: Optional[MemorySeries],
    keep_usage: Bool,
) raises -> UInt64:
    var tables = Tables()
    var jobs = List[JobRecord]()
    for n in range(5):
        jobs.append(
            ran_for(
                tables,
                class_ + "-" + String(n),
                Optional[String](),
                of_class(class_, needs(0, 0)),
                booked(4000, 16 * GIB),
                _exit_with(peak, series, keep_usage),
                wall_ns,
            )
        )
    var sizes = taught(jobs, booked(4000, 16 * GIB))
    var sized = size(sizes, queued("next", of_class(class_, needs(0, 0))))
    return sized[1]


def _whole(points: List[UInt32]) raises -> Optional[MemorySeries]:
    return Optional[MemorySeries](memory_series(points, False))


# Asserts that runs whose `memory.peak` is 9 GiB (the page cache of what they read counted)
# but whose series peaks at 3 GiB book 3.75 GiB, and the same runs with no series book 11 GiB
# from `memory.peak`. Catches the page cache booked as memory the job needs, and a run with
# no series taught nothing.
def test_a_series_peak_is_booked_not_the_memory_peak_and_a_run_without_one_books_the_memory_peak() raises:
    var with_series = _booking("cached.build", WALL_NS, 9 * GIB, _whole(_u32s(100, 3072, 200)), True)
    assert_equal(with_series, 15 * 256 * MIB)
    var without = _booking("plain.build", WALL_NS, 9 * GIB, Optional[MemorySeries](), True)
    assert_equal(without, 44 * 256 * MIB)


# Asserts that a partial series (a run adopted after its agent restarted, whose series misses
# its start) is ignored: runs with `memory.peak` 9 GiB and a partial series peaking at 3 GiB
# book 11 GiB. Catches a series that misses the start of a run trusted as its peak.
def test_a_partial_series_is_ignored_for_the_memory_peak() raises:
    var partial = Optional[MemorySeries](memory_series(_u32s(3072), True))
    var memory = _booking("partial.build", WALL_NS, 9 * GIB, partial^, True)
    assert_equal(memory, 44 * 256 * MIB)


# Asserts that a whole series with no point falls back to `memory.peak`: 9 GiB books 11 GiB.
# Catches an empty series taken as a peak of nothing (the class booked its 1 GiB least).
def test_an_empty_series_falls_back_to_the_memory_peak() raises:
    var memory = _booking("empty.build", WALL_NS, 9 * GIB, _whole(List[UInt32]()), True)
    assert_equal(memory, 44 * 256 * MIB)


# Asserts that a run whose result has a series but no usage at all still teaches its series
# peak (3 GiB books 3.75 GiB). Catches a series dropped with the usage it came beside.
def test_a_series_with_no_usage_still_teaches_its_peak() raises:
    var memory = _booking("nousage.build", WALL_NS, 0, _whole(_u32s(3072)), False)
    assert_equal(memory, 15 * 256 * MIB)


# Asserts that a run under a second that reports a series books the series peak, not the
# `memory.peak`: 400 ms runs of 3 GiB in the series and 9 GiB in `memory.peak` book 3.75 GiB.
# Catches a short run's series ignored.
def test_a_run_under_a_second_with_a_series_uses_the_series_peak() raises:
    var memory = _booking("brief.build", 400_000_000, 9 * GIB, _whole(_u32s(3072)), True)
    assert_equal(memory, 15 * 256 * MIB)


# Asserts that the peak booked is the largest point of the series wherever it lies: first,
# middle and last, each with a 3 GiB point among 1 GiB ones, book 3.75 GiB. Catches the first
# or last point taken as the peak.
def test_the_peak_is_the_largest_point_wherever_it_is() raises:
    var names = List[String]()
    var points = List[List[UInt32]]()
    names.append("first.build")
    points.append(_u32s(3072, 1024, 512))
    names.append("middle.build")
    points.append(_u32s(512, 3072, 1024))
    names.append("last.build")
    points.append(_u32s(512, 1024, 3072))
    for i in range(len(names)):
        var memory = _booking(names[i], WALL_NS, 9 * GIB, _whole(points[i]), True)
        assert_equal(memory, 15 * 256 * MIB, names[i])


def main() raises:
    test_a_series_peak_is_booked_not_the_memory_peak_and_a_run_without_one_books_the_memory_peak()
    test_a_partial_series_is_ignored_for_the_memory_peak()
    test_an_empty_series_falls_back_to_the_memory_peak()
    test_a_series_with_no_usage_still_teaches_its_peak()
    test_a_run_under_a_second_with_a_series_uses_the_series_peak()
    test_the_peak_is_the_largest_point_wherever_it_is()
    print("test_sizes_memory_series: PASS")
