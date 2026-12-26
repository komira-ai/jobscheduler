# =============================================================================
# test_codec_whole_fields.mojo: the whole-host fields of a job row (tags 45 and
# 46) and of an allocation row (tags 14 and 15): each round-trips beside a later
# field, a row from before them reads with their defaults and a default writes
# no field, the layout is pinned byte for byte, and every way a value can fail
# to parse is refused by tag.
#
# Port of crates/js-jobs/src/codec/whole_fields_tests.rs.
#
# Differences from the Rust code: the helpers of `codec/tests` are local; a
# map of exclusions is built with `OrderedMap`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId
from js_jobs._ordered import OrderedMap
from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import (
    Carried,
    Fields,
    Writer,
    list_value,
    time_bytes,
)
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import (
    allocation,
    bare_job,
    field_of,
    full_job,
    set_field,
    shape,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.whole_fields import (
    ALLOC_WHOLE_PREPARE_DEADLINE,
    ALLOC_WHOLE_WALL_LIMIT_SECS,
    JOB_WHOLE_FAILED_PREPARES,
    JOB_WHOLE_PREPARE_BARS,
)
from js_jobs.record import Booked
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import Exclusion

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


def _kind(byte: Int, *rest: UInt8) -> List[UInt8]:
    """An exclusion's value: the kind byte and then `rest`."""
    var out = List[UInt8]()
    out.append(UInt8(byte))
    for i in range(len(rest)):
        out.append(rest[i])
    return out^


def _kind_with(byte: Int, rest: List[UInt8]) -> List[UInt8]:
    """An exclusion's value: the kind byte and then `rest`."""
    var out = List[UInt8]()
    out.append(UInt8(byte))
    out.extend(Span(rest))
    return out^


def _barred() raises -> JobRecord:
    """A job that has failed twice, kept off a host by each kind of
    exclusion."""
    var job = bare_job()
    job.failed_prepares = 2
    _ = job.prepare_bars.insert(_host("host-b"), Exclusion.backoff(_at(8)))
    _ = job.prepare_bars.insert(_host("host-c"), Exclusion.until(_at(9)))
    _ = job.prepare_bars.insert(_host("host-d"), Exclusion.for_life())
    return job^


def _waiting() raises -> AllocationRecord:
    """A whole-host allocation that waits for its agent, with a wall limit of
    its own."""
    var record = allocation(Booked.whole_host())
    record.prepare_deadline = Optional[StoreTime](_at(9))
    record.wall_limit_secs = Optional[UInt64](1800)
    return record^


def _be_u64(value: UInt64) -> List[UInt8]:
    """`value` as eight big-endian bytes."""
    var out = List[UInt8]()
    for i in range(8):
        out.append(UInt8((value >> UInt64(56 - 8 * i)) & 0xFF))
    return out^


def test_a_job_row_round_trips_its_failed_prepares_with_a_later_field_beside_them() raises:
    """The failed-prepare count is a `u32` under tag 45 and the bars a map of
    host to exclusion under tag 46, the record reads back as written, and a
    later build's field beside them is kept when the row is written again.
    Catches a count or a bar written under another tag, in another shape, or
    dropped by a rewrite."""
    var job = _barred()
    var row = _job_row(job)
    _field_is(row, 45, _b(0, 0, 0, 2), "the count is a u32")
    var bars = _fr(
        _t("host-b"),
        _kind_with(0, _seconds(8)),
        _t("host-c"),
        _kind_with(1, _seconds(9)),
        _t("host-d"),
        _b(2),
    )
    _field_is(row, 46, bars, "the bars are a map of host to exclusion")
    _job_reads_as(row, job, "the row")
    var read = decode_job(_with(row, 902, _t("later")))
    assert_equal(read.failed_prepares, job.failed_prepares)
    assert_true(
        read.prepare_bars.keys() == job.prepare_bars.keys(), "the bars' hosts"
    )
    var rewritten = _job_row(read)
    _field_is(rewritten, 902, _t("later"), "the later field")
    _field_is(rewritten, 45, field_of(row, 45).value(), "the count")
    _field_is(rewritten, 46, field_of(row, 46).value(), "the bars")


def test_a_job_at_the_default_writes_neither_field() raises:
    """A job with no failed prepare and no bar writes neither field, so every
    row written before them keeps its bytes. A count without bars and bars
    without a count each write only their own field. Catches a default that is
    written."""
    var row = _job_row(bare_job())
    _field_absent(row, 45, "bare")
    _field_absent(row, 46, "bare")

    var counted = bare_job()
    counted.failed_prepares = 1
    row = _job_row(counted)
    _field_is(row, 45, _b(0, 0, 0, 1), "counted")
    _field_absent(row, 46, "counted")
    _job_reads_as(row, counted, "counted")

    var barred_only = bare_job()
    barred_only.prepare_bars = _barred().prepare_bars.copy()
    row = _job_row(barred_only)
    _field_absent(row, 45, "bars only")
    assert_true(Bool(field_of(row, 46)), "the bars are written")
    _job_reads_as(row, barred_only, "bars only")


def test_a_job_row_from_before_failed_prepares_reads_as_having_none() raises:
    """A row from before failed prepares reads as having none. Catches such a
    row refused, or read as having some."""
    var job = full_job()
    job.failed_prepares = 3
    job.prepare_bars = _barred().prepare_bars.copy()
    var row = _job_row(job)
    var older = _without(row, JOB_WHOLE_FAILED_PREPARES)
    older = _without(older, JOB_WHOLE_PREPARE_BARS)
    var expected = full_job()
    expected.failed_prepares = 0
    expected.prepare_bars = OrderedMap[HostId, Exclusion]()
    _job_reads_as(older, expected, "the older row")


def test_a_failed_prepare_field_that_is_not_valid_is_refused_by_tag() raises:
    """A count of another width, a bar map that does not frame, that names a
    host twice, that holds a host or a kind or a time no writer produces, or
    that holds a kind this build does not know (a later build's) is refused by
    tag. Catches a count or a bar read from a value that is not one."""
    var row = _job_row(full_job())
    _expect(
        _job_err(_with(row, 45, List[UInt8](length=3, fill=0))),
        DecodeError.bad_length(45),
        "a count of three bytes",
    )
    _expect(
        _job_err(_with(row, 45, List[UInt8](length=5, fill=0))),
        DecodeError.bad_length(45),
        "a count of five bytes",
    )
    var bad = DecodeError.bad_value(46)
    var length = DecodeError.bad_length(46)
    var past_a_second = _kind(1, 0, 0, 0, 0, 0, 0, 0, 0, 59, 154, 202, 0)
    var host_b = _t("host-b")
    _expect(_job_err(_with(row, 46, _fr(host_b))), bad, "a host with no kind")
    _expect(
        _job_err(_with(row, 46, _fr(_b(0xFF), _b(2)))),
        DecodeError.not_utf8(46),
        "a host that is not text",
    )
    _expect(
        _job_err(_with(row, 46, _fr(_t("Host B"), _b(2)))), bad, "a bad host id"
    )
    _expect(_job_err(_with(row, 46, _fr(host_b, _b()))), length, "no kind")
    _expect(_job_err(_with(row, 46, _fr(host_b, _b(2, 0)))), length, "for life and a time")
    _expect(_job_err(_with(row, 46, _fr(host_b, _b(1, 0, 0)))), length, "a short time")
    _expect(
        _job_err(_with(row, 46, _fr(host_b, past_a_second))),
        bad,
        "a time past a second",
    )
    _expect(
        _job_err(_with(row, 46, _fr(host_b, _b(9)))),
        DecodeError.newer(),
        "a kind a later build writes",
    )
    _expect(
        _job_err(_with(row, 46, _fr(host_b, _b(2), host_b, _b(2)))),
        bad,
        "a host twice",
    )
    _expect(_job_err(_with(row, 46, _b(0, 0))), bad, "a bad list")


def test_an_allocation_row_round_trips_its_prepare_deadline_and_wall_limit() raises:
    """The deadline is a time under tag 14 and the wall limit a `u64` under
    tag 15, the record reads back as written, a later build's field beside
    them is kept, and an allocation with neither writes neither. Catches a
    deadline or a wall limit written under another tag, dropped by a rewrite,
    or written for an allocation that has none, which would change every row
    written before them."""
    var record = _waiting()
    var row = _alloc_row(record)
    _field_is(row, 14, _seconds(9), "the deadline is a time")
    _field_is(row, 15, _be_u64(1800), "the wall limit is a u64")
    _alloc_reads_as(row, record, "the row")
    var read = decode_allocation(_with(row, 902, _t("later")))
    assert_true(read.prepare_deadline.value() == _at(9), "the deadline")
    assert_equal(read.wall_limit_secs.value(), 1800)
    var rewritten = _alloc_row(read)
    _field_is(rewritten, 902, _t("later"), "the later field")
    _field_is(rewritten, 14, field_of(row, 14).value(), "the deadline")
    _field_is(rewritten, 15, field_of(row, 15).value(), "the wall limit")

    var plain = _alloc_row(allocation(shape()))
    _field_absent(plain, 14, "plain")
    _field_absent(plain, 15, "plain")

    var deadline_only = _waiting()
    deadline_only.wall_limit_secs = Optional[UInt64]()
    row = _alloc_row(deadline_only)
    assert_true(Bool(field_of(row, 14)), "the deadline is written")
    _field_absent(row, 15, "deadline only")
    _alloc_reads_as(row, deadline_only, "deadline only")

    var limit_only = _waiting()
    limit_only.prepare_deadline = Optional[StoreTime]()
    row = _alloc_row(limit_only)
    _field_absent(row, 14, "limit only")
    assert_true(Bool(field_of(row, 15)), "the limit is written")
    _alloc_reads_as(row, limit_only, "limit only")


def test_an_allocation_row_from_before_the_prepare_deadline_reads_as_having_none() raises:
    """A row from before the prepare deadline and the wall limit reads as
    having neither. Catches such a row refused, or read as having them."""
    var row = _alloc_row(_waiting())
    var older = _without(row, ALLOC_WHOLE_PREPARE_DEADLINE)
    older = _without(older, ALLOC_WHOLE_WALL_LIMIT_SECS)
    var expected = _waiting()
    expected.prepare_deadline = Optional[StoreTime]()
    expected.wall_limit_secs = Optional[UInt64]()
    _alloc_reads_as(older, expected, "the older row")


def test_a_prepare_deadline_or_wall_limit_that_is_not_valid_is_refused_by_tag() raises:
    """A deadline or a limit of another width, or nanoseconds that make a whole
    second, is refused by tag. Catches a deadline or a limit read from a value
    of another width, or from nanoseconds that make a whole second."""
    var row = _alloc_row(_waiting())
    var past_a_second = _be_u64(0)
    past_a_second.extend(Span(_b(0x3B, 0x9A, 0xCA, 0x00)))
    _expect(
        _alloc_err(_with(row, 14, List[UInt8](length=11, fill=0))),
        DecodeError.bad_length(14),
        "eleven bytes",
    )
    _expect(
        _alloc_err(_with(row, 14, List[UInt8](length=13, fill=0))),
        DecodeError.bad_length(14),
        "thirteen bytes",
    )
    _expect(
        _alloc_err(_with(row, 14, past_a_second)),
        DecodeError.bad_value(14),
        "a whole second of nanoseconds",
    )
    _expect(
        _alloc_err(_with(row, 15, List[UInt8](length=7, fill=0))),
        DecodeError.bad_length(15),
        "a short limit",
    )


def main() raises:
    test_a_job_row_round_trips_its_failed_prepares_with_a_later_field_beside_them()
    test_a_job_at_the_default_writes_neither_field()
    test_a_job_row_from_before_failed_prepares_reads_as_having_none()
    test_a_failed_prepare_field_that_is_not_valid_is_refused_by_tag()
    test_an_allocation_row_round_trips_its_prepare_deadline_and_wall_limit()
    test_an_allocation_row_from_before_the_prepare_deadline_reads_as_having_none()
    test_a_prepare_deadline_or_wall_limit_that_is_not_valid_is_refused_by_tag()
    print("test_codec_whole_fields: PASS")
