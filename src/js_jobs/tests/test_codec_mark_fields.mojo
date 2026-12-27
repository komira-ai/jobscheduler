# =============================================================================
# test_codec_mark_fields.mojo: the mark row: round trips with every field set
# and with none of the optional ones, the layout byte for byte, the fields a
# later build adds, and every way a mark row can fail to parse.
#
# Port of crates/js-jobs/src/codec/mark_fields_tests.rs.
#
# Differences from the Rust code: the cases of malformed exclusions are one call
# of `_check_exclusions` each; the error of a row is read through
# `_mark_error`.
# =============================================================================

from std.testing import assert_true

from js_state import StoreTime
from js_types import HostId, JobId
from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import Carried, FORMAT, list_value, time_bytes
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import (
    LATER_FORMAT,
    at,
    field_of,
    rearranged,
    set_field,
    without_field,
)
from js_jobs.codec.mark_fields import (
    MARK_DEADLINE,
    MARK_EXCLUSIONS,
    MARK_HELLO_BY,
    MARK_HOST,
    MARK_JOB,
    MARK_MADE,
    MARK_TAIL_END,
    decode_mark,
    encode_mark,
)
from js_jobs.record_rows import MarkRecord
from js_jobs.states import Exclusion


def _t(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _b(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _host(text: String) raises -> HostId:
    """The host id `text`."""
    try:
        return HostId.new(text)
    except:
        raise Error("a host")


def _job(text: String) raises -> JobId:
    """The job id `text`."""
    try:
        return JobId.parse(text)
    except:
        raise Error("an id")


def _full_mark() raises -> MarkRecord:
    """A mark with every field set, and an exclusion of each kind."""
    var mark = MarkRecord.new(_job("mark-1"), _host("host-a"), at(10), at(20))
    mark.tail_end = Optional[StoreTime](at(30))
    mark.hello_by = Optional[StoreTime](at(60))
    var exclusions = OrderedMap[HostId, Exclusion]()
    _ = exclusions.insert(_host("host-x"), Exclusion.backoff(at(40)))
    _ = exclusions.insert(_host("host-y"), Exclusion.until(at(50)))
    _ = exclusions.insert(_host("host-z"), Exclusion.for_life())
    mark.exclusions = exclusions^
    return mark^


def _bare_mark() raises -> MarkRecord:
    """A mark with nothing optional set."""
    return MarkRecord.new(_job("mark-2"), _host("host-b"), at(1), at(2))


def _mark_row(mark: MarkRecord) raises -> List[UInt8]:
    """The row of `mark`."""
    return encode_mark(mark)


def _seconds(secs: UInt64) -> List[UInt8]:
    """A time of whole seconds as a row holds it."""
    return time_bytes(at(secs))


def _kind(byte: Int, rest: List[UInt8]) -> List[UInt8]:
    """An exclusion's value: the kind byte and then `rest`."""
    var out = List[UInt8]()
    out.append(UInt8(byte))
    out.extend(rest.copy())
    return out^


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var out = set_field(row, tag, value)
    if not out:
        raise Error("the row parses")
    return out.take()


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var out = without_field(row, tag)
    if not out:
        raise Error("the row parses")
    return out.take()


def _same(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    """Whether `found` holds exactly the bytes `expected`."""
    if not found:
        return False
    return found.value() == expected


def _mark_error(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a mark, or nothing when it is one."""
    try:
        _ = decode_mark(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    """Raises unless `why` is the error `expected`."""
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a mark")
    if why.value() != expected:
        raise Error(
            what + ": expected " + String(expected) + ", got " + String(why.value())
        )


def _check_exclusions(
    row: List[UInt8], items: List[List[UInt8]], expected: DecodeError, what: String
) raises:
    """Raises unless the mark row with the exclusions value `items` is refused
    with `expected`."""
    _expect(
        _mark_error(_with(row, MARK_EXCLUSIONS, list_value(items))),
        expected,
        what,
    )


def _pair(host: List[UInt8], value: List[UInt8]) -> List[List[UInt8]]:
    """The items of an exclusions map of one entry."""
    var items = List[List[UInt8]]()
    items.append(host.copy())
    items.append(value.copy())
    return items^


def test_a_mark_reads_back_as_written() raises:
    """A full mark and a bare one read back as written. Catches a field written
    and not read back (or read into another), an exclusion read as another kind
    or with another end, and `made`, the tail end or the hello wait dropped."""
    var full = _full_mark()
    assert_true(decode_mark(_mark_row(full)) == full, "a full mark reads back")
    var bare = _bare_mark()
    assert_true(decode_mark(_mark_row(bare)) == bare, "a bare mark reads back")


def test_the_mark_layout_is_pinned() raises:
    """Each field is pinned by tag and value, the optional tail end and hello
    wait are absent when unset (so a mark that never waited is the row an
    earlier build wrote), and the exclusions are written empty when there are
    none. Catches a change of the bytes an earlier build reads."""
    var row = _mark_row(_full_mark())
    assert_true(row[0] == FORMAT, "the format byte")
    assert_true(_same(field_of(row, MARK_JOB), _t("mark-1")), "the job")
    assert_true(_same(field_of(row, MARK_HOST), _t("host-a")), "the host")
    assert_true(_same(field_of(row, MARK_MADE), _seconds(10)), "made")
    assert_true(_same(field_of(row, MARK_DEADLINE), _seconds(20)), "the deadline")
    assert_true(_same(field_of(row, MARK_TAIL_END), _seconds(30)), "the tail end")
    assert_true(MARK_HELLO_BY == 7, "the hello wait is tag 7")
    assert_true(_same(field_of(row, MARK_HELLO_BY), _seconds(60)), "the hello wait")
    var items = List[List[UInt8]]()
    items.append(_t("host-x"))
    items.append(_kind(0, _seconds(40)))
    items.append(_t("host-y"))
    items.append(_kind(1, _seconds(50)))
    items.append(_t("host-z"))
    items.append(_b(2))
    assert_true(
        _same(field_of(row, MARK_EXCLUSIONS), list_value(items)),
        "the exclusions are a map of host to kind and time",
    )
    var bare = _mark_row(_bare_mark())
    assert_true(not field_of(bare, MARK_TAIL_END), "no tail end")
    assert_true(not field_of(bare, MARK_HELLO_BY), "no hello wait")
    assert_true(_same(field_of(bare, MARK_EXCLUSIONS), List[UInt8]()), "no exclusions, empty")


def test_a_mark_row_is_additive() raises:
    """A later build's field is carried and written back, and a row an earlier
    build wrote without the optional fields (the hello wait among them), in
    another field order, reads as the defaults. Catches a later build's field
    dropped on a rewrite."""
    var row = _with(_mark_row(_full_mark()), 77, _b(1, 2, 3))
    var read = decode_mark(row)
    var expected = Carried()
    expected.insert(77, _b(1, 2, 3))
    assert_true(read.carried == expected, "a later field is carried")
    assert_true(_mark_row(read) == row, "the rewrite is the row it read")

    var gone = List[UInt16]()
    gone.append(MARK_TAIL_END)
    gone.append(MARK_EXCLUSIONS)
    gone.append(MARK_HELLO_BY)
    var older = rearranged(_mark_row(_full_mark()), gone)
    if not older:
        raise Error("the row parses")
    var defaults = _full_mark()
    defaults.tail_end = None
    defaults.hello_by = None
    defaults.exclusions = OrderedMap[HostId, Exclusion]()
    assert_true(decode_mark(older.value()) == defaults, "an earlier row reads as the defaults")
    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    _expect(_mark_error(later), DecodeError.newer(), "a later format")


def test_every_malformed_mark_row_is_an_error() raises:
    """Each required field missing, an exclusion of a kind a later build adds,
    and each malformed exclusion value is the error that names it. Catches a
    mark row that does not parse taken for a mark (or a panic)."""
    var row = _mark_row(_full_mark())
    var required = List[UInt16]()
    required.append(MARK_JOB)
    required.append(MARK_HOST)
    required.append(MARK_MADE)
    required.append(MARK_DEADLINE)
    for i in range(len(required)):
        _expect(
            _mark_error(_without(row, required[i])),
            DecodeError.missing(required[i]),
            "without field " + String(required[i]),
        )
    var x = MARK_EXCLUSIONS
    var hx = _t("host-x")
    _check_exclusions(row, _pair(hx, _b(3)), DecodeError.newer(), "a kind of 3")
    _check_exclusions(row, _pair(hx, _b()), DecodeError.bad_length(x), "no kind byte")
    _check_exclusions(row, _pair(hx, _b(2, 0)), DecodeError.bad_length(x), "a time for life")
    _check_exclusions(row, _pair(hx, _b(0, 1, 2)), DecodeError.bad_length(x), "a short time")
    _check_exclusions(
        row,
        _pair(hx, _b(1, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 255, 255)),
        DecodeError.bad_value(x),
        "nanoseconds over a second",
    )
    var twice = _pair(hx, _b(2))
    twice.extend(_pair(hx, _b(2)))
    _check_exclusions(row, twice, DecodeError.bad_value(x), "a host twice")
    _check_exclusions(row, _pair(_t("host x"), _b(2)), DecodeError.bad_value(x), "a host id with a space")
    _check_exclusions(row, _pair(_b(0xFF), _b(2)), DecodeError.not_utf8(x), "a host that is not UTF-8")
    var lone = List[List[UInt8]]()
    lone.append(hx.copy())
    _check_exclusions(row, lone, DecodeError.bad_value(x), "a host without its exclusion")
    _expect(
        _mark_error(_with(row, MARK_HOST, _t("host a"))),
        DecodeError.bad_value(MARK_HOST),
        "a host id with a space",
    )
    _expect(
        _mark_error(_with(row, MARK_TAIL_END, _b(0))),
        DecodeError.bad_length(MARK_TAIL_END),
        "a short tail end",
    )
    _expect(
        _mark_error(_with(row, MARK_HELLO_BY, _b(0))),
        DecodeError.bad_length(MARK_HELLO_BY),
        "a short hello wait",
    )


def main() raises:
    test_a_mark_reads_back_as_written()
    test_the_mark_layout_is_pinned()
    test_a_mark_row_is_additive()
    test_every_malformed_mark_row_is_an_error()
    print("test_codec_mark_fields: PASS")
