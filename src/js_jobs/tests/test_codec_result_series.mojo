# =============================================================================
# test_codec_result_series.mojo: the series of a job row's result: the CPU series
# (tag 64), the memory series (tag 65) and the flag that says the memory series
# counts swap (tag 86): their bytes, their size, a row from before them, a
# series that is not well formed and the values refused.
#
# The port of the series tests of
# crates/js-jobs/src/codec/result_fields_tests.rs
# (`the_cpu_series_of_a_result_is_stored_under_tag_64`,
# `a_full_series_is_267_bytes`, `a_series_is_kept_without_a_usage`,
# `a_row_from_before_tag_64_reads_with_no_series`,
# `a_series_that_is_not_well_formed_is_not_stored`,
# `a_bad_series_value_is_refused`,
# `the_memory_series_of_a_result_is_stored_under_tag_65`,
# `a_full_memory_series_is_523_bytes`, `a_memory_series_is_kept_without_a_usage`,
# `a_row_from_before_tag_65_reads_with_no_memory_series`,
# `a_memory_series_that_is_not_well_formed_is_not_stored`,
# `a_bad_memory_series_value_is_refused`,
# `a_memory_series_that_counts_swap_is_marked_by_tag_86`).
#
# Differences from the Rust tests:
# - Tags are written as numbers, not through the tag constants.
# - `field_of`, `set_field` and `without` are private helpers of this file, on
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


def _cpu_series(points: List[UInt16], partial: Bool) -> CpuSeries:
    """A series of `points` at 2 s a point over a run of 5.5 s."""
    var made = CpuSeries.new(2, points.copy(), 5_500_000, partial)
    return made.take()


def _with_series(series: Optional[CpuSeries]) raises -> JobRecord:
    """A job whose result has the given CPU series."""
    var result = _full_result()
    result.cpu_series = series.copy()
    return _job_of(Optional[JobResult](result^))


def _same_field(a: Optional[List[UInt8]], b: Optional[List[UInt8]]) -> Bool:
    """Whether two fields are both absent or hold the same bytes."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()


def _pts(*values: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for i in range(len(values)):
        out.append(UInt16(values[i]))
    return out^


def test_the_cpu_series_of_a_result_is_stored_under_tag_64() raises:
    """The CPU series is stored under tag 64 as the granularity (u16), the run
    length in microseconds (u64), the partial flag (a byte) and each point (u16),
    all big-endian, a series that is not partial writes a 0 flag, a result with
    none writes no tag 64, and each reads back exactly. Catches a value written
    under another tag, a field swapped, the flag inverted, a width changed, and a
    tag written for a `None`."""
    var job = _with_series(Optional[CpuSeries](_cpu_series(_pts(0, 16, 40), True)))
    var row = _job_row(job)
    var expected = _cat(_cat(_b(0, 2), be_u64(5_500_000)), _cat(_b(1), _b(0, 0, 0, 16, 0, 40)))
    assert_true(_is(_field_of(row, 64), expected), "tag 64")
    assert_true(_same(_read_result(row), job.result), "reads back")

    var whole = _with_series(Optional[CpuSeries](_cpu_series(_pts(65535), False)))
    var whole_row = _job_row(whole)
    var whole_expected = _cat(_cat(_b(0, 2), be_u64(5_500_000)), _cat(_b(0), _b(0xFF, 0xFF)))
    assert_true(_is(_field_of(whole_row, 64), whole_expected), "a whole series")
    assert_true(_same(_read_result(whole_row), whole.result), "a whole series reads back")

    var empty = _with_series(Optional[CpuSeries](_cpu_series(List[UInt16](), False)))
    var empty_row = _job_row(empty)
    assert_equal(_len_of(empty_row, 64), 11)
    assert_true(_same(_read_result(empty_row), empty.result), "an empty series reads back")

    var none = _with_series(None)
    var none_row = _job_row(none)
    assert_false(_has(none_row, 64), "no tag 64 for none")
    assert_true(_same(_read_result(none_row), none.result), "none reads back")


def test_a_full_series_is_267_bytes() raises:
    """The most a series holds, 128 points, is a 267-byte value: the 128 points and
    the 2-byte granularity make 258 bytes, and the run length and the flag add the
    other 9. Catches a width that grows a row past what a series is budgeted."""
    var points = List[UInt16]()
    for _ in range(128):
        points.append(7)
    var full = _with_series(Optional[CpuSeries](_cpu_series(points, False)))
    var length = _len_of(_job_row(full), 64)
    assert_equal(length, 267)
    assert_equal(length - 8 - 1, 258)


def test_a_series_is_kept_without_a_usage() raises:
    """A series is stored and read whether or not the result has a usage: with no
    tag 40 the series still reads. Catches a series tied to the usage, as the CPU
    counters are, which would drop a series an agent reported without one."""
    var result = _full_result()
    result.usage = None
    result.cpu_series = Optional[CpuSeries](_cpu_series(_pts(1, 2), False))
    var job = _job_of(Optional[JobResult](result^))
    var row = _job_row(job)
    assert_false(_has(row, 40), "no usage")
    assert_true(_has(row, 64), "a series")
    assert_true(_same(_read_result(row), job.result), "reads back")


def test_a_row_from_before_tag_64_reads_with_no_series() raises:
    """A row from before tag 64 (every field but the series) reads with no series
    and keeps the rest of its result, and carries nothing. Catches a reader that
    refuses a row an older build wrote, or one that invents a series."""
    var job = _with_series(Optional[CpuSeries](_cpu_series(_pts(3), False)))
    var older = _without(_job_row(job), 64)
    var read = decode_job(older)
    assert_true(_same(read.result, _with_series(None).result), "the result without a series")
    assert_true(read.carried == Carried(), "nothing is carried")


def test_a_series_that_is_not_well_formed_is_not_stored() raises:
    """A series whose granularity is not a power of two, one that does not fit 16
    bits, zero, and 129 points are not written, so the row reads with none. Catches
    a row written that this build then refuses to read."""
    var granularities = List[UInt32]()
    granularities.append(3)
    granularities.append(1 << 16)
    granularities.append(0)
    granularities.append(1)
    var counts = List[Int]()
    counts.append(1)
    counts.append(1)
    counts.append(1)
    counts.append(129)
    for i in range(len(granularities)):
        var points = List[UInt16]()
        for _ in range(counts[i]):
            points.append(1)
        var series = CpuSeries(
            granularity_secs=granularities[i], points=points^, run_usec=1, partial=False
        )
        var row = _job_row(_with_series(Optional[CpuSeries](series^)))
        assert_false(_has(row, 64), "tag 64 of " + String(granularities[i]) + " " + String(counts[i]))
        assert_true(_same(_read_result(row), _with_series(None).result), "reads without one")


def _series_value(granularity: Int, partial: Int, points: Int) -> List[UInt8]:
    """A tag 64 value: the head and `points` zero points."""
    var head = _cat(be_u16(UInt16(granularity)), _cat(be_u64(1), _b(partial)))
    return _cat(head, _zeros(points * 2))


def _row_with_64(value: List[UInt8]) raises -> List[UInt8]:
    return _with(_job_row(_with_series(None)), 64, value)


def test_a_bad_series_value_is_refused() raises:
    """A tag 64 that is too short, has half a point, has a partial flag that is not
    0 or 1, a granularity that is not a power of two (or is zero), or more than 128
    points is refused with the tag named, and the row does not read, while the
    widest series (128 points at 32768 s) reads. Catches a reader that accepts a
    series no agent writes."""
    _expect(_err(_row_with_64(_zeros(10))), DecodeError.bad_length(64), "ten bytes")
    _expect(_err(_row_with_64(List[UInt8]())), DecodeError.bad_length(64), "no bytes")
    var odd = _series_value(1, 0, 2)
    odd.append(0)
    _expect(_err(_row_with_64(odd)), DecodeError.bad_length(64), "half a point")
    _expect(_err(_row_with_64(_series_value(1, 2, 2))), DecodeError.bad_value(64), "a flag of 2")
    _expect(_err(_row_with_64(_series_value(3, 0, 2))), DecodeError.bad_value(64), "granularity 3")
    _expect(_err(_row_with_64(_series_value(0, 0, 2))), DecodeError.bad_value(64), "granularity 0")
    _expect(_err(_row_with_64(_series_value(1, 0, 129))), DecodeError.bad_value(64), "129 points")
    var widest = decode_job(_row_with_64(_series_value(32768, 1, 128)))
    var series = widest.result.value().cpu_series.value().copy()
    assert_equal(series.granularity_secs, 32768)
    assert_equal(len(series.points), 128)


def _memory_series(points: List[UInt32], partial: Bool) -> MemorySeries:
    """A memory series of `points` MiB at 4 s a point over a run of 9.5 s."""
    var made = MemorySeries.new(4, points.copy(), 9_500_000, partial)
    return made.take()


def _mem(*values: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(UInt32(values[i]))
    return out^


def _with_memory(series: Optional[MemorySeries]) raises -> JobRecord:
    """A job whose result has the given memory series."""
    var result = _full_result()
    result.memory_series = series.copy()
    return _job_of(Optional[JobResult](result^))


def test_the_memory_series_of_a_result_is_stored_under_tag_65() raises:
    """The memory series is stored under tag 65 as the granularity (u16), the run
    length in microseconds (u64), the partial flag (a byte) and each point (u32 of
    MiB), all big-endian, a result with none writes no tag 65, a series beside a
    CPU series does not disturb tag 64, and each reads back exactly. Catches a
    value written under another tag, a point kept at 16 bits, a field swapped, the
    flag inverted, and a tag written for a `None`."""
    var job = _with_memory(Optional[MemorySeries](_memory_series(_mem(0, 70_000, 5), True)))
    var row = _job_row(job)
    var head = _cat(_b(0, 4), _cat(be_u64(9_500_000), _b(1)))
    var points = _cat(_b(0, 0, 0, 0), _cat(be_u32(70_000), _b(0, 0, 0, 5)))
    assert_true(_is(_field_of(row, 65), _cat(head, points)), "tag 65")
    assert_true(
        _same_field(_field_of(row, 64), _field_of(_job_row(_with_memory(None)), 64)),
        "tag 64 is undisturbed",
    )
    assert_true(_same(_read_result(row), job.result), "reads back")

    var whole = _with_memory(Optional[MemorySeries](_memory_series(_mem(0xFFFFFFFF), False)))
    var whole_row = _job_row(whole)
    assert_equal(_field_of(whole_row, 65).value()[10], 0)
    assert_true(_same(_read_result(whole_row), whole.result), "a whole series reads back")

    var empty = _with_memory(Optional[MemorySeries](_memory_series(List[UInt32](), False)))
    var empty_row = _job_row(empty)
    assert_equal(_len_of(empty_row, 65), 11)
    assert_true(_same(_read_result(empty_row), empty.result), "an empty series reads back")

    var none = _with_memory(None)
    var none_row = _job_row(none)
    assert_false(_has(none_row, 65), "no tag 65 for none")
    assert_true(_same(_read_result(none_row), none.result), "none reads back")


def test_a_full_memory_series_is_523_bytes() raises:
    """The most a memory series holds, 128 points, is a 523-byte value: the 11-byte
    head and 4 bytes a point. Catches a width that grows a row past what a series
    is budgeted."""
    var points = List[UInt32]()
    for _ in range(128):
        points.append(7)
    var full = _with_memory(Optional[MemorySeries](_memory_series(points, False)))
    assert_equal(_len_of(_job_row(full), 65), 523)


def test_a_memory_series_is_kept_without_a_usage() raises:
    """A memory series is stored and read whether or not the result has a usage,
    and beside a CPU series: with no tag 40 it still reads. Catches a series tied
    to the usage, which would drop one an agent reported without it."""
    var result = _full_result()
    result.usage = None
    result.cpu_series = Optional[CpuSeries](_cpu_series(_pts(1), False))
    result.memory_series = Optional[MemorySeries](_memory_series(_mem(3, 4), False))
    var job = _job_of(Optional[JobResult](result^))
    var row = _job_row(job)
    assert_false(_has(row, 40), "no usage")
    assert_true(_has(row, 65), "a memory series")
    assert_true(_same(_read_result(row), job.result), "reads back")


def test_a_row_from_before_tag_65_reads_with_no_memory_series() raises:
    """A row from before tag 65 reads with no memory series, keeps the rest of its
    result (the CPU series included) and carries nothing. Catches a reader that
    refuses a row an older build wrote, or invents a series."""
    var result = _full_result()
    result.cpu_series = Optional[CpuSeries](_cpu_series(_pts(3), False))
    result.memory_series = Optional[MemorySeries](_memory_series(_mem(3), False))
    var job = _job_of(Optional[JobResult](result^))
    var read = decode_job(_without(_job_row(job), 65))
    var expected = _full_result()
    expected.cpu_series = Optional[CpuSeries](_cpu_series(_pts(3), False))
    expected.memory_series = None
    assert_true(_same(read.result, Optional[JobResult](expected^)), "the result without it")
    assert_true(read.carried == Carried(), "nothing is carried")


def test_a_memory_series_that_is_not_well_formed_is_not_stored() raises:
    """A memory series whose granularity is not a power of two, one that does not
    fit 16 bits, zero, and 129 points are not written, so the row reads with none.
    Catches a row written that this build then refuses to read."""
    var granularities = List[UInt32]()
    granularities.append(3)
    granularities.append(1 << 16)
    granularities.append(0)
    granularities.append(1)
    var counts = List[Int]()
    counts.append(1)
    counts.append(1)
    counts.append(1)
    counts.append(129)
    for i in range(len(granularities)):
        var points = List[UInt32]()
        for _ in range(counts[i]):
            points.append(1)
        var series = MemorySeries(
            granularity_secs=granularities[i],
            points=points^,
            run_usec=1,
            partial=False,
            counts_swap=False,
        )
        var row = _job_row(_with_memory(Optional[MemorySeries](series^)))
        assert_false(_has(row, 65), "tag 65 of " + String(granularities[i]) + " " + String(counts[i]))
        assert_true(_same(_read_result(row), _with_memory(None).result), "reads without one")


def _memory_value(granularity: Int, partial: Int, points: Int) -> List[UInt8]:
    """A tag 65 value: the head and `points` zero points."""
    var head = _cat(be_u16(UInt16(granularity)), _cat(be_u64(1), _b(partial)))
    return _cat(head, _zeros(points * 4))


def _row_with_65(value: List[UInt8]) raises -> List[UInt8]:
    return _with(_job_row(_with_memory(None)), 65, value)


def test_a_bad_memory_series_value_is_refused() raises:
    """A tag 65 that is too short, has a part of a point, has a partial flag that
    is not 0 or 1, a granularity that is not a power of two (or is zero), or more
    than 128 points is refused with the tag named, and the row does not read, while
    the widest series (128 points at 32768 s) reads. Catches a reader that accepts
    a series no agent writes."""
    _expect(_err(_row_with_65(_zeros(10))), DecodeError.bad_length(65), "ten bytes")
    _expect(_err(_row_with_65(List[UInt8]())), DecodeError.bad_length(65), "no bytes")
    for extra in range(1, 4):
        var odd = _memory_value(1, 0, 2)
        odd.extend(Span(_zeros(extra)))
        _expect(_err(_row_with_65(odd)), DecodeError.bad_length(65), "part of a point")
    _expect(_err(_row_with_65(_memory_value(1, 2, 2))), DecodeError.bad_value(65), "a flag of 2")
    _expect(_err(_row_with_65(_memory_value(3, 0, 2))), DecodeError.bad_value(65), "granularity 3")
    _expect(_err(_row_with_65(_memory_value(0, 0, 2))), DecodeError.bad_value(65), "granularity 0")
    _expect(_err(_row_with_65(_memory_value(1, 0, 129))), DecodeError.bad_value(65), "129 points")
    var widest = decode_job(_row_with_65(_memory_value(32768, 1, 128)))
    var series = widest.result.value().memory_series.value().copy()
    assert_equal(series.granularity_secs, 32768)
    assert_equal(len(series.points), 128)


def test_a_memory_series_that_counts_swap_is_marked_by_tag_86() raises:
    """A memory series that counts the job's pages in swap is marked by tag 86, a
    byte 1, beside a tag 65 whose bytes are a plain series', and reads back as
    counting swap; a series that counts no swap writes no tag 86; a row from before
    tag 86 reads its series as counting no swap; a tag 86 beside no tag 65 reads
    with no series, and a 0 as counting no swap; and a byte other than 0 or 1 is
    refused with the tag named. Catches the flag lost across a write and a read, a
    flag written on every series, and one read without a series."""
    var plain = _memory_series(_mem(600, 800), False)
    var counting = plain.copy()
    counting.counts_swap = True
    var job = _with_memory(Optional[MemorySeries](counting^))
    var row = _job_row(job)
    var plain_row = _job_row(_with_memory(Optional[MemorySeries](plain.copy())))
    assert_true(_is(_field_of(row, 86), _b(1)), "tag 86")
    assert_true(_same_field(_field_of(row, 65), _field_of(plain_row, 65)), "tag 65 is a plain series'")
    assert_true(_same(_read_result(row), job.result), "reads back")
    assert_false(_has(plain_row, 86), "no flag for a plain series")

    var older = decode_job(_without(row, 86))
    assert_true(
        _same(older.result, _with_memory(Optional[MemorySeries](plain.copy())).result),
        "a row from before tag 86",
    )
    var lone = decode_job(_without(row, 65))
    assert_true(_same(lone.result, _with_memory(None).result), "a flag without a series")
    var zero = decode_job(_with(row, 86, _b(0)))
    assert_true(
        _same(zero.result, _with_memory(Optional[MemorySeries](plain^)).result),
        "a flag of 0",
    )
    _expect(_err(_with(row, 86, _b(2))), DecodeError.bad_value(86), "a flag of 2")


def main() raises:
    test_the_cpu_series_of_a_result_is_stored_under_tag_64()
    test_a_full_series_is_267_bytes()
    test_a_series_is_kept_without_a_usage()
    test_a_row_from_before_tag_64_reads_with_no_series()
    test_a_series_that_is_not_well_formed_is_not_stored()
    test_a_bad_series_value_is_refused()
    test_the_memory_series_of_a_result_is_stored_under_tag_65()
    test_a_full_memory_series_is_523_bytes()
    test_a_memory_series_is_kept_without_a_usage()
    test_a_row_from_before_tag_65_reads_with_no_memory_series()
    test_a_memory_series_that_is_not_well_formed_is_not_stored()
    test_a_bad_memory_series_value_is_refused()
    test_a_memory_series_that_counts_swap_is_marked_by_tag_86()
    print("test_codec_result_series: PASS")
