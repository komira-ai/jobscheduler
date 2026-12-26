# =============================================================================
# test_codec_core_errors.mojo: every way a job or an allocation row can fail to
# parse, and the texts of the errors.
#
# The port of the second half of crates/js-jobs/src/codec_tests.rs
# (`a_row_whose_framing_is_broken_says_how`,
# `a_row_without_a_required_field_is_refused`,
# `a_value_that_is_not_valid_for_its_field_is_refused_by_tag`,
# `a_decode_error_says_what_and_which_field`). The first half is in
# test_codec_core_records.mojo.
#
# Differences from the Rust tests:
# - Tags are written as numbers (the tags of crates/js-jobs/src/codec.rs and of
#   its field modules), not through the tag constants.
# - The table of bad values is a run of calls of one helper, each naming the tag,
#   the value and the error, in the order of the Rust table.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import Carried, FORMAT, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import allocation, full_job, shape
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.error import JobStoreError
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


def _zeros(count: Int) -> List[UInt8]:
    """`count` zero bytes."""
    var out = List[UInt8]()
    for _ in range(count):
        out.append(0)
    return out^


def _bad(
    job: List[UInt8], tag: Int, value: List[UInt8], why: DecodeError
) raises:
    """Raises unless the job row with field `tag` set to `value` is refused as
    `why`."""
    _expect(_job_error(_with(job, tag, value)), why, "tag " + String(tag))


def test_a_row_whose_framing_is_broken_says_how() raises:
    """A row too short for its format byte, tag, length or value, a format byte
    of 0, and a tag written twice are each refused, as a job and as an
    allocation, with the error that names them. Catches a framing error read as
    a record (or as a panic): a row too short for its format byte, tag, length
    or value, a format byte of 0, and a tag written twice."""
    var rows = List[List[UInt8]]()
    var whys = List[DecodeError]()
    rows.append(List[UInt8]())
    whys.append(DecodeError.empty())
    rows.append(_b(0))
    whys.append(DecodeError.bad_format())
    rows.append(_b(Int(FORMAT), 0))
    whys.append(DecodeError.truncated())
    rows.append(_b(Int(FORMAT), 0, 1, 0, 0))
    whys.append(DecodeError.truncated())
    rows.append(_b(Int(FORMAT), 0, 1, 0, 0, 0, 5, 97))
    whys.append(DecodeError.truncated())
    rows.append(_b(Int(FORMAT), 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0))
    whys.append(DecodeError.duplicate_tag(1))
    for i in range(len(rows)):
        _expect(_job_error(rows[i]), whys[i], "a job, row " + String(i))
        _expect(_allocation_error(rows[i]), whys[i], "an allocation, row " + String(i))


def test_a_row_without_a_required_field_is_refused() raises:
    """A job row without its id, image, wall limit, state, submit time or the
    result's queue and end times, and an allocation row without its job, id,
    host, step or creation time, is refused as missing that field. Catches a
    required field whose absence is read as a default (a job with no id, image,
    wall limit, state or submit time; an allocation with no job, id, host, step
    or creation time)."""
    var job = _job_row(full_job())
    for tag in [1, 2, 16, 22, 23, 36, 39]:
        _expect(
            _job_error(_without(job, tag)),
            DecodeError.missing(UInt16(tag)),
            "job tag " + String(tag),
        )
    var row = _allocation_row(allocation(shape()))
    for tag in [1, 2, 3, 9, 10]:
        _expect(
            _allocation_error(_without(row, tag)),
            DecodeError.missing(UInt16(tag)),
            "allocation tag " + String(tag),
        )


def test_a_value_that_is_not_valid_for_its_field_is_refused_by_tag() raises:
    """Each field whose value has the wrong width, is not UTF-8 or is not one
    the field allows is refused with the error and the tag that name it.
    Catches a value of the wrong width, text that is not UTF-8, or a value its
    field does not allow, read as something rather than refused by tag."""
    var job = _job_row(full_job())
    var not_utf8 = _b(0xFF)
    var billion = be_u32(1_000_000_000)
    # Wrong widths.
    _bad(job, 16, _zeros(7), DecodeError.bad_length(16))
    _bad(job, 21, _zeros(3), DecodeError.bad_length(21))
    _bad(job, 22, _zeros(2), DecodeError.bad_length(22))
    _bad(job, 18, _zeros(3), DecodeError.bad_length(18))
    # Text that is not UTF-8.
    _bad(job, 1, not_utf8, DecodeError.not_utf8(1))
    _bad(job, 3, _f1(not_utf8), DecodeError.not_utf8(3))
    _bad(job, 5, _f2(_text("K"), not_utf8), DecodeError.not_utf8(5))
    _bad(job, 5, _f2(not_utf8, _text("V")), DecodeError.not_utf8(5))
    _bad(job, 19, _f2(not_utf8, _text("x")), DecodeError.not_utf8(19))
    # Values the field does not allow.
    _bad(job, 28, _b(2), DecodeError.bad_value(28))
    _bad(job, 3, _b(0, 0, 0, 5, 97), DecodeError.bad_value(3))
    _bad(job, 3, _b(0, 0), DecodeError.bad_value(3))
    _bad(job, 5, _f1(_text("K")), DecodeError.bad_value(5))
    _bad(job, 1, _text("a b"), DecodeError.bad_value(1))
    _bad(job, 27, _text("Host A"), DecodeError.bad_value(27))
    _bad(job, 42, _text("a b"), DecodeError.bad_value(42))
    _bad(job, 42, not_utf8, DecodeError.not_utf8(42))
    _bad(job, 2, _text("app:latest"), DecodeError.bad_value(2))
    _bad(job, 6, _b(1), DecodeError.bad_value(6))
    _bad(
        job,
        5,
        _f4(_text("K"), _text("V"), _text("K"), _text("W")),
        DecodeError.bad_value(5),
    )
    _bad(
        job,
        19,
        _f4(_text("f"), _text("1"), _text("f"), _text("2")),
        DecodeError.bad_value(19),
    )
    _bad(job, 23, _zeros(8), DecodeError.bad_length(23))
    _bad(
        job,
        20,
        _f2(_text("team"), _text("NOT LOWER")),
        DecodeError.bad_value(20),
    )
    _bad(
        job,
        20,
        _f2(_text("jobscheduler.dev/run"), _text("NOT LOWER")),
        DecodeError.bad_value(20),
    )
    # The fields of the result.
    _bad(job, 31, _zeros(2), DecodeError.bad_length(31))
    _bad(job, 32, _zeros(5), DecodeError.bad_length(32))
    _bad(job, 33, not_utf8, DecodeError.not_utf8(33))
    _bad(job, 34, not_utf8, DecodeError.not_utf8(34))
    _bad(job, 35, _b(2), DecodeError.bad_value(35))
    _bad(job, 36, _zeros(11), DecodeError.bad_length(36))
    _bad(job, 37, _zeros(13), DecodeError.bad_length(37))
    _bad(job, 38, _zeros(4), DecodeError.bad_length(38))
    _bad(job, 39, _zeros(13), DecodeError.bad_length(39))
    _bad(job, 40, _zeros(11), DecodeError.bad_length(40))
    _bad(job, 40, _zeros(19), DecodeError.bad_length(40))
    _bad(
        job,
        40,
        _cat(_cat(_seconds(0), be_u64(4096)), _b(0)),
        DecodeError.bad_length(40),
    )
    _bad(
        job,
        40,
        _cat(_cat(be_u64(0), billion), be_u64(0)),
        DecodeError.bad_value(40),
    )
    # The CPU throttle, the CPU pressure, the CPU peak and the swap peak.
    _bad(job, 60, _zeros(15), DecodeError.bad_length(60))
    _bad(job, 60, _zeros(17), DecodeError.bad_length(60))
    _bad(job, 61, _zeros(11), DecodeError.bad_length(61))
    _bad(job, 61, _zeros(13), DecodeError.bad_length(61))
    _bad(job, 61, _cat(be_u64(0), billion), DecodeError.bad_value(61))
    _bad(job, 62, _zeros(15), DecodeError.bad_length(62))
    _bad(job, 62, _zeros(17), DecodeError.bad_length(62))
    _bad(job, 74, _zeros(7), DecodeError.bad_length(74))
    _bad(job, 74, _zeros(9), DecodeError.bad_length(74))
    _bad(job, 43, _zeros(31), DecodeError.bad_length(43))
    _bad(job, 43, _zeros(33), DecodeError.bad_length(43))
    # Accelerators of no class.
    _expect(
        _job_error(_without(job, 10)),
        DecodeError.bad_value(9),
        "accelerators of no class",
    )
    var row = _allocation_row(allocation(shape()))
    _expect(
        _allocation_error(_with(row, 2, _zeros(15))),
        DecodeError.bad_length(2),
        "an allocation id of 15 bytes",
    )
    _expect(
        _allocation_error(_with(row, 4, _b(1))),
        DecodeError.bad_value(4),
        "a whole-host marker with a value",
    )


def test_a_decode_error_says_what_and_which_field() raises:
    """Each error says what is wrong and in which field, and a job store error
    says which row could not be read, or that a later build wrote it. Catches
    an error text that does not say what is wrong and where."""
    assert_equal(String(DecodeError.empty()), "the row is empty")
    assert_equal(String(DecodeError.bad_format()), "the row's format byte is 0")
    assert_equal(
        String(DecodeError.newer()), "the row was written by a later build"
    )
    assert_equal(String(DecodeError.truncated()), "the row ends inside a field")
    assert_equal(
        String(DecodeError.wrong_key()),
        "the row names another job than its key",
    )
    assert_equal(String(DecodeError.duplicate_tag(7)), "field 7 appears twice")
    assert_equal(String(DecodeError.missing(7)), "field 7 is missing")
    assert_equal(
        String(DecodeError.bad_length(7)), "field 7 has the wrong length"
    )
    assert_equal(String(DecodeError.not_utf8(7)), "field 7 is not UTF-8")
    assert_equal(
        String(DecodeError.bad_value(7)),
        "field 7 holds a value that is not valid",
    )
    assert_equal(
        String(JobStoreError.row(String("job/x"), DecodeError.truncated())),
        "the row job/x cannot be read: the row ends inside a field",
    )
    assert_equal(
        String(JobStoreError.row(String("job/x"), DecodeError.newer())),
        "the row job/x was written by a later build",
    )


def main() raises:
    test_a_row_whose_framing_is_broken_says_how()
    test_a_row_without_a_required_field_is_refused()
    test_a_value_that_is_not_valid_for_its_field_is_refused_by_tag()
    test_a_decode_error_says_what_and_which_field()
    print("test_codec_core_errors: PASS")
