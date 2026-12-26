# =============================================================================
# test_codec_node_fields_errors.mojo: the node row codec, every way a node row
# can fail to parse: a malformed missed-container map, a shape whose GPUs and
# class disagree, a marker that holds a value, a value that is not valid for its
# field, a malformed orphan field, an end of a job that is no orphan and a
# malformed start streak field.
#
# The port of `every_malformed_missing_map_is_an_error`,
# `a_shape_whose_gpus_and_class_disagree_is_refused`,
# `a_marker_with_a_value_is_refused`,
# `a_value_that_is_not_valid_for_its_field_is_refused_by_tag`,
# `every_malformed_orphan_field_is_an_error`,
# `an_end_of_a_job_that_is_no_orphan_is_passed_by` and
# `every_malformed_start_streak_field_is_an_error` of
# crates/js-jobs/src/codec/node_fields_tests.rs.
#
# Differences from the Rust tests:
# - Tags are written as numbers, not through the tag constants.
# - A time is a count of nanoseconds in a `UInt64`.
# - `field_of`, `with` and `without` are private helpers of this file, on
#   `Fields` and `Writer`.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_state import StoreTime
from js_types import HostId, JobId, Resources, Shape, TextMap
from js_wire import Phase
from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import Carried, FORMAT, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.node_fields import decode_node, encode_node
from js_jobs.node import (
    AppliedBeat,
    LoadReading,
    NodeRecord,
    NodeState,
    Orphan,
    SessionDigest,
    StartStreak,
)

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


def _fill(byte: Int, count: Int) -> List[UInt8]:
    """`count` bytes of `byte`."""
    var out = List[UInt8]()
    for _ in range(count):
        out.append(UInt8(byte))
    return out^


def _number(value: UInt64) -> List[UInt8]:
    """A `u64`, big-endian."""
    return be_u64(value)


def _time(secs: UInt64, nanos: UInt64) -> List[UInt8]:
    """A time as a row holds it."""
    return _cat(be_u64(secs), be_u32(UInt32(nanos)))


def _framed(items: List[List[UInt8]]) -> List[UInt8]:
    """A list value framed here, apart from the codec's own `list_value`."""
    var out = List[UInt8]()
    for i in range(len(items)):
        out.extend(Span(be_u32(UInt32(len(items[i])))))
        out.extend(Span(items[i]))
    return out^


def _f2(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    return _framed(items)


def _f4(
    a: List[UInt8], b: List[UInt8], c: List[UInt8], d: List[UInt8]
) -> List[UInt8]:
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    items.append(c.copy())
    items.append(d.copy())
    return _framed(items)


@fieldwise_init
struct _Fld(Copyable, Movable):
    """One field of a literal row."""

    var tag: Int
    var value: List[UInt8]


def _push(mut fields: List[_Fld], tag: Int, value: List[UInt8]):
    fields.append(_Fld(tag, value.copy()))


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
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _field_of(row: List[UInt8], tag: Int) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, 1)
        return fields.take_raw(UInt16(tag))
    except:
        return None


def _with(row: List[UInt8], tag: Int, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, 1)
    fields.insert_raw(UInt16(tag), value.copy())
    return _write(fields)


def _without(row: List[UInt8], tag: Int) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, 1)
    _ = fields.take_raw(UInt16(tag))
    return _write(fields)


def _is(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    if not found:
        return False
    return found.value() == expected


def _has(row: List[UInt8], tag: Int) -> Bool:
    return Bool(_field_of(row, tag))


def _err(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a node, or nothing when it is one."""
    try:
        _ = decode_node(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a node")
    assert_equal(why.value(), expected, what)


def _pairs(*items: String) -> OrderedMap[String, String]:
    var out = OrderedMap[String, String]()
    var i = 0
    while i < len(items):
        _ = out.insert(items[i].copy(), items[i + 1].copy())
        i += 2
    return out^


def _caps(*items: String) -> TextMap:
    var out = TextMap()
    var i = 0
    while i < len(items):
        _ = out.insert(items[i].copy(), items[i + 1].copy())
        i += 2
    return out^


def _at(secs: UInt64) -> StoreTime:
    return StoreTime(secs * 1_000_000_000)


def _claim() raises -> Shape:
    """A claim with GPUs, a class, disk and capabilities."""
    var resources = Resources.new(2000, 4096, 2, Optional[String]("a100")).with_disk_bytes(9)
    return Shape(resources^, _caps("zone", "a"))


def _booked() raises -> Shape:
    """A booked shape, different from the claim in every field."""
    var resources = Resources.new(4000, 8192, 1, Optional[String]("h100")).with_disk_bytes(7)
    return Shape(resources^, _caps("kind", "big", "zone", "b"))


def _load() -> LoadReading:
    return LoadReading(
        seq=41,
        mono_usec=42,
        cpu_usage_usec=43,
        working_set_bytes=44,
        active_file_bytes=45,
        actions_cpu_limited=True,
    )


def _full_node() raises -> NodeRecord:
    """A record with every field set."""
    var missing = OrderedMap[JobId, UInt32]()
    _ = missing.insert(JobId.parse("job-1"), 1)
    _ = missing.insert(JobId.parse("job-2"), 2)
    var carried = Carried()
    carried.insert(77, _b(1, 2, 3))
    return NodeRecord(
        host=HostId.new("host-a"),
        epoch=3,
        session=Optional[SessionDigest](SessionDigest.new(_fill(7, 32))),
        pool="pool-1",
        claim=Optional[Shape](_claim()),
        shape=Optional[Shape](_booked()),
        labels=_pairs("os", "linux", "rack", "r1"),
        agent_process=Optional[String]("proc-9"),
        agent_version=Optional[String]("2.0.1"),
        swap_bytes=Optional[UInt64](UInt64(32) << 30),
        agent_start_secs=Optional[UInt64](1_700_000_000),
        silence_limit_ms=None,
        state=NodeState(
            phase=Phase.Draining,
            load=Optional[LoadReading](_load()),
            first_listing_pending=True,
            last_listing_clean=False,
            missing_in_a_row=missing^,
            orphans=OrderedMap[String, Orphan](),
            starts=StartStreak.default(),
        ),
        last_beat=Optional[AppliedBeat](AppliedBeat(epoch=3, seq=Optional[UInt64](12))),
        heard_at=StoreTime(10_000_000_005),
        carried=carried^,
    )


def _bare_node() raises -> NodeRecord:
    """A record with none of the optional fields set and the flags at their
    defaults."""
    return NodeRecord(
        host=HostId.new("host-b"),
        epoch=1,
        session=None,
        pool="pool-2",
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
        state=NodeState(
            phase=Phase.Serving,
            load=None,
            first_listing_pending=False,
            last_listing_clean=True,
            missing_in_a_row=OrderedMap[JobId, UInt32](),
            orphans=OrderedMap[String, Orphan](),
            starts=StartStreak.default(),
        ),
        last_beat=None,
        heard_at=_at(2),
        carried=Carried(),
    )


def _node_row(node: NodeRecord) raises -> List[UInt8]:
    return encode_node(node)


def _required_only() -> List[UInt8]:
    """A row holding only the required fields."""
    var fields = List[_Fld]()
    _push(fields, 1, _text("host-c"))
    _push(fields, 2, _number(5))
    _push(fields, 4, _text("pool-3"))
    _push(fields, 5, _time(6, 0))
    return _literal_row(fields)


def _f1(a: List[UInt8]) -> List[UInt8]:
    var items = List[List[UInt8]]()
    items.append(a.copy())
    return _framed(items)


def _orphan(secs: UInt64, end_asked: Bool) -> Orphan:
    return Orphan(first_seen=StoreTime(secs * 1_000_000_000 + 7), end_asked=end_asked)


def test_every_malformed_missing_map_is_an_error() raises:
    """A count that is not four bytes, a job named twice, a key that is not a job
    id, a key that is not UTF-8 and a key without its count are each the error
    that names the field. Catches a missed-container map that does not parse
    taken for one."""
    var row = _node_row(_full_node())
    var one = be_u32(1)
    _expect(
        _err(_with(row, 12, _f2(_text("job-1"), _b(0, 0, 1)))),
        DecodeError.bad_length(12),
        "a count of three bytes",
    )
    _expect(
        _err(_with(row, 12, _f4(_text("job-1"), one, _text("job-1"), one))),
        DecodeError.bad_value(12),
        "a job twice",
    )
    _expect(
        _err(_with(row, 12, _f2(_text("job 1"), one))),
        DecodeError.bad_value(12),
        "a key that is no job id",
    )
    _expect(
        _err(_with(row, 12, _f2(_b(0xFF), one))),
        DecodeError.not_utf8(12),
        "a key that is not UTF-8",
    )
    _expect(
        _err(_with(row, 12, _f1(_text("job-1")))),
        DecodeError.bad_value(12),
        "a key without its count",
    )
    _expect(
        _err(_with(row, 12, _f2(List[UInt8](), one))),
        DecodeError.bad_value(12),
        "an empty key",
    )


def test_a_shape_whose_gpus_and_class_disagree_is_refused() raises:
    """A claim and a booked shape with GPUs and no class, or a class and no GPUs,
    are BadValue at their GPU tag. Catches a shape whose GPUs and class disagree
    taken for a shape."""
    var row = _node_row(_full_node())
    var gpus_tags = List[Int]()
    gpus_tags.append(23)
    gpus_tags.append(33)
    for i in range(len(gpus_tags)):
        var gpus = gpus_tags[i]
        var class_tag = gpus + 1
        _expect(
            _err(_without(row, class_tag)),
            DecodeError.bad_value(UInt16(gpus)),
            "gpus without a class at " + String(gpus),
        )
        _expect(
            _err(_with(row, gpus, _number(0))),
            DecodeError.bad_value(UInt16(gpus)),
            "a class without gpus at " + String(gpus),
        )


def test_a_marker_with_a_value_is_refused() raises:
    """Each marker with a byte in it is BadValue at its tag. Catches a marker
    that holds a value read as set."""
    var row = _node_row(_full_node())
    var tags = List[Int]()
    tags.append(8)
    tags.append(9)
    tags.append(20)
    tags.append(30)
    tags.append(40)
    tags.append(46)
    for i in range(len(tags)):
        _expect(
            _err(_with(row, tags[i], _b(1))),
            DecodeError.bad_value(UInt16(tags[i])),
            "marker " + String(tags[i]),
        )


def _bad_length(row: List[UInt8], tag: Int, size: Int) raises:
    _expect(
        _err(_with(row, tag, _fill(0, size))),
        DecodeError.bad_length(UInt16(tag)),
        "field " + String(tag) + " of " + String(size) + " bytes",
    )


def test_a_value_that_is_not_valid_for_its_field_is_refused_by_tag() raises:
    """Each width, digest, host, pool, phase, labels and time that does not parse
    is the error that names its tag. Catches a field of the wrong width or text
    taken for a value."""
    var row = _node_row(_full_node())
    _bad_length(row, 2, 7)
    _expect(
        _err(_with(row, 3, _fill(7, 31))), DecodeError.bad_length(3), "a digest of 31 bytes"
    )
    _expect(
        _err(_with(row, 3, _fill(7, 33))), DecodeError.bad_length(3), "a digest of 33 bytes"
    )
    _bad_length(row, 5, 11)
    _bad_length(row, 10, 4)
    _bad_length(row, 11, 9)
    _bad_length(row, 21, 3)
    _bad_length(row, 22, 9)
    _bad_length(row, 25, 0)
    _bad_length(row, 31, 1)
    _bad_length(row, 35, 2)
    for tag in range(41, 46):
        _bad_length(row, tag, 7)
    var not_utf8 = List[Int]()
    not_utf8.append(4)
    not_utf8.append(6)
    not_utf8.append(24)
    not_utf8.append(34)
    for i in range(len(not_utf8)):
        _expect(
            _err(_with(row, not_utf8[i], _b(0xFF))),
            DecodeError.not_utf8(UInt16(not_utf8[i])),
            "field " + String(not_utf8[i]),
        )
    _expect(_err(_with(row, 1, _text("host a"))), DecodeError.bad_value(1), "a host with a space")
    _expect(
        _err(_with(row, 5, _time(1, 1_000_000_000))),
        DecodeError.bad_value(5),
        "a time with a whole second of nanoseconds",
    )
    _expect(
        _err(_with(row, 7, _f1(_text("only-a-key")))),
        DecodeError.bad_value(7),
        "labels with a key alone",
    )
    _expect(
        _err(_with(row, 7, _f4(_text("k"), _text("v"), _text("k"), _text("w")))),
        DecodeError.bad_value(7),
        "labels with a key twice",
    )
    _expect(_err(_with(row, 26, _b(0, 0, 0, 9))), DecodeError.bad_value(26), "capabilities cut short")
    _expect(
        _err(_with(row, 36, _f1(_text("k")))),
        DecodeError.bad_value(36),
        "capabilities with a key alone",
    )


def test_every_malformed_orphan_field_is_an_error() raises:
    """A time that is not twelve bytes, an id named twice and an id without its
    time are each the error that names the field. Catches an orphan map that does
    not parse taken for one."""
    var node = _bare_node()
    _ = node.state.orphans.insert("ghost-1", _orphan(5, True))
    var row = _node_row(node)
    var seen = _time(5, 7)
    _expect(
        _err(_with(row, 15, _f2(_text("ghost-1"), _b(0, 1)))),
        DecodeError.bad_length(15),
        "a time of two bytes",
    )
    _expect(
        _err(_with(row, 15, _f4(_text("ghost-1"), seen, _text("ghost-1"), seen))),
        DecodeError.bad_value(15),
        "an id twice",
    )
    _expect(
        _err(_with(row, 15, _f1(_text("ghost-1")))),
        DecodeError.bad_value(15),
        "an id without its time",
    )


def test_an_end_of_a_job_that_is_no_orphan_is_passed_by() raises:
    """The id is passed by, and the orphans read as the other tag holds them.
    Catches a row refused for an operator's end of a job that is no orphan of it."""
    var node = _bare_node()
    _ = node.state.orphans.insert("ghost-1", _orphan(5, False))
    var row = _node_row(node)
    var stray = _with(row, 16, _f1(_text("ghost-9")))
    assert_true(decode_node(stray) == node, "the stray end is passed by")
    var alone = decode_node(_without(stray, 15))
    assert_equal(len(alone.state.orphans), 0)


def test_every_malformed_start_streak_field_is_an_error() raises:
    """A count that is not four bytes and a probe time that is not a time are each
    the error that names the field. Catches a streak field that does not parse
    taken for one."""
    var row = _node_row(_bare_node())
    var tags = List[Int]()
    tags.append(50)
    tags.append(51)
    tags.append(52)
    for i in range(len(tags)):
        _expect(
            _err(_with(row, tags[i], _b(0, 1))),
            DecodeError.bad_length(UInt16(tags[i])),
            "tag " + String(tags[i]),
        )


def main() raises:
    test_every_malformed_missing_map_is_an_error()
    test_a_shape_whose_gpus_and_class_disagree_is_refused()
    test_a_marker_with_a_value_is_refused()
    test_a_value_that_is_not_valid_for_its_field_is_refused_by_tag()
    test_every_malformed_orphan_field_is_an_error()
    test_an_end_of_a_job_that_is_no_orphan_is_passed_by()
    test_every_malformed_start_streak_field_is_an_error()
    print("test_codec_node_fields_errors: PASS")
