# =============================================================================
# test_job_usage.mojo: the telemetry members of a job's result (per_job.mojo):
# `usage` with its counters, `cpu_series` and `memory_series`; their wire form,
# that a value that does not decode reads as absent without failing the result
# around it, and the full result of the shared heartbeat fixture.
#
# Ports crates/js-agent-wire/tests/job_usage.rs, and the result parts of
# tests/cpu_series.rs and tests/memory_series.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.check import At
from js_wire.codec import parse_document
from js_wire.error import ValidationError
from js_wire.per_job import HeldJob, JobResult, JobUsage
from js_wire.series import CPU_SERIES_MAX_POINTS, MEMORY_SERIES_MAX_POINTS, CpuPeak, CpuSeries, CpuThrottle, MemorySeries
from js_wire.vocab import HeldState, Outcome

comptime ALLOC = "0123456789abcdef0123456789abcdef"
comptime PREVIOUS = '{"job_id":"job-1","allocation_id":"0123456789abcdef0123456789abcdef","outcome":"succeeded","exit_code":0'


def _counted() -> JobUsage:
    return JobUsage(UInt64(3) << 30, 4_500_000, None, None, None, None, None)


def _result(usage: Optional[JobUsage]) -> JobResult:
    return JobResult("job-1", ALLOC, Outcome.Succeeded, Optional[Int32](Int32(0)), None, None, None, None, usage.copy(), None, None, False)


def _read(text: String) raises -> JobResult:
    return JobResult.from_json(parse_document(text))


def _with(member: String, value: String) -> String:
    return PREVIOUS + ',"' + member + '":' + value + "}"


def _valid(r: JobResult) -> Bool:
    try:
        HeldJob(r.job_id, HeldState.ExitedUnacked, Optional[JobResult](r.copy()), None).validate()
    except e:
        return False
    return True


def test_a_result_with_usage_has_the_exact_wire_form() raises:
    """A result with usage writes the two measured numbers under `usage`, a
    result without writes no `usage` key, a measured zero stays a zero, and
    each reads back as written. Catches a renamed counter, a usage written as
    null when absent, and a zero that reads as absent."""
    var wire = PREVIOUS + ',"usage":{"peak_memory_bytes":3221225472,"cpu_usage_usec":4500000}}'
    assert_equal(_result(_counted()).encode(), wire)
    assert_equal(_read(wire).encode(), wire)
    assert_equal(_result(None).encode(), PREVIOUS + "}")
    var zero = JobUsage(0, 0, None, None, None, None, None)
    var text = _result(zero).encode()
    assert_equal(text, PREVIOUS + ',"usage":{"peak_memory_bytes":0,"cpu_usage_usec":0}}')
    assert_equal(_read(text).usage.value().peak_memory_bytes, UInt64(0))
    assert_equal(zero.encode(), '{"peak_memory_bytes":0,"cpu_usage_usec":0}')


def test_usage_at_its_widest_adds_its_documented_bytes_to_a_result() raises:
    """A usage of two 20-digit numbers adds 89 bytes to a result, with the
    three CPU counters at 20 digits 306, and with the swap peak 345; the open
    file peak adds `,"peak_open_files":N` (39). Catches a field whose size the
    heartbeat budget no longer allows for."""
    var widest = JobUsage(UInt64.MAX, UInt64.MAX, None, None, None, None, None)
    var base = _result(None).encode().byte_length()
    assert_equal(_result(widest).encode().byte_length() - base, 89)
    var all = JobUsage(
        UInt64.MAX,
        UInt64.MAX,
        Optional[CpuThrottle](CpuThrottle(UInt64.MAX, UInt64.MAX)),
        Optional[UInt64](UInt64.MAX),
        Optional[CpuPeak](CpuPeak(UInt64.MAX, UInt64.MAX)),
        None,
        None,
    )
    assert_equal(_result(all).encode().byte_length() - base, 89 + 89 + 46 + 82)
    all.peak_swap_bytes = Optional[UInt64](UInt64.MAX)
    assert_equal(_result(all).encode().byte_length() - base, 345)
    all.peak_open_files = Optional[UInt64](UInt64.MAX)
    assert_equal(_result(all).encode().byte_length() - base, 345 + 39)


def test_a_usage_with_every_counter_has_the_exact_wire_form() raises:
    """A usage with every counter writes them in declaration order, reads back,
    and a usage in the form before the counters reads with none for each.
    Catches a renamed counter, a counter written as null and a counter made
    required."""
    var full = JobUsage(
        UInt64(3) << 30,
        4_500_000,
        Optional[CpuThrottle](CpuThrottle(600, 45)),
        Optional[UInt64](UInt64(1_250_000)),
        Optional[CpuPeak](CpuPeak(3_500, 5_000_000)),
        Optional[UInt64](UInt64(512) << 20),
        Optional[UInt64](UInt64(1024)),
    )
    var wire = (
        '{"peak_memory_bytes":3221225472,"cpu_usage_usec":4500000,"cpu_throttle":{"periods":600,"throttled_periods":45},'
        + '"cpu_pressure_some_usec":1250000,"cpu_peak":{"millicores":3500,"window_usec":5000000},'
        + '"peak_swap_bytes":536870912,"peak_open_files":1024}'
    )
    assert_equal(full.encode(), wire)
    var read = JobUsage.from_json(parse_document(wire))
    assert_equal(read.encode(), wire)
    assert_equal(read.cpu_throttle.value().throttled_periods, UInt64(45))
    assert_equal(read.cpu_peak.value().millicores, UInt64(3500))
    var old = JobUsage.from_json(parse_document('{"peak_memory_bytes":3221225472,"cpu_usage_usec":4500000}'))
    assert_false(Bool(old.cpu_throttle) or Bool(old.cpu_pressure_some_usec) or Bool(old.cpu_peak))
    assert_false(Bool(old.peak_swap_bytes) or Bool(old.peak_open_files))
    var periods_only = JobUsage(UInt64(3) << 30, 4_500_000, Optional[CpuThrottle](CpuThrottle(0, 0)), None, None, None, None)
    assert_equal(
        periods_only.encode(),
        '{"peak_memory_bytes":3221225472,"cpu_usage_usec":4500000,"cpu_throttle":{"periods":0,"throttled_periods":0}}',
    )
    var swap_zero = JobUsage(UInt64(3) << 30, 4_500_000, None, None, None, Optional[UInt64](UInt64(0)), None)
    assert_equal(
        swap_zero.encode(),
        '{"peak_memory_bytes":3221225472,"cpu_usage_usec":4500000,"peak_swap_bytes":0}',
    )


def test_a_malformed_usage_reads_as_absent() raises:
    """A `usage` that does not decode (a counter negative, text, missing or a
    fraction, or a value that is not an object, or null) reads as absent, leaves
    the result's other members as sent and does not fail its validation.
    Catches a malformed usage refusing a result an agent would then resend for
    ever."""
    for bad in [
        '{"peak_memory_bytes":-1,"cpu_usage_usec":1}',
        '{"peak_memory_bytes":"big","cpu_usage_usec":1}',
        '{"peak_memory_bytes":1}',
        '{"cpu_usage_usec":1.5,"peak_memory_bytes":1}',
        '"lots"',
        "[1]",
        "null",
    ]:
        var read = _read(_with("usage", bad))
        assert_false(Bool(read.usage), bad)
        assert_equal(read.encode(), PREVIOUS + "}")
        assert_true(_valid(read), bad)


def test_a_malformed_counter_reads_as_none_and_keeps_the_usage() raises:
    """A throttle, a pressure, a peak, a swap peak or an open file peak that
    does not decode (negative, text, a fraction, missing a member, not an
    object, null) reads as absent while the usage keeps its other numbers.
    Catches a malformed counter that drops the whole usage."""
    var head = '{"peak_memory_bytes":3221225472,"cpu_usage_usec":4500000,"cpu_pressure_some_usec":9,'
    for bad in [
        '{"periods":-1,"throttled_periods":1}',
        '{"periods":"many","throttled_periods":1}',
        '{"periods":1}',
        '{"periods":1.5,"throttled_periods":1}',
        "7",
        '"1,2"',
        "[1]",
        "null",
    ]:
        var u = JobUsage.from_json(parse_document(head + '"cpu_throttle":' + bad + "}"))
        assert_false(Bool(u.cpu_throttle), bad)
        assert_equal(u.cpu_pressure_some_usec.value(), UInt64(9))
    for bad in [
        '{"millicores":-1,"window_usec":1}',
        '{"millicores":"many","window_usec":1}',
        '{"millicores":1}',
        '{"millicores":1.5,"window_usec":1}',
        "7",
        '"1,2"',
        "[1]",
        "null",
    ]:
        var u = JobUsage.from_json(parse_document(head + '"cpu_peak":' + bad + "}"))
        assert_false(Bool(u.cpu_peak), bad)
        assert_equal(u.cpu_usage_usec, UInt64(4_500_000))
    for bad in ["-1", '"9"', "1.5", "[9]", "null"]:
        var p = JobUsage.from_json(parse_document('{"peak_memory_bytes":1,"cpu_usage_usec":2,"cpu_pressure_some_usec":' + bad + "}"))
        assert_false(Bool(p.cpu_pressure_some_usec), bad)
        var s = JobUsage.from_json(parse_document('{"peak_memory_bytes":1,"cpu_usage_usec":2,"peak_swap_bytes":' + bad + "}"))
        assert_false(Bool(s.peak_swap_bytes), bad)
        var f = JobUsage.from_json(parse_document('{"peak_memory_bytes":1,"cpu_usage_usec":2,"peak_open_files":' + bad + "}"))
        assert_false(Bool(f.peak_open_files), bad)
        assert_equal(f.encode(), '{"peak_memory_bytes":1,"cpu_usage_usec":2}')
    var refused = False
    try:
        _ = JobUsage.from_json(parse_document("[]"))
    except e:
        refused = True
    assert_true(refused)


def test_the_previous_release_and_this_one_read_each_others_results() raises:
    """A result in the form before `usage` reads with no usage and writes back
    byte for byte; a result carrying usage and every later member still holds
    the ids, outcome and status the earlier readers know, and validates inside
    a listing. Catches a field an older server cannot skip and one this
    release demands of an older agent."""
    var read = _read(PREVIOUS + "}")
    assert_false(Bool(read.usage))
    assert_equal(read.encode(), PREVIOUS + "}")
    var new = _read(_result(_counted()).encode())
    assert_equal(new.job_id, "job-1")
    assert_true(new.outcome == Outcome.Succeeded)
    assert_equal(new.usage.value().cpu_usage_usec, UInt64(4_500_000))
    assert_true(_valid(new))


def _cpu() -> CpuSeries:
    return CpuSeries(1, [32, 24, 16], 2_500_000)


def _mem() -> MemorySeries:
    return MemorySeries(1, [512, 1024, 768], 2_500_000)


def test_a_cpu_series_has_the_exact_wire_form_in_a_result() raises:
    """A result with a CPU series writes `cpu_series` after the usage with
    granularity, points, run length and `partial` only when true, and reads
    back; one without writes no key. Catches a renamed key, points out of
    order and a `partial: false` sent on every result."""
    var r = _result(None)
    r.cpu_series = Optional[CpuSeries](_cpu())
    var wire = PREVIOUS + ',"cpu_series":{"granularity_secs":1,"points":[32,24,16],"run_usec":2500000}}'
    assert_equal(r.encode(), wire)
    assert_equal(_read(wire).encode(), wire)
    r.cpu_series = Optional[CpuSeries](CpuSeries(1, [32, 24, 16], 2_500_000, True))
    var partial = PREVIOUS + ',"cpu_series":{"granularity_secs":1,"points":[32,24,16],"run_usec":2500000,"partial":true}}'
    assert_equal(r.encode(), partial)
    assert_true(_read(partial).cpu_series.value().partial)
    assert_equal(_result(None).encode(), PREVIOUS + "}")


def test_a_cpu_series_at_its_widest_adds_its_documented_bytes() raises:
    """A series of 128 points of 65535 at granularity 2^31 and a partial run
    adds 871 bytes to a result, and 128 points is the cap. Catches a series
    that outgrows the heartbeat budget."""
    var points = List[UInt16]()
    for _ in range(CPU_SERIES_MAX_POINTS):
        points.append(UInt16.MAX)
    var r = _result(None)
    var base = r.encode().byte_length()
    r.cpu_series = Optional[CpuSeries](CpuSeries(UInt32(1) << 31, points^, UInt64.MAX, True))
    assert_equal(r.encode().byte_length() - base, 871)


def test_a_malformed_cpu_series_reads_as_absent_and_keeps_the_result() raises:
    """A CPU series that does not decode or is not well formed (a granularity
    that is not a power of two or is zero, more than 128 points, a point past
    16 bits, no run length, a string) reads as absent, keeps the rest of the
    result and leaves it acceptable. Catches a bad series failing the heartbeat
    that carries it."""
    var many = String("1") + String(",1") * CPU_SERIES_MAX_POINTS
    for bad in [
        '"1,2,3"',
        '{"granularity_secs":3,"points":[1],"run_usec":1}',
        '{"granularity_secs":0,"points":[1],"run_usec":1}',
        '{"granularity_secs":2,"points":[' + many + '],"run_usec":1}',
        '{"granularity_secs":1,"points":[65536],"run_usec":1}',
        '{"granularity_secs":1,"points":[1]}',
        "null",
    ]:
        var read = _read(_with("cpu_series", bad))
        assert_false(Bool(read.cpu_series), bad)
        assert_equal(read.encode(), PREVIOUS + "}")
        assert_true(_valid(read), bad)


def test_a_cpu_series_at_its_bounds_decodes() raises:
    """A series with no points, one with exactly 128 points and one at
    granularity 2^31 decode. Catches an off-by-one at the point cap."""
    var empty = _read(_with("cpu_series", '{"granularity_secs":1,"points":[],"run_usec":0}'))
    assert_equal(len(empty.cpu_series.value().points), 0)
    var full = String("1") + String(",1") * (CPU_SERIES_MAX_POINTS - 1)
    var at_cap = _read(_with("cpu_series", '{"granularity_secs":2147483648,"points":[' + full + '],"run_usec":1}'))
    assert_equal(len(at_cap.cpu_series.value().points), CPU_SERIES_MAX_POINTS)
    assert_equal(at_cap.cpu_series.value().granularity_secs, UInt32(1) << 31)


def test_a_memory_series_has_the_exact_wire_form_in_a_result() raises:
    """A result with a memory series writes `memory_series` with `partial` and
    `counts_swap` only when true, reads back, and a series from an older agent
    reads as one that counts no swap; a flag that is not a boolean fails the
    series, which reads as absent. Catches a renamed key, a false sent on every
    result and an older series read as one that counts swap."""
    var r = _result(None)
    r.memory_series = Optional[MemorySeries](_mem())
    var wire = PREVIOUS + ',"memory_series":{"granularity_secs":1,"points":[512,1024,768],"run_usec":2500000}}'
    assert_equal(r.encode(), wire)
    assert_equal(_read(wire).encode(), wire)
    r.memory_series = Optional[MemorySeries](MemorySeries(1, [512, 1024, 768], 2_500_000, True, True))
    var both = PREVIOUS + ',"memory_series":{"granularity_secs":1,"points":[512,1024,768],"run_usec":2500000,"partial":true,"counts_swap":true}}'
    assert_equal(r.encode(), both)
    assert_true(_read(both).memory_series.value().counts_swap)
    var unset = _read(_with("memory_series", '{"granularity_secs":1,"points":[512],"run_usec":1,"counts_swap":false}'))
    assert_false(unset.memory_series.value().counts_swap)
    var garbled = _read(_with("memory_series", '{"granularity_secs":1,"points":[1],"run_usec":1,"counts_swap":1}'))
    assert_false(Bool(garbled.memory_series))


def test_a_memory_series_at_its_widest_adds_its_bytes_to_a_result() raises:
    """A series of 128 points of `u32::MAX` at granularity 2^31, partial and
    counting swap, adds 1533 bytes to a result. Catches a series that outgrows
    the heartbeat budget."""
    var points = List[UInt32]()
    for _ in range(MEMORY_SERIES_MAX_POINTS):
        points.append(UInt32.MAX)
    var r = _result(None)
    var base = r.encode().byte_length()
    r.memory_series = Optional[MemorySeries](MemorySeries(UInt32(1) << 31, points^, UInt64.MAX, True, True))
    assert_equal(r.encode().byte_length() - base, 1533)


def test_a_malformed_memory_series_reads_as_absent_and_keeps_the_result() raises:
    """A memory series that does not decode or is not well formed (a bad
    granularity, more than 128 points, a point past 32 bits, no run length)
    reads as absent and leaves the result acceptable, and the series at its
    bounds decodes. Catches a bad series failing its result and an off-by-one
    at the cap."""
    var many = String("1") + String(",1") * MEMORY_SERIES_MAX_POINTS
    for bad in [
        '"1,2,3"',
        '{"granularity_secs":3,"points":[1],"run_usec":1}',
        '{"granularity_secs":0,"points":[1],"run_usec":1}',
        '{"granularity_secs":2,"points":[' + many + '],"run_usec":1}',
        '{"granularity_secs":1,"points":[4294967296],"run_usec":1}',
        '{"granularity_secs":1,"points":[1]}',
    ]:
        var read = _read(_with("memory_series", bad))
        assert_false(Bool(read.memory_series), bad)
        assert_true(_valid(read), bad)
    var full = String("1") + String(",1") * (MEMORY_SERIES_MAX_POINTS - 1)
    var at_cap = _read(_with("memory_series", '{"granularity_secs":1,"points":[' + full + '],"run_usec":1}'))
    assert_equal(len(at_cap.memory_series.value().points), MEMORY_SERIES_MAX_POINTS)
    var empty = _read(_with("memory_series", '{"granularity_secs":1,"points":[],"run_usec":1}'))
    assert_equal(len(empty.memory_series.value().points), 0)


def test_the_full_result_of_the_shared_fixture_reads_and_writes_identically() raises:
    """The fully populated job result of the shared heartbeat fixture (every
    member of the result, its log tail, report, usage, both series and the
    host-memory flag) reads and writes back as the same text, and is valid.
    Catches any member whose spelling, order or type differs from the Rust
    crate's serde form."""
    var text = (
        '{"job_id":"job-2","allocation_id":"fedcba9876543210fedcba9876543210","outcome":"failed_to_start","exit_code":1,'
        + '"detail":"the input was not there","log_tail":{"stdout":"line one\\nline two\\n","stderr":"error: \\"x\\" \\\\ failed\\n","truncated":true},'
        + '"logs":{"stdout_bytes":4096,"stderr_bytes":512,"stdout_dropped":100,"stderr_dropped":0},"input_failure":"input-unavailable",'
        + '"usage":{"peak_memory_bytes":2147483648,"cpu_usage_usec":12000000,"cpu_throttle":{"periods":5597,"throttled_periods":5585},'
        + '"cpu_pressure_some_usec":250000,"cpu_peak":{"millicores":3500,"window_usec":1000000},"peak_swap_bytes":1048576,"peak_open_files":1024},'
        + '"cpu_series":{"granularity_secs":4,"points":[0,120,1600,65535],"run_usec":12000000,"partial":true},'
        + '"memory_series":{"granularity_secs":8,"points":[0,512,2048,4294967295],"run_usec":24000000,"partial":true,"counts_swap":true},'
        + '"host_memory":true}'
    )
    var read = _read(text)
    assert_equal(read.encode(), text)
    assert_true(_valid(read))
    var listed = '{"job_id":"job-2","state":"exited_unacked","result":' + text + ',"memory_bytes":2147483648}'
    assert_equal(HeldJob.from_json(parse_document(listed)).encode(), listed)


def main() raises:
    test_a_result_with_usage_has_the_exact_wire_form()
    test_usage_at_its_widest_adds_its_documented_bytes_to_a_result()
    test_a_usage_with_every_counter_has_the_exact_wire_form()
    test_a_malformed_usage_reads_as_absent()
    test_a_malformed_counter_reads_as_none_and_keeps_the_usage()
    test_the_previous_release_and_this_one_read_each_others_results()
    test_a_cpu_series_has_the_exact_wire_form_in_a_result()
    test_a_cpu_series_at_its_widest_adds_its_documented_bytes()
    test_a_malformed_cpu_series_reads_as_absent_and_keeps_the_result()
    test_a_cpu_series_at_its_bounds_decodes()
    test_a_memory_series_has_the_exact_wire_form_in_a_result()
    test_a_memory_series_at_its_widest_adds_its_bytes_to_a_result()
    test_a_malformed_memory_series_reads_as_absent_and_keeps_the_result()
    test_the_full_result_of_the_shared_fixture_reads_and_writes_identically()
    print("test_job_usage: PASS")
