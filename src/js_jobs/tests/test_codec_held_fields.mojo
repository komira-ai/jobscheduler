# =============================================================================
# test_codec_held_fields.mojo: the held, capacity and input refusals of a job
# row (tags 59, 63 and 82): the hosts round-trip in order beside a later field,
# a row from before them reads as having none and a job with none writes no
# field, the layout is pinned byte for byte, and every way a value can fail to
# parse is refused by tag.
#
# Port of crates/js-jobs/src/codec/held_fields_tests.rs.
#
# Differences from the Rust code: the helpers of `codec/tests` are local; the
# three "not valid" tests share one helper.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId
from js_jobs.codec.core import Carried, Fields, Writer, list_value, time_bytes
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import bare_job, field_of, full_job, set_field
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.whole_fields import (
    JOB_WHOLE_CAPACITY_REFUSALS,
    JOB_WHOLE_HELD_REFUSALS,
    JOB_WHOLE_INPUT_REFUSALS,
)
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


def _hosts(a: String, b: String, c: String) raises -> List[HostId]:
    """The hosts `a`, `b` and `c`, in this order."""
    var out = List[HostId]()
    out.append(_host(a))
    out.append(_host(b))
    out.append(_host(c))
    return out^


def _refused() raises -> JobRecord:
    """A job a held host refused twice and another host once, between them."""
    var job = bare_job()
    job.held_refusals = _hosts("host-b", "host-c", "host-b")
    return job^


def _crowded() raises -> JobRecord:
    """A job a host refused for capacity on two hosts, one of them twice."""
    var job = bare_job()
    job.capacity_refusals = _hosts("host-b", "host-c", "host-b")
    return job^


def _refuses_a_bad_list(tag: UInt16) raises:
    """Checks that a list that does not frame, an item that is not text and an
    item that is not a host id are each refused with `tag`."""
    var row = _job_row(full_job())
    _expect(
        _job_err(_with(row, tag, _b(0, 0))), DecodeError.bad_value(tag), "a cut list"
    )
    _expect(
        _job_err(_with(row, tag, _fr(_t("host-b"), _b(0xFF)))),
        DecodeError.not_utf8(tag),
        "an item that is not text",
    )
    _expect(
        _job_err(_with(row, tag, _fr(_t("Host B")))),
        DecodeError.bad_value(tag),
        "an item that is not a host id",
    )


def test_a_job_row_round_trips_its_held_refusals_in_order_with_a_later_field_beside_them() raises:
    """The held refusals are a list of host text, in order, under tag 59; the
    record reads back as written and a later build's field beside it is kept
    when the row is written again. Catches the held refusals written under
    another tag, in another shape, sorted or with a repeat dropped (the count
    is the list's length), or dropped by a rewrite."""
    var job = _refused()
    var row = _job_row(job)
    _field_is(
        row,
        59,
        _fr(_t("host-b"), _t("host-c"), _t("host-b")),
        "the refusals are a list of host text, in order",
    )
    _job_reads_as(row, job, "the row")
    var read = decode_job(_with(row, 902, _t("later")))
    assert_true(
        len(read.held_refusals) == 3 and read.held_refusals[2] == _host("host-b"),
        "the refusals",
    )
    var rewritten = _job_row(read)
    _field_is(rewritten, 902, _t("later"), "the later field")
    _field_is(rewritten, 59, field_of(row, 59).value(), "the refusals")


def test_a_job_with_no_held_refusal_writes_no_field_and_an_older_row_reads_as_having_none() raises:
    """A job with no held refusal writes no tag 59 and a row from before the
    field reads as having none. Catches a default that is written, which would
    change the bytes of every row written before the field, and a row from
    before it that is refused or read as having refusals."""
    _field_absent(_job_row(bare_job()), 59, "bare")
    var older = _without(_job_row(full_job()), JOB_WHOLE_HELD_REFUSALS)
    var expected = full_job()
    expected.held_refusals = List[HostId]()
    _job_reads_as(older, expected, "the older row")


def test_a_held_refusal_field_that_is_not_valid_is_refused_by_tag() raises:
    """A list that does not frame, an item that is not text and an item that is
    not a host id are each refused with the tag. Catches a list read from a
    value that is not one."""
    _refuses_a_bad_list(59)


def test_a_job_row_round_trips_its_capacity_refusals_in_order_apart_from_its_held_refusals() raises:
    """The capacity refusals are a list of host text, in order, under tag 63,
    apart from the held refusals; the record reads back as written and a later
    build's field beside it is kept when the row is written again. Catches the
    capacity refusals written under another tag, sorted or with a repeat
    dropped, or mixed with the held refusals."""
    var job = _crowded()
    var held = List[HostId]()
    held.append(_host("host-d"))
    job.held_refusals = held^
    var row = _job_row(job)
    _field_is(
        row,
        63,
        _fr(_t("host-b"), _t("host-c"), _t("host-b")),
        "the refusals are a list of host text, in order",
    )
    _field_is(row, 59, _fr(_t("host-d")), "the held refusals")
    _job_reads_as(row, job, "the row")
    var read = decode_job(_with(row, 902, _t("later")))
    assert_equal(len(read.capacity_refusals), 3)
    var rewritten = _job_row(read)
    _field_is(rewritten, 902, _t("later"), "the later field")
    _field_is(rewritten, 63, field_of(row, 63).value(), "the refusals")


def test_a_job_with_no_capacity_refusal_writes_no_field_and_an_older_row_reads_as_having_none() raises:
    """A job with no capacity refusal writes no tag 63 and a row from before
    the field reads as having none. Catches a default that is written, which
    would change the bytes of every row written before the field, and a row
    from before it that is refused or read as having refusals."""
    _field_absent(_job_row(bare_job()), 63, "bare")
    var older = _without(_job_row(full_job()), JOB_WHOLE_CAPACITY_REFUSALS)
    var expected = full_job()
    expected.capacity_refusals = List[HostId]()
    _job_reads_as(older, expected, "the older row")


def test_a_capacity_refusal_field_that_is_not_valid_is_refused_by_tag() raises:
    """A list that does not frame, an item that is not text and an item that is
    not a host id are each refused with the tag. Catches a list read from a
    value that is not one."""
    _refuses_a_bad_list(63)


def test_a_job_row_round_trips_its_input_refusals_in_order_apart_from_the_other_lists() raises:
    """The input refusals are a list of host text, in order, under tag 82,
    apart from the held and capacity refusals; the record reads back as
    written and a later build's field beside it is kept when the row is
    written again. Catches the input refusals written under another tag,
    sorted, with a repeat dropped, or mixed with the held or the capacity
    refusals."""
    var job = _crowded()
    job.input_refusals = _hosts("host-e", "host-b", "host-e")
    var held = List[HostId]()
    held.append(_host("host-d"))
    job.held_refusals = held^
    var row = _job_row(job)
    _field_is(
        row,
        82,
        _fr(_t("host-e"), _t("host-b"), _t("host-e")),
        "the refusals are a list of host text, in order",
    )
    _field_is(row, 59, _fr(_t("host-d")), "the held refusals")
    _field_is(
        row,
        63,
        _fr(_t("host-b"), _t("host-c"), _t("host-b")),
        "the capacity refusals",
    )
    _job_reads_as(row, job, "the row")
    var read = decode_job(_with(row, 902, _t("later")))
    assert_equal(len(read.input_refusals), 3)
    var rewritten = _job_row(read)
    _field_is(rewritten, 902, _t("later"), "the later field")
    _field_is(rewritten, 82, field_of(row, 82).value(), "the refusals")


def test_a_job_with_no_input_refusal_writes_no_field_and_an_older_row_reads_as_having_none() raises:
    """A job with no input refusal writes no tag 82 and a row from before the
    field reads as having none. Catches a default that is written, which would
    change the bytes of every row written before the field, and a row from
    before it that is refused or read as having refusals."""
    _field_absent(_job_row(bare_job()), 82, "bare")
    var older = _without(_job_row(full_job()), JOB_WHOLE_INPUT_REFUSALS)
    var expected = full_job()
    expected.input_refusals = List[HostId]()
    _job_reads_as(older, expected, "the older row")


def test_an_input_refusal_field_that_is_not_valid_is_refused_by_tag() raises:
    """A list that does not frame, an item that is not text and an item that is
    not a host id are each refused with the tag. Catches a list read from a
    value that is not one."""
    _refuses_a_bad_list(82)


def main() raises:
    test_a_job_row_round_trips_its_held_refusals_in_order_with_a_later_field_beside_them()
    test_a_job_with_no_held_refusal_writes_no_field_and_an_older_row_reads_as_having_none()
    test_a_held_refusal_field_that_is_not_valid_is_refused_by_tag()
    test_a_job_row_round_trips_its_capacity_refusals_in_order_apart_from_its_held_refusals()
    test_a_job_with_no_capacity_refusal_writes_no_field_and_an_older_row_reads_as_having_none()
    test_a_capacity_refusal_field_that_is_not_valid_is_refused_by_tag()
    test_a_job_row_round_trips_its_input_refusals_in_order_apart_from_the_other_lists()
    test_a_job_with_no_input_refusal_writes_no_field_and_an_older_row_reads_as_having_none()
    test_an_input_refusal_field_that_is_not_valid_is_refused_by_tag()
    print("test_codec_held_fields: PASS")
