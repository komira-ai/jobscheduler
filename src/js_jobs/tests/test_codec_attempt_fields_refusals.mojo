# =============================================================================
# test_codec_attempt_fields_refusals.mojo: every way the attempt fields can fail
# to parse: a bad policy value, a bad job attempt field, a bad history entry, an
# entry missing a required field or holding a bad value, a bad attempt row, and
# a history over its bound.
#
# The port of the last seven tests of
# crates/js-jobs/src/codec/attempt_fields_tests.rs; the round trips and the
# bytes are in test_codec_attempt_fields.mojo.
#
# Differences from the Rust code: the helpers that read, set and remove a row's
# fields are written here on `Fields` and `Writer`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_jobs.codec.attempt_fields import decode_attempt_row
from js_jobs.codec.core import Carried, Fields, Writer, be_u16, be_u32, list_value
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, bare_job
from js_jobs.codec.job_row import decode_job, encode_job


def _b(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _be64(value: UInt64) -> List[UInt8]:
    var out = List[UInt8]()
    var i = 7
    while i >= 0:
        out.append(UInt8((value >> UInt64(i * 8)) & 0xFF))
        i -= 1
    return out^


def _tm(secs: Int, nanos: Int) -> List[UInt8]:
    """A time of `secs` seconds and `nanos` nanoseconds as its twelve bytes,
    written out here from the format's description, not by the encoder."""
    return _cat(_be64(UInt64(secs)), be_u32(UInt32(nanos)))


def _st(secs: Int, nanos: Int) -> StoreTime:
    """The instant `_tm` writes."""
    return StoreTime(UInt64(secs) * 1_000_000_000 + UInt64(nanos))


def _fld(tag: Int, value: List[UInt8]) -> List[UInt8]:
    """One field of a row: tag, length and value."""
    return _cat(_cat(be_u16(UInt16(tag)), be_u32(UInt32(len(value)))), value)


def _row_of(fields: List[List[UInt8]]) -> List[UInt8]:
    """A row of format 1 holding `fields`."""
    var out = _b(1)
    for i in range(len(fields)):
        out.extend(Span(fields[i]))
    return out^


def _items(items: List[List[UInt8]]) -> List[UInt8]:
    return list_value(items)


def _one(a: List[UInt8]) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    out.append(a.copy())
    return out^


def _two(a: List[UInt8], b: List[UInt8]) -> List[List[UInt8]]:
    var out = _one(a)
    out.append(b.copy())
    return out^


def _three(a: List[UInt8], b: List[UInt8], c: List[UInt8]) -> List[UInt8]:
    """The three-item value of a policy, as the module documents it."""
    var out = _two(a, b)
    out.append(c.copy())
    return list_value(out)


def _field_of(row: List[UInt8], tag: UInt16) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, 3)
        return fields.take_raw(tag)
    except:
        return None


def _set_field(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, 3)
    fields.insert_raw(tag, value.copy())
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _without(fields: List[List[UInt8]], tag: Int) -> List[List[UInt8]]:
    """`fields` without the field `tag`."""
    var out = List[List[UInt8]]()
    var want = be_u16(UInt16(tag))
    for i in range(len(fields)):
        if fields[i][0] != want[0] or fields[i][1] != want[1]:
            out.append(fields[i].copy())
    return out^


def _with(fields: List[List[UInt8]], tag: Int, value: List[UInt8]) -> List[List[UInt8]]:
    """`fields` with `value` in place of the field of the same tag, or added."""
    var out = _without(fields, tag)
    out.append(_fld(tag, value))
    return out^


def _entry_fields(number: Int) -> List[List[UInt8]]:
    """The fields of an entry numbered `number` that every entry holds, on
    host-a, ended as a success."""
    var out = List[List[UInt8]]()
    out.append(_fld(1, be_u32(UInt32(number))))
    out.append(_fld(2, _text("host-a")))
    out.append(_fld(3, _b(0)))
    out.append(_fld(4, _tm(1, 0)))
    out.append(_fld(5, _tm(2, 0)))
    out.append(_fld(7, _tm(3, 0)))
    return out^


def _job_row_with_entry(entry: List[UInt8]) raises -> List[UInt8]:
    """A bare job's row with its history field set to the one entry `entry`."""
    var row = encode_job(bare_job())
    return _set_field(row, 70, _items(_one(entry)))


def _entry_error(fields: List[List[UInt8]]) raises -> Optional[DecodeError]:
    var row = _job_row_with_entry(_row_of(fields))
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None



def _filled(value: Int, count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=UInt8(value))


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)



def _job_error(tag: Int, value: List[UInt8]) raises -> Optional[DecodeError]:
    """The error of reading a bare job's row with field `tag` set to `value`."""
    var row = _set_field(encode_job(bare_job()), UInt16(tag), value)
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _entry_row_error(entry: List[UInt8]) raises -> Optional[DecodeError]:
    """The error of reading a job row whose history holds the one entry."""
    var row = _job_row_with_entry(entry)
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _attempt_row_error(fields: List[List[UInt8]]) -> Optional[DecodeError]:
    """The error of reading an attempt row made of `fields`."""
    try:
        _ = decode_attempt_row(_row_of(fields))
    except e:
        return e^
    return None


def _good_attempt_row() -> List[List[UInt8]]:
    """The fields of a good attempt row."""
    var out = List[List[UInt8]]()
    out.append(_fld(1, _text("job-1")))
    out.append(_fld(2, _b(0, 0, 0, 2)))
    out.append(_fld(3, _text("host-a")))
    out.append(_fld(4, _tm(5, 6)))
    out.append(_fld(5, _tm(7, 8)))
    return out^


def _zeros(count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=0)


def test_a_bad_policy_value_is_refused() raises:
    """A policy whose value is not three items, or whose items are not a count
    and two times, is a bad value or a bad length of tag 67. Catches a policy
    read leniently (two items, four items, a short count, a wait of another
    width or with nanoseconds past a second), which would give a job another
    policy than the one it was submitted with."""
    var count = _b(0, 0, 0, 3)
    var empty = List[UInt8]()
    _expect(
        _job_error(67, _items(_two(count, empty))), DecodeError.bad_value(67), "2"
    )
    var four = _two(count, empty)
    four.append(empty.copy())
    four.append(empty.copy())
    _expect(_job_error(67, _items(four)), DecodeError.bad_value(67), "4")
    _expect(_job_error(67, _b(0, 0, 0, 9, 1)), DecodeError.bad_value(67), "cut")
    _expect(
        _job_error(67, _three(_b(0, 0, 3), empty, empty)),
        DecodeError.bad_length(67),
        "count",
    )
    _expect(
        _job_error(67, _three(count, _filled(1, 11), empty)),
        DecodeError.bad_length(67),
        "initial",
    )
    _expect(
        _job_error(67, _three(count, empty, _filled(1, 13))),
        DecodeError.bad_length(67),
        "longest",
    )
    var nanos = _tm(1, 1_000_000_000)
    _expect(
        _job_error(67, _three(count, nanos, empty)),
        DecodeError.bad_value(67),
        "nanos",
    )
    _expect(
        _job_error(67, _three(count, empty, nanos)),
        DecodeError.bad_value(67),
        "longest nanos",
    )


def test_a_bad_job_attempt_field_is_refused() raises:
    """A job's attempt fields that are the wrong width, zero where a number
    starts at 1, a time with nanoseconds past a second, or hosts that repeat or
    are not host ids are refused with the tag named. Catches a number 0 that
    makes the next placement count attempt 1 again, a repeated host that
    silently shrinks the set, and a width read as another."""
    _expect(_job_error(69, _zeros(4)), DecodeError.bad_value(69), "tag 69 zero")
    _expect(_job_error(69, _b(0, 0, 1)), DecodeError.bad_length(69), "tag 69 width")
    _expect(_job_error(71, _zeros(11)), DecodeError.bad_length(71), "tag 71 width")
    _expect(
        _job_error(71, _tm(0, 1_000_000_000)), DecodeError.bad_value(71), "tag 71 nanos"
    )
    _expect(_job_error(72, _zeros(8)), DecodeError.bad_length(72), "tag 72 width")
    var twice = _two(_text("host-a"), _text("host-b"))
    twice.append(_text("host-a"))
    _expect(_job_error(73, _items(twice)), DecodeError.bad_value(73), "a host twice")
    _expect(
        _job_error(73, _items(_one(_text("host a")))),
        DecodeError.bad_value(73),
        "not a host id",
    )
    _expect(
        _job_error(73, _items(_one(_b(0xFF)))), DecodeError.not_utf8(73), "not UTF-8"
    )
    _expect(
        _job_error(73, _b(0, 0, 0, 9, 1)), DecodeError.bad_value(73), "tag 73 cut"
    )
    _expect(
        _job_error(70, _b(0, 0, 0, 9, 1)), DecodeError.bad_value(70), "tag 70 cut"
    )


def test_a_bad_history_entry_is_refused() raises:
    """An entry of the history that is empty, cut, of format 0 or of a later
    format is an error that says so. Catches a history entry read without its
    format byte checked, which would read a later build's layout as this
    one's."""
    _expect(_entry_row_error(List[UInt8]()), DecodeError.empty(), "empty")
    _expect(_entry_row_error(_b(1, 0)), DecodeError.truncated(), "cut")
    var row = _row_of(_entry_fields(1))
    var format_0 = row.copy()
    format_0[0] = 0
    _expect(_entry_row_error(format_0), DecodeError.bad_format(), "format 0")
    var later = row.copy()
    later[0] = 2
    _expect(_entry_row_error(later), DecodeError.newer(), "format 2")
    later[0] = LATER_FORMAT
    _expect(_entry_row_error(later), DecodeError.newer(), "later format")


def test_an_entry_missing_a_required_field_names_it() raises:
    """An entry missing any of its required fields names it. Catches an entry
    that reads without its number, host, outcome or times, and so invents
    them."""
    var tags = _b(1, 2, 3, 4, 5, 7)
    for i in range(len(tags)):
        var tag = Int(tags[i])
        _expect(
            _entry_error(_without(_entry_fields(1), tag)),
            DecodeError.missing(UInt16(tag)),
            "tag " + String(tag),
        )


def _check_entry_value(tag: Int, value: List[UInt8], error: DecodeError) raises:
    var fields = _with(_entry_fields(1), tag, value)
    _expect(_entry_error(fields), error, "tag " + String(tag))


def test_a_bad_entry_value_is_refused() raises:
    """An entry's values that are zero for a number, an outcome, start failure or
    reason this build does not know, a state that is not a start failure, a bad
    host or byte or width are refused: a later build's value as newer, the
    others as bad. Catches a later build's outcome read as a known one, and a
    start failure naming a state that is no failure to start."""
    _check_entry_value(1, _zeros(4), DecodeError.bad_value(1))
    _check_entry_value(2, _text("host a"), DecodeError.bad_value(2))
    _check_entry_value(3, _b(5), DecodeError.newer())
    _check_entry_value(3, _b(0, 0), DecodeError.bad_length(3))
    _check_entry_value(8, _zeros(3), DecodeError.bad_length(8))
    _check_entry_value(9, _b(6), DecodeError.newer())
    _check_entry_value(10, _b(4), DecodeError.bad_value(10))
    _check_entry_value(10, _b(0), DecodeError.bad_value(10))
    _check_entry_value(10, _b(13), DecodeError.newer())
    _check_entry_value(11, _b(0xFF), DecodeError.not_utf8(11))
    _check_entry_value(12, _b(2), DecodeError.bad_value(12))
    _check_entry_value(13, _zeros(7), DecodeError.bad_length(13))
    _check_entry_value(14, _zeros(9), DecodeError.bad_length(14))
    _check_entry_value(15, _zeros(10), DecodeError.bad_length(15))
    _check_entry_value(15, _zeros(14), DecodeError.bad_length(15))
    _check_entry_value(15, _cat(_b(0, 3), _zeros(9)), DecodeError.bad_value(15))


def test_a_bad_attempt_row_is_refused() raises:
    """A row of an attempt missing any of its fields names it, and one with a bad
    job id, a number of 0, a later format or format 0 is refused. Catches an
    attempt row read without its job and number checked, which would show one
    job's host as another's."""
    for tag in range(1, 6):
        _expect(
            _attempt_row_error(_without(_good_attempt_row(), tag)),
            DecodeError.missing(UInt16(tag)),
            "missing " + String(tag),
        )
    _expect(
        _attempt_row_error(_with(_good_attempt_row(), 1, _text("job 1"))),
        DecodeError.bad_value(1),
        "job",
    )
    _expect(
        _attempt_row_error(_with(_good_attempt_row(), 2, _zeros(4))),
        DecodeError.bad_value(2),
        "number",
    )
    _expect(
        _attempt_row_error(_with(_good_attempt_row(), 3, _text("host a"))),
        DecodeError.bad_value(3),
        "host",
    )
    var row = _row_of(_good_attempt_row())
    row[0] = 2
    _expect(_decode_row_error(row), DecodeError.newer(), "newer")
    row[0] = 0
    _expect(_decode_row_error(row), DecodeError.bad_format(), "format 0")
    _expect(_decode_row_error(List[UInt8]()), DecodeError.empty(), "empty")


def _decode_row_error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_attempt_row(row)
    except e:
        return e^
    return None


def test_a_history_over_its_bound_is_bounded_and_counted() raises:
    """A row that holds 257 ended attempts and 2 counted as dropped reads as the
    newest 256 and 3 dropped, and one whose count is the most a `u32` holds stays
    there. Catches a history read without its bound, which a later or hostile
    row would grow without limit, and a dropped count that wraps."""
    var entries = List[List[UInt8]]()
    for n in range(1, 258):
        entries.append(_row_of(_entry_fields(n)))
    var row = encode_job(bare_job())
    row = _set_field(row, 70, _items(entries))
    row = _set_field(row, 72, _b(0, 0, 0, 2))
    var job = decode_job(row)
    var history = job.attempt.history()
    assert_equal(len(history), 256, "kept")
    assert_equal(history[0].number, UInt32(2), "oldest")
    assert_equal(history[255].number, UInt32(257), "newest")
    assert_equal(job.attempt.dropped(), UInt32(3), "dropped")
    row = _set_field(row, 72, _b(0xFF, 0xFF, 0xFF, 0xFF))
    var saturated = decode_job(row)
    assert_equal(saturated.attempt.dropped(), UInt32.MAX, "saturated")


def main() raises:
    test_a_bad_policy_value_is_refused()
    test_a_bad_job_attempt_field_is_refused()
    test_a_bad_history_entry_is_refused()
    test_an_entry_missing_a_required_field_names_it()
    test_a_bad_entry_value_is_refused()
    test_a_bad_attempt_row_is_refused()
    test_a_history_over_its_bound_is_bounded_and_counted()
    print("test_codec_attempt_fields_refusals: PASS")
