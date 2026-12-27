# =============================================================================
# test_codec_port.mojo: the host ports of an allocation row (tag 13): they
# round-trip beside a later field, a row from before them reads as holding none,
# and a list no writer produces is refused by tag.
#
# The port of crates/js-jobs/src/codec_port_tests.rs.
#
# Differences from the Rust tests: tags are written as numbers, and `field_of`
# and `set_field` are private helpers of this file on `Fields` and `Writer`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import Carried, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import allocation, full_job, shape
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record_rows import AllocationRecord, JobRecord

# The newest format a job row may hold (the format of a job with no image).
comptime _NEWEST_JOB: UInt8 = 2
# A format byte no build of this one writes: what a later build's row holds.
comptime _LATER_FORMAT: UInt8 = 3


def _b(*values: Int) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    """The UTF-8 bytes of `value`."""
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """`a` followed by `b`."""
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _framed(items: List[List[UInt8]]) -> List[UInt8]:
    """A list value framed here, apart from the codec's own `list_value`: each
    item behind its length as 4 bytes."""
    var out = List[UInt8]()
    for i in range(len(items)):
        out.extend(Span(be_u32(UInt32(len(items[i])))))
        out.extend(Span(items[i]))
    return out^


def _f1(a: List[UInt8]) -> List[UInt8]:
    """A list value of one item."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    return _framed(items)


def _f2(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """A list value of two items."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    return _framed(items)


def _f3(a: List[UInt8], b: List[UInt8], c: List[UInt8]) -> List[UInt8]:
    """A list value of three items."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    items.append(c.copy())
    return _framed(items)


def _f4(
    a: List[UInt8], b: List[UInt8], c: List[UInt8], d: List[UInt8]
) -> List[UInt8]:
    """A list value of four items."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    items.append(c.copy())
    items.append(d.copy())
    return _framed(items)


def _seconds(secs: UInt64) -> List[UInt8]:
    """A time of whole seconds as a row holds it."""
    return _cat(be_u64(secs), be_u32(0))


@fieldwise_init
struct _Fld(Copyable, Movable):
    """One field of a literal row."""

    var tag: Int
    var value: List[UInt8]


def _literal_row(fields: List[_Fld]) -> List[UInt8]:
    """A row of format 1 holding `fields` in the order given."""
    var out = List[UInt8]()
    out.append(1)
    for i in range(len(fields)):
        out.extend(Span(be_u16(UInt16(fields[i].tag))))
        out.extend(Span(be_u32(UInt32(len(fields[i].value)))))
        out.extend(Span(fields[i].value))
    return out^


def _write(fields: Fields) raises -> List[UInt8]:
    """The row of `fields`, in tag order, in the format they were read in."""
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
    """Whether `found` holds exactly the bytes `expected`."""
    if not found:
        return False
    return found.value() == expected


def _job_row(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`."""
    return encode_job(job)


def _allocation_row(allocation: AllocationRecord) raises -> List[UInt8]:
    """The row of `allocation`."""
    return encode_allocation(allocation)


def _job_error(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a job, or nothing when it is one."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _allocation_error(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not an allocation, or nothing when it is one."""
    try:
        _ = decode_allocation(row)
    except e:
        return e^
    return None


def _expect(
    why: Optional[DecodeError], expected: DecodeError, what: String
) raises:
    """Raises unless `why` is the error `expected`."""
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a record")
    if why.value() != expected:
        raise Error(
            what + ": expected " + String(expected) + ", got " + String(why.value())
        )


def _ports(*ports: Int) -> List[UInt16]:
    """The host ports `ports`."""
    var out = List[UInt16]()
    for i in range(len(ports)):
        out.append(UInt16(ports[i]))
    return out^


def test_a_ported_allocation_row_round_trips_with_a_later_field_beside_it() raises:
    """An allocation that holds host ports reads back as written, writes no
    field 13 when it holds none, and keeps both its ports and a later build's
    field when its row is read and written again. Catches host ports dropped or
    reordered by a rewrite, or written for an allocation that holds none, which
    would change every row written before ports were booked."""
    var ported = allocation(shape())
    ported.host_ports = _ports(1, 80, 8080, 65535)
    var row = _allocation_row(ported)
    assert_true(decode_allocation(row) == ported, "the ports read back")
    assert_true(
        not _field_of(_allocation_row(allocation(shape())), 13),
        "an allocation that holds none writes no field 13",
    )
    var read = decode_allocation(_with(row, 902, _text("later")))
    assert_true(read.host_ports == ported.host_ports, "the ports beside a later field")
    var rewritten = _allocation_row(read)
    assert_true(
        _is(_field_of(rewritten, 902), _text("later")),
        "the later field is written back",
    )
    var before = _field_of(row, 13)
    assert_true(Bool(before), "the row holds field 13")
    assert_true(_is(_field_of(rewritten, 13), before.value()), "the ports are written as they were")


def test_an_allocation_row_from_before_host_ports_reads_as_holding_none() raises:
    """A row without field 13 reads as an allocation that holds no ports.
    Catches a row from before host ports that is refused, or read as holding
    some, when it should read as holding none."""
    var ported = allocation(shape())
    ported.host_ports = _ports(80)
    var row = _allocation_row(ported)
    assert_true(
        decode_allocation(_without(row, 13)) == allocation(shape()),
        "a row without field 13 holds no ports",
    )


def _port_error(row: List[UInt8], value: List[UInt8], why: DecodeError) raises:
    """Raises unless the allocation row with field 13 set to `value` is refused
    as `why`."""
    _expect(
        _allocation_error(_with(row, 13, value)), why, String(len(value)) + " bytes"
    )


def test_a_host_port_list_that_is_not_valid_is_refused_by_tag() raises:
    """A list of host ports that is not a whole number of ports, or is not
    strictly ascending with no zero, is refused by tag. Catches host ports that
    are read from a value that is not a whole number of ports, or that is not
    strictly ascending with no zero, which no writer produces."""
    var row = _allocation_row(allocation(shape()))
    _port_error(row, _b(0, 80, 0), DecodeError.bad_length(13))
    _port_error(row, _b(0, 0), DecodeError.bad_value(13))
    _port_error(row, _b(0, 80, 0, 0), DecodeError.bad_value(13))
    _port_error(row, _b(0x1F, 0x90, 0, 80), DecodeError.bad_value(13))
    _port_error(row, _b(0, 80, 0, 80), DecodeError.bad_value(13))


def main() raises:
    test_a_ported_allocation_row_round_trips_with_a_later_field_beside_it()
    test_an_allocation_row_from_before_host_ports_reads_as_holding_none()
    test_a_host_port_list_that_is_not_valid_is_refused_by_tag()
    print("test_codec_port: PASS")
