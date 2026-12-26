# =============================================================================
# test_codec_result_fields.mojo: the usage fields of a job row's result: the CPU
# throttle counters, the CPU pressure and the CPU peak (tags 60 to 62) and the
# swap peak (tag 74), each stored under its own tag when the usage has it, a row
# from before them, and a build from before tag 74 carrying it.
#
# The port of the first tests of crates/js-jobs/src/codec/result_fields_tests.rs
# (`the_cpu_counters_of_a_usage_are_stored_under_their_own_tags`,
# `a_usage_row_without_the_cpu_tags_reads_with_none`,
# `the_cpu_peak_of_a_usage_is_stored_under_tag_62_when_reported`,
# `a_usage_row_without_tag_62_reads_with_no_cpu_peak`,
# `the_swap_peak_of_a_usage_is_stored_under_tag_74_when_reported`,
# `a_usage_row_without_tag_74_reads_with_no_swap_peak`,
# `a_build_without_tag_74_carries_the_swap_peak`). The series tests are in
# test_codec_result_series.mojo.
#
# Differences from the Rust tests:
# - Tags are written as numbers, not through the tag constants.
# - A `Duration` is a count of nanoseconds in a `UInt64` (`Duration::new(2,
#   500_000)` is 2_000_500_000).
# - `field_of`, `with` and `without` are private helpers of this file, on
#   `Fields` and `Writer`.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_state import StoreTime
from js_types import CpuSeries, MemorySeries
from js_jobs.codec.core import Carried, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import full_job
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record_rows import JobRecord
from js_jobs.result import CpuPeak, CpuThrottle, JobResult, ResourceUsage

# The newest format a job row may hold (the format of a job with no image).
comptime _NEWEST_JOB: UInt8 = 2


def _b(*values: Int) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """`a` followed by `b`."""
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _zeros(count: Int) -> List[UInt8]:
    """`count` zero bytes."""
    var out = List[UInt8]()
    for _ in range(count):
        out.append(0)
    return out^


def _write(fields: Fields) raises -> List[UInt8]:
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _field_of(row: List[UInt8], tag: Int) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, _NEWEST_JOB)
        return fields.take_raw(UInt16(tag))
    except:
        return None


def _with(row: List[UInt8], tag: Int, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, _NEWEST_JOB)
    fields.insert_raw(UInt16(tag), value.copy())
    return _write(fields)


def _without(row: List[UInt8], tag: Int) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, _NEWEST_JOB)
    _ = fields.take_raw(UInt16(tag))
    return _write(fields)


def _is(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    if not found:
        return False
    return found.value() == expected


def _has(row: List[UInt8], tag: Int) -> Bool:
    return Bool(_field_of(row, tag))


def _len_of(row: List[UInt8], tag: Int) -> Int:
    var found = _field_of(row, tag)
    if not found:
        return -1
    return len(found.value())


def _err(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a job, or nothing when it is one."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a job")
    assert_equal(why.value(), expected, what)


def _same(a: Optional[JobResult], b: Optional[JobResult]) -> Bool:
    """Whether two results are both absent or equal."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()


def _full_result() raises -> JobResult:
    """The result of the full job: every optional field set."""
    return full_job().result.value().copy()


def _job_of(result: Optional[JobResult]) raises -> JobRecord:
    """The full job with `result` in place of its own."""
    var job = full_job()
    job.result = result.copy()
    return job^


def _job_row(job: JobRecord) raises -> List[UInt8]:
    return encode_job(job)


def _read_result(row: List[UInt8]) raises -> Optional[JobResult]:
    return decode_job(row).result.copy()


def _with_usage(usage: ResourceUsage) raises -> JobRecord:
    """The full job whose usage is `usage`."""
    var result = _full_result()
    result.usage = Optional[ResourceUsage](usage.copy())
    return _job_of(Optional[JobResult](result^))


def _plain_usage() raises -> ResourceUsage:
    """The usage of the full result: 7 s of CPU, 4096 bytes, no counter."""
    return _full_result().usage.value().copy()


def _counted_usage(
    throttle: Optional[CpuThrottle], pressure_ns: Optional[UInt64]
) raises -> ResourceUsage:
    var usage = _plain_usage()
    usage.cpu_throttle = throttle.copy()
    usage.cpu_pressure_some_ns = pressure_ns
    usage.cpu_peak = None
    return usage^


def _counted() raises -> JobRecord:
    """A job whose usage has both CPU counters."""
    return _with_usage(
        _counted_usage(
            Optional[CpuThrottle](CpuThrottle(periods=700, throttled_periods=35)),
            Optional[UInt64](2_000_500_000),
        )
    )


def _check_counters(
    throttle: Optional[CpuThrottle],
    pressure_ns: Optional[UInt64],
    written_60: Bool,
    written_61: Bool,
) raises:
    var job = _with_usage(_counted_usage(throttle, pressure_ns))
    var row = _job_row(job)
    assert_equal(_has(row, 60), written_60, "tag 60")
    assert_equal(_has(row, 61), written_61, "tag 61")
    assert_false(_has(row, 62), "tag 62")
    assert_equal(_len_of(row, 40), 20, "tag 40")
    assert_true(_same(_read_result(row), job.result), "reads back")


def test_the_cpu_counters_of_a_usage_are_stored_under_their_own_tags() raises:
    """The usage's CPU throttle counters and pressure are stored under tags 60 and
    61 with the value each holds (16 bytes: the periods, then the throttled
    periods; then a time), a usage without them writes none of the tags, and tag
    40 keeps its 20 bytes either way. Catches a value written under another tag, a
    tag written for a `None`, and a tag 40 that grew."""
    var job = _counted()
    var row = _job_row(job)
    assert_true(_is(_field_of(row, 60), _cat(be_u64(700), be_u64(35))), "tag 60")
    assert_true(_is(_field_of(row, 61), _cat(be_u64(2), be_u32(500_000))), "tag 61")
    assert_equal(_len_of(row, 40), 20, "tag 40")
    assert_true(_same(_read_result(row), job.result), "reads back")

    _check_counters(None, None, False, False)
    _check_counters(
        Optional[CpuThrottle](CpuThrottle(periods=0, throttled_periods=0)), None, True, False
    )
    _check_counters(None, Optional[UInt64](0), False, True)


def test_a_usage_row_without_the_cpu_tags_reads_with_none() raises:
    """A usage row from before the CPU tags, tag 40 alone, reads with `None` for
    each of them and keeps its CPU time and peak memory, and the CPU tags without
    tag 40 read with no usage and are not carried. Catches a reader that refuses a
    row an older build wrote, and one that invents a usage from the CPU tags
    alone."""
    var older = _job_row(_counted())
    older = _without(older, 60)
    older = _without(older, 61)
    older = _without(older, 62)
    var read = _read_result(older)
    assert_true(Bool(read), "a result")
    var expected = ResourceUsage(
        cpu_time_ns=7_000_000_000,
        peak_memory_bytes=4096,
        cpu_throttle=None,
        cpu_pressure_some_ns=None,
        cpu_peak=None,
        peak_swap_bytes=None,
        peak_open_files=None,
    )
    assert_true(Bool(read.value().usage) and read.value().usage.value() == expected, "the usage")

    var no_usage = decode_job(_without(_job_row(_counted()), 40))
    assert_false(Bool(no_usage.result.value().usage), "no usage")
    assert_true(no_usage.carried == Carried(), "nothing is carried")


def _peaked(peak: Optional[CpuPeak]) raises -> JobRecord:
    """A job whose usage has the given CPU peak."""
    var usage = _plain_usage()
    usage.cpu_peak = peak.copy()
    return _with_usage(usage)


def test_the_cpu_peak_of_a_usage_is_stored_under_tag_62_when_reported() raises:
    """The CPU peak is stored under tag 62 as 16 bytes (the millicores, then the
    window in microseconds, each a u64 big-endian), a usage without it writes no
    tag 62, tag 40 keeps its 20 bytes either way, and the peak reads back exactly.
    Catches a value written under another tag, the two numbers swapped, and a tag
    written for a `None`."""
    var job = _peaked(Optional[CpuPeak](CpuPeak(millicores=3_500, window_usec=5_000_000)))
    var row = _job_row(job)
    assert_true(_is(_field_of(row, 62), _cat(be_u64(3_500), be_u64(5_000_000))), "tag 62")
    assert_equal(_len_of(row, 40), 20, "tag 40")
    assert_true(_same(_read_result(row), job.result), "reads back")

    var none = _peaked(None)
    var none_row = _job_row(none)
    assert_false(_has(none_row, 62), "no tag 62 for none")
    assert_true(_same(_read_result(none_row), none.result), "none reads back")


def test_a_usage_row_without_tag_62_reads_with_no_cpu_peak() raises:
    """A usage row without tag 62 reads with no CPU peak and keeps the rest of its
    usage, and tag 62 without tag 40 reads with no usage and is not carried.
    Catches a reader that refuses an older row and one that invents a usage from
    tag 62 alone."""
    var job = _peaked(Optional[CpuPeak](CpuPeak(millicores=1, window_usec=2)))
    var read = _read_result(_without(_job_row(job), 62))
    assert_true(_same(read, _peaked(None).result), "the usage without a peak")

    var no_usage = decode_job(_without(_job_row(job), 40))
    assert_false(Bool(no_usage.result.value().usage), "no usage")
    assert_true(no_usage.carried == Carried(), "nothing is carried")


def _swapped(peak_swap_bytes: Optional[UInt64]) raises -> JobRecord:
    """A job whose usage has the given swap peak."""
    var usage = _plain_usage()
    usage.peak_swap_bytes = peak_swap_bytes
    return _with_usage(usage)


def test_the_swap_peak_of_a_usage_is_stored_under_tag_74_when_reported() raises:
    """The swap peak is stored under tag 74 as a u64 big-endian, a usage without
    it writes no tag 74, a swap peak of 0 (measured, none used) is stored and
    reads back as `Some(0)`, the largest value reads back exactly, and tag 40
    keeps its 20 bytes either way. Catches a swap peak the store drops, a value
    written under another tag, and a tag written for a `None`."""
    var values = List[UInt64]()
    values.append(UInt64(512) << 20)
    values.append(0)
    values.append(UInt64.MAX)
    for i in range(len(values)):
        var job = _swapped(Optional[UInt64](values[i]))
        var row = _job_row(job)
        assert_true(_is(_field_of(row, 74), be_u64(values[i])), "tag 74 of " + String(values[i]))
        assert_equal(_len_of(row, 40), 20, "tag 40 of " + String(values[i]))
        assert_true(_same(_read_result(row), job.result), "reads back " + String(values[i]))

    var none = _swapped(None)
    var none_row = _job_row(none)
    assert_false(_has(none_row, 74), "no tag 74 for none")
    assert_true(_same(_read_result(none_row), none.result), "none reads back")


def test_a_usage_row_without_tag_74_reads_with_no_swap_peak() raises:
    """A usage row without tag 74 reads with no swap peak and keeps the rest of its
    usage, and tag 74 without tag 40 reads with no usage and is not carried.
    Catches a reader that refuses an older row and one that invents a usage from
    tag 74 alone."""
    var job = _swapped(Optional[UInt64](UInt64(1) << 30))
    var read = _read_result(_without(_job_row(job), 74))
    assert_true(_same(read, _swapped(None).result), "the usage without a swap peak")

    var no_usage = decode_job(_without(_job_row(job), 40))
    assert_false(Bool(no_usage.result.value().usage), "no usage")
    assert_true(no_usage.carried == Carried(), "nothing is carried")


def test_a_build_without_tag_74_carries_the_swap_peak() raises:
    """A build from before tag 74 reads a row that holds it, keeps it as a field it
    does not know, and writes it back byte for byte when it rewrites the job for a
    change of a field it does know; this build reads that row with the original
    swap peak. Catches a swap peak lost when a server of the release before
    rewrites the row during a roll."""
    var job = _swapped(Optional[UInt64](UInt64(3) << 28))
    var row = _job_row(job)
    var older = decode_job(_without(row, 74))
    assert_false(Bool(older.result.value().usage.value().peak_swap_bytes), "not read")
    var value = _field_of(row, 74)
    assert_true(Bool(value), "the original writes it")
    var original = value.value().copy()
    older.carried.insert(74, value.take())
    older.cancel_requested = True
    var rewritten = _job_row(older)
    assert_true(_is(_field_of(rewritten, 74), original), "tag 74 is written back")
    var expected = job.copy()
    expected.cancel_requested = True
    assert_true(decode_job(rewritten) == expected, "this build reads the original swap peak")


def main() raises:
    test_the_cpu_counters_of_a_usage_are_stored_under_their_own_tags()
    test_a_usage_row_without_the_cpu_tags_reads_with_none()
    test_the_cpu_peak_of_a_usage_is_stored_under_tag_62_when_reported()
    test_a_usage_row_without_tag_62_reads_with_no_cpu_peak()
    test_the_swap_peak_of_a_usage_is_stored_under_tag_74_when_reported()
    test_a_usage_row_without_tag_74_reads_with_no_swap_peak()
    test_a_build_without_tag_74_carries_the_swap_peak()
    print("test_codec_result_fields: PASS")
