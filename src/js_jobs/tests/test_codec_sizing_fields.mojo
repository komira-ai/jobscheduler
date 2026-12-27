# =============================================================================
# test_codec_sizing_fields.mojo: the sizing history of an allocation row (tag
# 16): it round-trips, an older row without it reads as none, a value this
# build does not understand reads as none and never fails the row, and the
# layout is pinned byte for byte.
#
# Port of crates/js-jobs/src/codec/sizing_fields_tests.rs.
#
# Differences from the Rust code: the helpers of `codec/tests` are local.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId
from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import Carried, Fields, Writer, list_value, time_bytes
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import allocation, field_of, set_field, shape
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import SizedFrom

comptime SIZED_FROM_TAG: UInt16 = 16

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


def _alloc_row(allocation: AllocationRecord) raises -> List[UInt8]:
    """The row of `allocation`."""
    return encode_allocation(allocation)


def _alloc_err(row: List[UInt8]) -> Optional[DecodeError]:
    """What decoding `row` as an allocation refuses it with, if it does."""
    try:
        _ = decode_allocation(row)
    except e:
        return e^
    return None


def _alloc_reads_as(
    row: List[UInt8], expected: AllocationRecord, what: String
) raises:
    """Checks that `row` decodes to `expected`."""
    var got = decode_allocation(row)
    assert_true(got == expected, what + ": the row did not read as the record")


def _sized(from_: Optional[SizedFrom]) raises -> AllocationRecord:
    """The allocation of the tests with the sizing history `from_`."""
    var record = allocation(shape())
    record.sized_from = from_
    return record^


def test_a_sized_from_round_trips_as_one_byte_per_history() raises:
    """Every history reads back as written, as one byte of its own (1 class, 2
    fallback, 3 cold, 4 over-cap), and none writes no field. Catches two
    histories sharing a byte, a history lost on the way through the row, and a
    none written as a value."""
    var histories = List[SizedFrom]()
    histories.append(SizedFrom.Class)
    histories.append(SizedFrom.Fallback)
    histories.append(SizedFrom.Cold)
    histories.append(SizedFrom.OverCap)
    for i in range(len(histories)):
        var row = _alloc_row(_sized(Optional[SizedFrom](histories[i])))
        _field_is(row, SIZED_FROM_TAG, _b(i + 1), "history " + String(i))
        _alloc_reads_as(row, _sized(Optional[SizedFrom](histories[i])), "the row")
    var row = _alloc_row(_sized(Optional[SizedFrom]()))
    _field_absent(row, SIZED_FROM_TAG, "none")
    _alloc_reads_as(row, _sized(Optional[SizedFrom]()), "none")


def test_an_allocation_row_without_the_sized_from_tag_reads_as_none() raises:
    """A row an older build wrote, with no sizing tag, reads with none. Catches
    a row from before the field refused or read as having a history."""
    var row = _alloc_row(_sized(Optional[SizedFrom](SizedFrom.Class)))
    var older = _without(row, SIZED_FROM_TAG)
    _alloc_reads_as(older, _sized(Optional[SizedFrom]()), "the older row")


def test_an_unknown_sized_from_value_reads_as_none() raises:
    """A byte this build does not know, or a value of another length, reads as
    none and the row still decodes. Catches a newer build's history failing an
    older reader's row."""
    var row = _alloc_row(_sized(Optional[SizedFrom](SizedFrom.Class)))
    var values = List[List[UInt8]]()
    values.append(_b(0))
    values.append(_b(5))
    values.append(_b(255))
    values.append(_b())
    values.append(_b(1, 1))
    for i in range(len(values)):
        var odd = _with(row, SIZED_FROM_TAG, values[i])
        _alloc_reads_as(odd, _sized(Optional[SizedFrom]()), "value " + String(i))


def main() raises:
    test_a_sized_from_round_trips_as_one_byte_per_history()
    test_an_allocation_row_without_the_sized_from_tag_reads_as_none()
    test_an_unknown_sized_from_value_reads_as_none()
    print("test_codec_sizing_fields: PASS")
