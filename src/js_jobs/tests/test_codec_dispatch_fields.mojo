# =============================================================================
# test_codec_dispatch_fields.mojo: the dispatch message row: round trips with
# every field set and with none of the optional ones, the layout byte for byte,
# the fields a later build adds, and every way a dispatch row can fail to parse.
#
# The port of crates/js-jobs/src/codec/dispatch_fields_tests.rs, test for test.
# Differences from the Rust code: the helpers that read, set, remove and
# rearrange a row's fields are written here on `Fields` and `Writer`; the start
# body is the JSON text of `start_body` read by `JobStartSpec.decode`, and a
# start is compared by its `encode()` text; the later field of the start body is
# added to that text.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId, JobId
from js_wire import JobStartSpec
from js_jobs.codec.core import Carried, FORMAT, Fields, Writer, be_u16, be_u32
from js_jobs.codec.dispatch_fields import (
    DISPATCH_ALLOCATION_ID,
    DISPATCH_CLAIMED_BY,
    DISPATCH_CLAIM_UNTIL,
    DISPATCH_HOST,
    DISPATCH_JOB,
    DISPATCH_KIND,
    DISPATCH_QUEUED_AT,
    DISPATCH_START,
    decode_dispatch,
    encode_dispatch,
)
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.ids import AllocationId
from js_jobs.record_rows import DispatchMessage
from js_jobs.states import DispatchKind


def _b(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _filled(value: Int, count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=UInt8(value))


def _field_of(row: List[UInt8], tag: UInt16) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, 3)
        return fields.take_raw(tag)
    except:
        return None


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, 3)
    fields.insert_raw(tag, value.copy())
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, 3)
    _ = fields.take_raw(tag)
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _rearranged(row: List[UInt8], without: List[UInt16]) raises -> List[UInt8]:
    """`row` with its fields in descending tag order and the fields `without`
    left out."""
    var fields = Fields.parse(row, 3)
    var out = List[UInt8]()
    out.append(fields.format)
    var tags = fields.tags()
    var i = len(tags) - 1
    while i >= 0:
        var tag = tags[i]
        var skip = False
        for j in range(len(without)):
            if without[j] == tag:
                skip = True
        if not skip:
            var value = fields.get_raw(tag).value().copy()
            out.extend(Span(be_u16(tag)))
            out.extend(Span(be_u32(UInt32(len(value)))))
            out.extend(Span(value))
        i -= 1
    return out^


def _error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_dispatch(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _at(secs: Int) -> StoreTime:
    return StoreTime(UInt64(secs) * 1_000_000_000)


def _seconds(secs: Int) -> List[UInt8]:
    """A time of whole seconds as a row holds it."""
    var out = List[UInt8]()
    var value = UInt64(secs)
    var i = 7
    while i >= 0:
        out.append(UInt8((value >> UInt64(i * 8)) & 0xFF))
        i -= 1
    for _ in range(4):
        out.append(0)
    return out^


def _start_text(job: String, allocation: String) -> String:
    var digest = String("sha256:") + String("a") * 64
    return (
        String('{"job_id":"')
        + job
        + '","allocation_id":"'
        + allocation
        + '","image":"'
        + digest
        + '","booked":{"cpu_millis":2000,"memory_bytes":1073741824},"wall_ms":600000}'
    )


def _start_body(job: String, allocation: String) raises -> JobStartSpec:
    return JobStartSpec.decode(_start_text(job, allocation))


def _full_message() raises -> DispatchMessage:
    """A start that was handed out, with every field set."""
    return DispatchMessage(
        kind=DispatchKind.Start,
        job=JobId.parse("send-1"),
        allocation_id=AllocationId.from_bits(_filled(7, 16)),
        host=HostId.new("host-a"),
        queued_at=_at(10),
        start=Optional[JobStartSpec](
            _start_body("send-1", "07070707070707070707070707070707")
        ),
        claimed_by=Optional[String](String("server-1")),
        claim_until=Optional[StoreTime](_at(20)),
        carried=Carried(),
    )


def _bare_message() raises -> DispatchMessage:
    """A stop never handed out: nothing optional set."""
    var message = _full_message()
    message.kind = DispatchKind.Stop
    message.start = Optional[JobStartSpec]()
    message.claimed_by = Optional[String]()
    message.claim_until = Optional[StoreTime]()
    return message^


def _row(message: DispatchMessage) raises -> List[UInt8]:
    return encode_dispatch(message)


def test_a_dispatch_message_reads_back_as_written() raises:
    """A handed-out start with its body and a bare stop read back as written.
    Catches a field written and not read back (or read into another), and a kind
    read as the other."""
    var full = _full_message()
    assert_true(decode_dispatch(_row(full)) == full, "full")
    var bare = _bare_message()
    assert_true(decode_dispatch(_row(bare)) == bare, "bare")


def test_the_dispatch_layout_is_pinned() raises:
    """Each field is pinned by tag and value, the start body is the agent
    protocol's JSON, and the optional fields are absent when unset. Catches a
    change of the bytes an earlier build reads."""
    var full = _full_message()
    var bytes = _row(full)
    assert_equal(bytes[0], FORMAT)
    assert_equal(_field_of(bytes, DISPATCH_KIND).value(), _b(1))
    assert_equal(_field_of(bytes, DISPATCH_JOB).value(), _text("send-1"))
    assert_equal(_field_of(bytes, DISPATCH_ALLOCATION_ID).value(), _filled(7, 16))
    assert_equal(_field_of(bytes, DISPATCH_HOST).value(), _text("host-a"))
    assert_equal(_field_of(bytes, DISPATCH_QUEUED_AT).value(), _seconds(10))
    assert_equal(
        _field_of(bytes, DISPATCH_START).value(),
        _text(full.start.value().encode()),
    )
    assert_equal(_field_of(bytes, DISPATCH_CLAIMED_BY).value(), _text("server-1"))
    assert_equal(_field_of(bytes, DISPATCH_CLAIM_UNTIL).value(), _seconds(20))
    var bare = _row(_bare_message())
    assert_equal(_field_of(bare, DISPATCH_KIND).value(), _b(2))
    var unset = List[UInt16]()
    unset.append(DISPATCH_START)
    unset.append(DISPATCH_CLAIMED_BY)
    unset.append(DISPATCH_CLAIM_UNTIL)
    for i in range(len(unset)):
        assert_true(not _field_of(bare, unset[i]), "field written unset")


def test_a_dispatch_row_is_additive() raises:
    """A later build's field is carried and written back in the same bytes, a row
    an earlier build wrote without the optional fields, in another order, reads
    as the defaults, and a start body with a field a later agent protocol adds
    reads. Catches a later build's field dropped on a rewrite, a row without the
    optional fields read as anything but the defaults, and a start body with a
    later field refused."""
    var later = _with(_row(_full_message()), 77, _b(1, 2, 3))
    var read = decode_dispatch(later)
    assert_true(Bool(read.carried.get(77)), "the later field is carried")
    assert_equal(read.carried.get(77).value(), _b(1, 2, 3))
    assert_equal(_row(read), later, "the rewrite is the row it read")

    var gone = List[UInt16]()
    gone.append(DISPATCH_START)
    gone.append(DISPATCH_CLAIMED_BY)
    gone.append(DISPATCH_CLAIM_UNTIL)
    var older = _rearranged(_row(_full_message()), gone)
    var defaults = _full_message()
    defaults.start = Optional[JobStartSpec]()
    defaults.claimed_by = Optional[String]()
    defaults.claim_until = Optional[StoreTime]()
    assert_true(decode_dispatch(older) == defaults, "the defaults")

    var text = _start_text("send-1", "a")
    var newer_body = String(text[byte=0 : text.byte_length() - 1]) + String(
        ',"a_later_field":true}'
    )
    var with_later = decode_dispatch(
        _with(_row(_full_message()), DISPATCH_START, _text(newer_body))
    )
    assert_true(Bool(with_later.start), "a start body with a later field reads")
    assert_equal(
        with_later.start.value().encode(), _start_body("send-1", "a").encode()
    )
    _expect(_error(_b(Int(LATER_FORMAT))), DecodeError.newer(), "a later format")


def test_every_malformed_dispatch_row_is_an_error() raises:
    """Each required field missing, a kind a later build adds, and each malformed
    value is the error that names it. Catches a dispatch row that does not parse
    taken for a message."""
    var bytes = _row(_full_message())
    var required = List[UInt16]()
    required.append(DISPATCH_KIND)
    required.append(DISPATCH_JOB)
    required.append(DISPATCH_ALLOCATION_ID)
    required.append(DISPATCH_HOST)
    required.append(DISPATCH_QUEUED_AT)
    for i in range(len(required)):
        _expect(
            _error(_without(bytes, required[i])),
            DecodeError.missing(required[i]),
            "without field " + String(required[i]),
        )
    _expect(_error(_with(bytes, DISPATCH_KIND, _b(3))), DecodeError.newer(), "kind 3")
    _expect(
        _error(_with(bytes, DISPATCH_KIND, _b(1, 1))),
        DecodeError.bad_length(DISPATCH_KIND),
        "kind of two bytes",
    )
    _expect(
        _error(_with(bytes, DISPATCH_JOB, _text("no spaces"))),
        DecodeError.bad_value(DISPATCH_JOB),
        "job",
    )
    _expect(
        _error(_with(bytes, DISPATCH_ALLOCATION_ID, _b(1))),
        DecodeError.bad_length(DISPATCH_ALLOCATION_ID),
        "allocation id",
    )
    _expect(
        _error(_with(bytes, DISPATCH_HOST, _text("host a"))),
        DecodeError.bad_value(DISPATCH_HOST),
        "host",
    )
    _expect(
        _error(_with(bytes, DISPATCH_QUEUED_AT, _b(0))),
        DecodeError.bad_length(DISPATCH_QUEUED_AT),
        "queued at",
    )
    _expect(
        _error(_with(bytes, DISPATCH_START, _text("{"))),
        DecodeError.bad_value(DISPATCH_START),
        "start",
    )
    _expect(
        _error(_with(bytes, DISPATCH_CLAIMED_BY, _b(0xFF))),
        DecodeError.not_utf8(DISPATCH_CLAIMED_BY),
        "claimed by",
    )
    _expect(
        _error(_with(bytes, DISPATCH_CLAIM_UNTIL, _b(0))),
        DecodeError.bad_length(DISPATCH_CLAIM_UNTIL),
        "claim until",
    )


def main() raises:
    test_a_dispatch_message_reads_back_as_written()
    test_the_dispatch_layout_is_pinned()
    test_a_dispatch_row_is_additive()
    test_every_malformed_dispatch_row_is_an_error()
    print("test_codec_dispatch_fields: PASS")
