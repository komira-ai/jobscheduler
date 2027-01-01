# =============================================================================
# test_memory_shadow_book.mojo: what the memory shadow keeps beside the
# scheduler, and the line that logs what a placement did to its host's memory
# sum.
#
# The tests of crates/js-sched-placer/src/memory_shadow_remaining_tests.rs and
# curve_shadow_tests.rs run the walk of an `Engine` and are not ported here. This
# file asserts the data they read: `curve_peak`, `PlacedMemory.log` (the line of
# `a_job_the_history_sized_was_placed` told by the Rust tests of sizes_tests.rs),
# `FRESH_MS`, `Reading` and a new `MemoryShadow`.
#
# Differences from the Rust tests: these are new tests of the same behaviour; the
# line's target is `js_placer::sizes`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.log import PlaceLog
from js_placer.memory_shadow_book import (
    CurvePeak,
    FRESH_MS,
    MemoryShadow,
    PlacedMemory,
    Queued,
    Reading,
    curve_peak,
)
from js_placer.sizes_mean import MeanKeys
from js_sizing import JobCurve, Key
from js_types import HostId, JobId
from js_types.sched import FarmTime


# Asserts the most a curve reaches is told with the first offset at which it
# does: the first of two equal points, the offset of a point after leading
# zeros, and 0 at 0 for a curve that holds nothing. Catches the last of two
# equal points, an offset counted from the wrong point and a peak of a curve of
# nothing that is not 0.
def test_a_curve_peak_is_its_most_and_the_first_offset_it_is_reached_at() raises:
    var steady = curve_peak(JobCurve.held(5, 10_000))
    assert_equal(steady.value, UInt64(5))
    assert_equal(steady.from_ms, UInt64(0))
    var points = List[UInt64]()
    for value in [0, 0, 3, 7, 7, 2]:
        points.append(UInt64(value))
    var shaped = curve_peak(JobCurve(1_000, 0, points^))
    assert_equal(shaped.value, UInt64(7))
    assert_equal(shaped.from_ms, UInt64(3_000))
    var nothing = curve_peak(JobCurve())
    assert_true(nothing == CurvePeak(0, 0))
    assert_true(nothing != shaped)


# Asserts the line that logs a committed placement says its job, host, class,
# the label that sized it in quotes, and the six figures of what it did to the
# host's memory sum in their order, at the info level under the sizes target.
# Catches a figure out of order, a label not quoted and a flag written as `True`.
def test_a_placement_logs_what_it_did_to_the_memory_sum_of_its_host() raises:
    var log = PlaceLog.capturing_targets()
    var placed = PlacedMemory(
        peak_bytes=300,
        peak_offset_ms=4_000,
        booked_max_before_bytes=100,
        booked_max_after_bytes=400,
        capacity_bytes=1_000,
        judged=True,
    )
    placed.log(log, JobId.parse("job-a"), HostId.new("host-a"), String("build"), String("class"))
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        (
            ' INFO js_placer::sizes: a job the history sized was placed job=job-a host=host-a class=build'
            ' sized_from="class" memory_peak_bytes=300 memory_peak_offset_ms=4000'
            " booked_max_before_bytes=100 booked_max_after_bytes=400 memory_capacity_bytes=1000"
            " memory_judged=true"
        ),
    )
    var flat = PlacedMemory(300, 4_000, 100, 400, 1_000, False)
    var quiet = PlaceLog.capturing()
    flat.log(quiet, JobId.parse("job-a"), HostId.new("host-a"), String("build"), String("class"))
    var said = quiet.lines()
    assert_equal(len(said), 1)
    assert_true(said[0].endswith("memory_judged=false"))
    assert_true(said[0].startswith(" INFO a job the history sized was placed job=job-a"))
    assert_true(placed == PlacedMemory(300, 4_000, 100, 400, 1_000, True))
    assert_true(placed != flat)
    assert_true(flat != PlacedMemory(301, 4_000, 100, 400, 1_000, False))
    assert_true(flat != PlacedMemory(300, 4_001, 100, 400, 1_000, False))
    assert_true(flat != PlacedMemory(300, 4_000, 101, 400, 1_000, False))
    assert_true(flat != PlacedMemory(300, 4_000, 100, 401, 1_000, False))
    assert_true(flat != PlacedMemory(300, 4_000, 100, 400, 1_001, False))


# Asserts a reading older than three windows of 5 s is stale, and that a reading
# is equal to another of the same time and bytes only. Catches a freshness that
# is not 15 s and an equality that leaves a field out.
def test_a_reading_is_fresh_for_fifteen_seconds_and_equal_by_its_time_and_bytes() raises:
    assert_equal(FRESH_MS, UInt64(15_000))
    var reading = Reading(FarmTime.from_millis(40), 9)
    assert_true(reading == Reading(FarmTime.from_millis(40), 9))
    assert_true(reading != Reading(FarmTime.from_millis(41), 9))
    assert_true(reading != Reading(FarmTime.from_millis(40), 10))


# Asserts a new shadow has counted nothing and holds no host, job or reading,
# and that a queued job of the walk keeps what it was given. Catches a shadow that
# starts with a count and a queued job that loses its class.
def test_a_new_shadow_counts_nothing_and_a_queued_job_keeps_its_class() raises:
    var shadow = MemoryShadow()
    assert_equal(len(shadow.queued), 0)
    assert_equal(len(shadow.hosts), 0)
    assert_equal(len(shadow.readings), 0)
    assert_equal(len(shadow.nonjob), 0)
    assert_equal(len(shadow.remaining_since), 0)
    assert_equal(len(shadow.placed), 0)
    assert_equal(shadow.view.remaining_same, UInt64(0))
    assert_equal(shadow.view.remaining_sooner, UInt64(0))
    assert_equal(shadow.view.remaining_later, UInt64(0))
    assert_equal(shadow.view.remaining_sooner_ms, UInt64(0))
    assert_equal(len(shadow.view.hosts), 0)
    var queued = Queued(Optional[Key](), String("build"), Optional[MeanKeys]())
    assert_equal(queued.class_, "build")
    assert_false(Bool(queued.key))
    assert_false(Bool(queued.mean_keys))
    shadow.queued.insert(JobId.parse("job-a"), queued^)
    assert_equal(len(shadow.queued), 1)
    assert_equal(shadow.queued.get(JobId.parse("job-a")).value().class_, "build")


def main() raises:
    test_a_curve_peak_is_its_most_and_the_first_offset_it_is_reached_at()
    test_a_placement_logs_what_it_did_to_the_memory_sum_of_its_host()
    test_a_reading_is_fresh_for_fifteen_seconds_and_equal_by_its_time_and_bytes()
    test_a_new_shadow_counts_nothing_and_a_queued_job_keeps_its_class()
    print("test_memory_shadow_book: PASS")
