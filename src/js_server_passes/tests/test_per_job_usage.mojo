# =============================================================================
# test_per_job_usage.mojo: the usage and the series of a result on their way to
# the stored job: the output `end_of` records.
#
# The port of the tests the_usage_of_a_result_is_stored_with_the_jobs_output,
# the_cpu_counters_of_a_usage_are_stored_when_reported_and_none_when_not, the_
# cpu_peak_of_a_usage_is_stored_when_reported_and_none_when_not, the_swap_peak_
# of_a_usage_is_stored_when_reported_and_none_when_not and the_cpu_series_of_a_
# result_is_stored_as_reported_and_none_when_not of crates/js-lease-server/src/
# per_job_tests.rs.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds (the
# usage's CPU time and CPU pressure are `cpu_time_ns` and
# `cpu_pressure_some_ns`); the output of an end is read with `output_of`, which
# fails the test for an end that is not an exit or an input failure.
#
# Catches: usage dropped on the way to the stored result (every job then reads
# as never measured), a unit slip between microseconds and the stored time, an
# unknown made into a zero, a counter dropped, a peak's two numbers swapped, a
# swap peak dropped, a series dropped, one tied to the usage, one changed or
# checked against the usage, and a series the store cannot keep stored.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import CpuPeak, CpuThrottle, JobRecord, ResourceUsage
from js_types import CpuSeries
from js_wire import JobResult, JobUsage, Outcome
from js_wire import CpuPeak as WirePeak
from js_wire import CpuSeries as WireSeries
from js_wire import CpuThrottle as WireThrottle

from js_server_passes.testing import booked_share, placed, spec, tables
from js_server_passes.testing_per_job import ended, output_of, status


def _usage(
    peak_memory_bytes: UInt64,
    cpu_usage_usec: UInt64,
    throttle: Optional[WireThrottle],
    pressure: Optional[UInt64],
    peak: Optional[WirePeak],
    swap: Optional[UInt64],
) -> JobUsage:
    return JobUsage(
        peak_memory_bytes, cpu_usage_usec, throttle, pressure, peak, swap, None
    )


def _plain_usage() -> JobUsage:
    return _usage(UInt64(1) << 30, 2_000_000, None, None, None, None)


def _stored(
    cpu_time_ns: UInt64,
    peak_memory_bytes: UInt64,
    throttle: Optional[CpuThrottle],
    pressure: Optional[UInt64],
    peak: Optional[CpuPeak],
    swap: Optional[UInt64],
) -> ResourceUsage:
    return ResourceUsage(
        cpu_time_ns=cpu_time_ns,
        peak_memory_bytes=peak_memory_bytes,
        cpu_throttle=throttle.copy(),
        cpu_pressure_some_ns=pressure,
        cpu_peak=peak.copy(),
        peak_swap_bytes=swap,
        peak_open_files=None,
    )


def test_the_usage_of_a_result_is_stored_with_the_jobs_output() raises:
    """A result that carries usage ends the job with that usage stored in its
    output, whatever the way it ended (exited, failed, an input failure), as the
    exact CPU time and peak memory the agent counted; a result without usage
    stores none, never a zero."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var counted = _usage(UInt64(3) << 30, 4_500_001, None, None, None, None)
    var stored = Optional[ResourceUsage](_stored(4_500_001_000, UInt64(3) << 30, None, None, None, None))
    var measured = ended(Outcome.Succeeded, status(0))
    measured.usage = Optional[JobUsage](counted)
    assert_true(output_of(job, measured).usage == stored)
    var failed = ended(Outcome.Failed, status(2))
    failed.usage = Optional[JobUsage](counted)
    assert_true(output_of(job, failed).usage == stored)
    var input = ended(Outcome.Succeeded, status(0))
    input.usage = Optional[JobUsage](counted)
    input.input_failure = Optional[String](String("input-unreadable"))
    assert_true(output_of(job, input).usage == stored)
    assert_true(not output_of(job, ended(Outcome.Succeeded, status(0))).usage)


def test_the_cpu_counters_of_a_usage_are_stored_when_reported_and_none_when_not() raises:
    """A usage that reports the CPU periods, the throttled periods and the CPU
    pressure stores each with the output (the pressure in microseconds as a
    duration), and a usage that does not stores none for each, not a zero."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var reported = ended(Outcome.Succeeded, status(0))
    reported.usage = Optional[JobUsage](
        _usage(
            UInt64(1) << 30,
            2_000_000,
            Optional[WireThrottle](WireThrottle(600, 45)),
            Optional[UInt64](UInt64(1_250_001)),
            None,
            None,
        )
    )
    var want = _stored(
        2_000_000_000,
        UInt64(1) << 30,
        Optional[CpuThrottle](CpuThrottle(600, 45)),
        Optional[UInt64](UInt64(1_250_001_000)),
        None,
        None,
    )
    assert_true(output_of(job, reported).usage == Optional[ResourceUsage](want^))
    var older = ended(Outcome.Succeeded, status(0))
    older.usage = Optional[JobUsage](_plain_usage())
    var plain = _stored(2_000_000_000, UInt64(1) << 30, None, None, None, None)
    assert_true(output_of(job, older).usage == Optional[ResourceUsage](plain^))


def _peak_of(job: JobRecord, peak: Optional[WirePeak]) raises -> Optional[CpuPeak]:
    var reported = ended(Outcome.Succeeded, status(0))
    reported.usage = Optional[JobUsage](
        _usage(UInt64(1) << 30, 2_000_000, None, None, peak, None)
    )
    return output_of(job, reported).usage.value().cpu_peak.copy()


def test_the_cpu_peak_of_a_usage_is_stored_when_reported_and_none_when_not() raises:
    """A usage that reports a CPU peak stores its millicores and its window
    with the output, and a usage that does not stores none, not a zero."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var kept = _peak_of(job, Optional[WirePeak](WirePeak(3_500, 5_000_000)))
    assert_true(Bool(kept))
    assert_equal(kept.value().millicores, UInt64(3_500))
    assert_equal(kept.value().window_usec, UInt64(5_000_000))
    assert_true(not _peak_of(job, None))


def _swap_of(job: JobRecord, swap: Optional[UInt64]) raises -> Optional[UInt64]:
    var reported = ended(Outcome.Succeeded, status(0))
    reported.usage = Optional[JobUsage](
        _usage(UInt64(1) << 30, 2_000_000, None, None, None, swap)
    )
    return output_of(job, reported).usage.value().peak_swap_bytes


def test_the_swap_peak_of_a_usage_is_stored_when_reported_and_none_when_not() raises:
    """A usage that reports a swap peak stores it with the output, a swap peak
    of 0 (measured, none used) stores 0, and a usage that does not report one
    stores none, not a zero."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var big = _swap_of(job, Optional[UInt64](UInt64(768) << 20))
    assert_true(Bool(big))
    assert_equal(big.value(), UInt64(768) << 20)
    var zero = _swap_of(job, Optional[UInt64](UInt64(0)))
    assert_true(Bool(zero))
    assert_equal(zero.value(), UInt64(0))
    assert_true(not _swap_of(job, None))


def _wire_series(granularity_secs: UInt32) -> WireSeries:
    var points = List[UInt16]()
    points.append(0)
    points.append(16)
    points.append(40)
    return WireSeries(granularity_secs, points^, 9_000_000, True)


def _stored_series() raises -> Optional[CpuSeries]:
    var points = List[UInt16]()
    points.append(0)
    points.append(16)
    points.append(40)
    return CpuSeries.new(4, points^, 9_000_000, True)


def test_the_cpu_series_of_a_result_is_stored_as_reported_and_none_when_not() raises:
    """A result that carries a CPU series ends the job with the series stored
    in its output as reported (its granularity, points, run length and partial
    flag), whatever the way it ended and whether or not the result reports a
    usage; a result without one stores none; and a series whose granularity
    does not fit 16 bits (which the job rows cannot hold) is dropped and the
    rest of the result still stored. The total CPU of the series is not compared
    with the usage."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var stored = _stored_series()
    var reported = ended(Outcome.Succeeded, status(0))
    reported.cpu_series = Optional[WireSeries](_wire_series(4))
    assert_true(output_of(job, reported).cpu_series == stored)
    assert_true(not output_of(job, reported).usage)

    # A usage whose CPU total is far from the series' is stored with the series
    # untouched.
    reported.usage = Optional[JobUsage](_usage(UInt64(1) << 20, 1, None, None, None, None))
    assert_true(output_of(job, reported).cpu_series == stored)
    assert_true(Bool(output_of(job, reported).usage))

    var failed = ended(Outcome.Failed, status(2))
    failed.cpu_series = Optional[WireSeries](_wire_series(4))
    assert_true(output_of(job, failed).cpu_series == stored)
    var refused_input = ended(Outcome.Succeeded, status(0))
    refused_input.cpu_series = Optional[WireSeries](_wire_series(4))
    refused_input.input_failure = Optional[String](String("input-unreadable"))
    assert_true(output_of(job, refused_input).cpu_series == stored)

    assert_true(not output_of(job, ended(Outcome.Succeeded, status(0))).cpu_series)

    var wide = ended(Outcome.Succeeded, status(0))
    wide.cpu_series = Optional[WireSeries](_wire_series(1 << 20))
    var output = output_of(job, wide)
    assert_true(not output.cpu_series)
    assert_equal(output.stdout, "done\n")


def main() raises:
    test_the_usage_of_a_result_is_stored_with_the_jobs_output()
    test_the_cpu_counters_of_a_usage_are_stored_when_reported_and_none_when_not()
    test_the_cpu_peak_of_a_usage_is_stored_when_reported_and_none_when_not()
    test_the_swap_peak_of_a_usage_is_stored_when_reported_and_none_when_not()
    test_the_cpu_series_of_a_result_is_stored_as_reported_and_none_when_not()
    print("test_per_job_usage: PASS")
