# =============================================================================
# test_codec_prediction_fields.mojo: what placement predicted, on an allocation
# row (tag 17): it round-trips, an older row without it reads as none, bytes
# this build cannot read as a prediction read as none and never fail the row,
# and the layout is pinned.
#
# Port of crates/js-jobs/src/codec/prediction_fields_tests.rs.
#
# Differences from the Rust code: the helpers of `codec/tests` are local.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import (
    CpuBasis,
    CpuPrediction,
    CurveMode,
    HostId,
    HostProjection,
    MemoryBasis,
    MemoryPrediction,
    Prediction,
    Slots,
)
from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import Carried, Fields, Writer, list_value, time_bytes
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import allocation, field_of, set_field, shape
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import SizedFrom

comptime PREDICTION_TAG: UInt16 = 17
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


def _slots(base: UInt64) -> Slots:
    """65 slots counting up from `base`."""
    var values = List[UInt64]()
    for slot in range(65):
        values.append(base + UInt64(slot))
    return Slots.new(values^).value().copy()


def _sample() -> Prediction:
    """A prediction with a curve, a host projection and a flat memory."""
    return Prediction(
        1_700_000_000_123,
        CurveMode.On,
        CpuPrediction(
            2000,
            CpuBasis.Curve(_slots(100)),
            True,
            Optional[Slots](_slots(40)),
        ),
        MemoryPrediction(512, MemoryBasis.Unscored()),
        Optional[HostProjection](HostProjection(_slots(4000), 300, 8800)),
        Optional[HostProjection](),
    )


def _predicted(prediction: Optional[Prediction]) raises -> AllocationRecord:
    """The allocation of the tests with `prediction`."""
    var record = allocation(shape())
    record.prediction = prediction.copy()
    return record^


def test_a_prediction_round_trips_as_its_own_encoding() raises:
    """A prediction reads back as written, and its field holds exactly the
    bytes of `Prediction.encode`; none writes no field. Catches a prediction
    lost on the way through the row, a field of other bytes, and a none
    written as a value."""
    var row = _alloc_row(_predicted(Optional[Prediction](_sample())))
    _field_is(row, PREDICTION_TAG, _sample().encode(), "the encoding")
    _alloc_reads_as(row, _predicted(Optional[Prediction](_sample())), "the row")
    row = _alloc_row(_predicted(Optional[Prediction]()))
    _field_absent(row, PREDICTION_TAG, "none")
    _alloc_reads_as(row, _predicted(Optional[Prediction]()), "none")


def test_an_allocation_row_without_the_prediction_tag_reads_as_none() raises:
    """A row an older build wrote, with no prediction tag, reads with none, and
    a row with a prediction differs from it by that one field. Catches a row
    from before the field refused or read as having a prediction, and a
    prediction written beside other fields' bytes."""
    var record = _predicted(Optional[Prediction](_sample()))
    record.sized_from = Optional[SizedFrom](SizedFrom.Cold)
    var with_one = _alloc_row(record)
    var older = _without(with_one, PREDICTION_TAG)
    var expected = _predicted(Optional[Prediction]())
    expected.sized_from = Optional[SizedFrom](SizedFrom.Cold)
    _alloc_reads_as(older, expected, "the older row")
    _field_is(older, SIZED_FROM_TAG, _b(3), "the history")
    assert_true(older == _alloc_row(expected), "the row without the prediction")


def test_an_unreadable_prediction_reads_as_none() raises:
    """Bytes that are no prediction this build reads (nothing, a later format
    byte, a cut encoding, noise) read as none and the row still decodes.
    Catches a later build's prediction failing an older reader's row."""
    var row = _alloc_row(_predicted(Optional[Prediction](_sample())))
    var encoded = _sample().encode()
    var later = encoded.copy()
    later[0] = 255
    var cut = List[UInt8](encoded[0 : len(encoded) - 3])
    var values = List[List[UInt8]]()
    values.append(_b())
    values.append(_b(255))
    values.append(later^)
    values.append(cut^)
    values.append(_b(0, 1, 2, 3))
    for i in range(len(values)):
        var odd = _with(row, PREDICTION_TAG, values[i])
        _alloc_reads_as(odd, _predicted(Optional[Prediction]()), "value " + String(i))


def main() raises:
    test_a_prediction_round_trips_as_its_own_encoding()
    test_an_allocation_row_without_the_prediction_tag_reads_as_none()
    test_an_unreadable_prediction_reads_as_none()
    print("test_codec_prediction_fields: PASS")
