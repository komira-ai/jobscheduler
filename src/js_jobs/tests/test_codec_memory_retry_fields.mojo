# =============================================================================
# test_codec_memory_retry_fields.mojo: the least memory a job's later attempts
# book after a kill for memory (tag 77 of a job row): its round trip, what a job
# without it writes, and a value a later build might write, which reads as none
# and is kept.
#
# Port of crates/js-jobs/src/codec/memory_retry_fields_tests.rs.
#
# Differences from the Rust code: the helpers of `codec/tests` are local
# (`_with`, `_without`, `_job_row`), the record is built by `full_job` and
# `bare_job` of `js_jobs.codec.fixtures`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId
from js_jobs.codec.core import Carried, Fields, Writer, list_value, time_bytes
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import bare_job, field_of, full_job, set_field
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.memory_retry_fields import RETRY_MEMORY
from js_jobs.record_rows import JobRecord

def _b(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _t(value: String) -> List[UInt8]:
    """The bytes of the text `value`."""
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _fr(*items: List[UInt8]) -> List[UInt8]:
    """A list value of `items`: each as its length (four bytes) and its
    bytes."""
    var all = List[List[UInt8]]()
    for i in range(len(items)):
        all.append(items[i].copy())
    return list_value(all)


def _at(secs: UInt64) -> StoreTime:
    """The time `secs` whole seconds in."""
    return StoreTime(secs * 1_000_000_000)


def _seconds(secs: UInt64) -> List[UInt8]:
    """A time of whole seconds as a row holds it."""
    return time_bytes(_at(secs))


def _host(text: String) raises -> HostId:
    """The host `text`."""
    return HostId.new(text)


def _job_row(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`."""
    return encode_job(job)


def _field_is(
    row: List[UInt8], tag: UInt16, expected: List[UInt8], what: String
) raises:
    """Checks that field `tag` of `row` holds `expected`."""
    var found = field_of(row, tag)
    if not found:
        raise Error(what + ": the row has no field " + String(tag))
    if found.value() != expected:
        raise Error(what + ": field " + String(tag) + " holds other bytes")


def _field_absent(row: List[UInt8], tag: UInt16, what: String) raises:
    """Checks that `row` holds no field `tag`."""
    if field_of(row, tag):
        raise Error(what + ": the row holds field " + String(tag))


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var out = set_field(row, tag, value)
    if not out:
        raise Error("the row parses")
    return out.value().copy()


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, 2)
    _ = fields.take_raw(tag)
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _job_err(row: List[UInt8]) -> Optional[DecodeError]:
    """What decoding `row` as a job refuses it with, if it does."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    """Checks that `why` is `expected`."""
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _job_reads_as(row: List[UInt8], expected: JobRecord, what: String) raises:
    """Checks that `row` decodes to `expected`."""
    var got = decode_job(row)
    assert_true(got == expected, what + ": the row did not read as the record")


def _retried_job(bytes: UInt64) -> JobRecord:
    """`full_job` run again for memory, its later attempts booking at least
    `bytes`."""
    var job = full_job()
    job.retry_memory_bytes = Optional[UInt64](bytes)
    return job^


def _eight_bytes(value: UInt64) -> List[UInt8]:
    """`value` as eight big-endian bytes."""
    var out = List[UInt8]()
    for i in range(8):
        out.append(UInt8((value >> UInt64(56 - 8 * i)) & 0xFF))
    return out^


def test_the_memory_is_eight_big_endian_bytes_under_tag_77_and_reads_back() raises:
    """The memory is written as eight big-endian bytes under tag 77 and reads
    back, for the least, a typical and the largest value. Catches the memory
    written under another tag or in another byte order, and one written but not
    read back."""
    var values = List[UInt64]()
    values.append(0)
    values.append(UInt64(3) << 30)
    values.append(UInt64.MAX)
    for i in range(len(values)):
        var bytes = values[i]
        var row = _job_row(_retried_job(bytes))
        _field_is(row, RETRY_MEMORY, _eight_bytes(bytes), String(bytes))
        _job_reads_as(row, _retried_job(bytes), String(bytes))


def test_a_job_without_the_memory_writes_the_row_it_wrote_before() raises:
    """A job never run again for memory writes no tag 77, and a row without it
    reads as having none. Catches a job never run again for memory writing the
    tag, so that its row would not be the bytes a build before the tag wrote,
    and a row without the tag (a build before it) read as having a memory."""
    _field_absent(_job_row(full_job()), RETRY_MEMORY, "full")
    _field_absent(_job_row(bare_job()), RETRY_MEMORY, "bare")
    var older = _without(_job_row(_retried_job(UInt64(3) << 30)), RETRY_MEMORY)
    assert_true(older == _job_row(full_job()), "the row from before the tag")
    assert_true(not decode_job(older).retry_memory_bytes, "no memory")


def test_a_value_this_build_does_not_read_is_none_and_is_written_back() raises:
    """A value of seven, nine or no bytes reads as no memory, keeps the rest of
    the job and is written back as it was. Catches a value a later build wrote
    refused (hiding the job), read as a memory, or dropped when the row is
    written again."""
    var lengths = List[Int]()
    lengths.append(0)
    lengths.append(7)
    lengths.append(9)
    for i in range(len(lengths)):
        var value = List[UInt8]()
        for _ in range(lengths[i]):
            value.append(1)
        var later = _with(_job_row(full_job()), RETRY_MEMORY, value)
        var read = decode_job(later)
        assert_true(not read.retry_memory_bytes, "none for " + String(lengths[i]))
        assert_true(read.state == full_job().state, "the state is kept")
        assert_true(
            _job_row(read) == later,
            String(lengths[i]) + ": the field was not kept",
        )


def main() raises:
    test_the_memory_is_eight_big_endian_bytes_under_tag_77_and_reads_back()
    test_a_job_without_the_memory_writes_the_row_it_wrote_before()
    test_a_value_this_build_does_not_read_is_none_and_is_written_back()
    print("test_codec_memory_retry_fields: PASS")
