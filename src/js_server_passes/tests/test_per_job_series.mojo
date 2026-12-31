# =============================================================================
# test_per_job_series.mojo: the memory series of a result on its way to the
# stored job, through the per-job half of a heartbeat on the job tables alone.
#
# The port of the tests the_memory_series_of_a_result_is_stored_as_reported_
# and_none_when_not and a_series_that_counts_swap_is_stored_as_counting_it of
# crates/js-lease-server/src/per_job_series_tests.rs.
#
# Differences from the Rust tests: the output of an end is read with
# `output_of`, which fails the test for an end that is not an exit or an input
# failure.
#
# Catches: a series dropped on the way to the stored result, one tied to the
# usage, one the store cannot keep stored, and the flag that says the series
# counts swap dropped, which would have the placer add the run's swap peak to a
# series that holds it already.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobRecord
from js_types import MemorySeries
from js_wire import JobUsage, Outcome
from js_wire import MemorySeries as WireMemorySeries

from js_server_passes.testing import booked_share, placed, spec, tables
from js_server_passes.testing_per_job import ended, output_of, status


def _wire(granularity_secs: UInt32, counts_swap: Bool) -> WireMemorySeries:
    var points = List[UInt32]()
    points.append(0)
    points.append(300)
    points.append(70_000)
    return WireMemorySeries(granularity_secs, points^, 9_000_000, True, counts_swap)


def _stored() -> Optional[MemorySeries]:
    var points = List[UInt32]()
    points.append(0)
    points.append(300)
    points.append(70_000)
    return MemorySeries.new(4, points^, 9_000_000, True)


def test_the_memory_series_of_a_result_is_stored_as_reported_and_none_when_not() raises:
    """A result that carries a memory series ends the job with it stored in its
    output as reported (its granularity, points, run length and partial flag),
    beside a usage and with none; a result without one stores none; and a
    series whose granularity does not fit 16 bits (which the job rows cannot
    hold) or is not a power of two is dropped, the rest of the result still
    stored."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var stored = _stored()
    var reported = ended(Outcome.Succeeded, status(0))
    reported.memory_series = Optional[WireMemorySeries](_wire(4, False))
    assert_true(output_of(job, reported).memory_series == stored)
    assert_true(not output_of(job, reported).usage)

    reported.usage = Optional[JobUsage](
        JobUsage(UInt64(1) << 20, 1, None, None, None, None, None)
    )
    assert_true(output_of(job, reported).memory_series == stored)
    assert_true(Bool(output_of(job, reported).usage))
    assert_true(not output_of(job, ended(Outcome.Succeeded, status(0))).memory_series)

    var bad = List[UInt32]()
    bad.append(UInt32(1) << 20)
    bad.append(3)
    for i in range(len(bad)):
        var wrong = ended(Outcome.Succeeded, status(0))
        wrong.memory_series = Optional[WireMemorySeries](_wire(bad[i], False))
        var output = output_of(job, wrong)
        assert_true(not output.memory_series, String(bad[i]))
        assert_equal(output.stdout, "done\n")


def _kept(job: JobRecord, counts_swap: Bool) raises -> Optional[MemorySeries]:
    var reported = ended(Outcome.Succeeded, status(0))
    var points = List[UInt32]()
    points.append(600)
    points.append(800)
    reported.memory_series = Optional[WireMemorySeries](
        WireMemorySeries(1, points^, 2_000_000, False, counts_swap)
    )
    return output_of(job, reported).memory_series.copy()


def test_a_series_that_counts_swap_is_stored_as_counting_it() raises:
    """A result whose memory series counts the job's pages in swap ends the job
    with a stored series that says so, and one whose series does not (an agent
    from before the field) with one that does not, the points the same either
    way."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var points = List[UInt32]()
    points.append(600)
    points.append(800)
    var plain = MemorySeries.new(1, points.copy(), 2_000_000, False).value().copy()
    var counting = MemorySeries.new(1, points^, 2_000_000, False).value().copy()
    counting.counts_swap = True
    var with_swap = _kept(job, True)
    assert_true(Bool(with_swap) and with_swap.value() == counting)
    var without = _kept(job, False)
    assert_true(Bool(without) and without.value() == plain)


def main() raises:
    test_the_memory_series_of_a_result_is_stored_as_reported_and_none_when_not()
    test_a_series_that_counts_swap_is_stored_as_counting_it()
    print("test_per_job_series: PASS")
