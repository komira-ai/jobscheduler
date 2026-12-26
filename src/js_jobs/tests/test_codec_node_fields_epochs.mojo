# =============================================================================
# test_codec_node_fields_epochs.mojo: the node row codec, the optional and
# epoch-gated fields: the agent process, the agent version, the swap size, the
# agent's start time and the silence limit (each written with the epoch of the
# hello that gave it and read only while that is the row's epoch), the orphans
# and the start streak.
#
# The port of `the_agent_process_is_optional_and_additive`,
# `the_agent_version_is_optional_and_additive`,
# `a_version_another_epoch_wrote_reads_as_none`,
# `the_swap_size_is_optional_and_additive`,
# `a_swap_size_another_epoch_wrote_reads_as_none`,
# `the_agent_start_time_is_optional_and_additive`,
# `an_agent_start_time_another_epoch_wrote_reads_as_none`,
# `the_silence_limit_is_optional_and_additive`,
# `a_silence_limit_another_epoch_wrote_reads_as_none`,
# `the_orphans_read_back_as_written_and_their_layout_is_pinned` and
# `the_start_streak_reads_back_as_written_and_its_layout_is_pinned` of
# crates/js-jobs/src/codec/node_fields_tests.rs.
#
# Differences from the Rust tests:
# - Tags are written as numbers, not through the tag constants.
# - A time is a count of nanoseconds in a `UInt64`.
# - `field_of`, `with` and `without` are private helpers of this file, on
#   `Fields` and `Writer`.
# - The swap size, the start time and the silence limit share one body each for
#   the "optional and additive" and the "another epoch" tests (`which` picks the
#   field); Rust repeats the body three times.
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


def _set(mut node: NodeRecord, which: Int, value: Optional[UInt64]):
    """Sets the swap size (0), the start time (1) or the silence limit (2)."""
    if which == 0:
        node.swap_bytes = value
    elif which == 1:
        node.agent_start_secs = value
    else:
        node.silence_limit_ms = value


def _get(node: NodeRecord, which: Int) -> Optional[UInt64]:
    """The swap size (0), the start time (1) or the silence limit (2)."""
    if which == 0:
        return node.swap_bytes
    if which == 1:
        return node.agent_start_secs
    return node.silence_limit_ms


def _some(value: Optional[UInt64], expected: UInt64) -> Bool:
    return Bool(value) and value.value() == expected


def test_the_agent_process_is_optional_and_additive() raises:
    """A row written before the field reads with none, a record with none writes
    no tag 13, a record with one reads it back, and a text that is not UTF-8 is
    refused. Catches an agent process lost or invented by the codec."""
    assert_false(Bool(decode_node(_required_only()).agent_process), "a row from before the field")
    var node = _bare_node()
    assert_false(_has(_node_row(node), 13), "no tag 13 for none")
    node.agent_process = Optional[String]("proc-1")
    var row = _node_row(node)
    assert_true(_is(_field_of(row, 13), _text("proc-1")), "tag 13")
    assert_true(decode_node(row) == node, "reads back")
    assert_true(Bool(_err(_with(row, 13, _b(0xFF, 0xFE)))), "a text that is not UTF-8")


def test_the_agent_version_is_optional_and_additive() raises:
    """A row written before the field reads with none, a record with none writes
    no tag 14, a record with one writes the row's epoch and then the text and
    reads it back, an empty text reads back empty, and a value too short to hold
    an epoch or whose text is not UTF-8 is refused. Catches an agent version
    lost, invented or misread by the codec."""
    assert_false(Bool(decode_node(_required_only()).agent_version), "a row from before the field")
    var node = _bare_node()
    assert_false(_has(_node_row(node), 14), "no tag 14 for none")
    node.agent_version = Optional[String]("0.9.4")
    var row = _node_row(node)
    assert_true(_is(_field_of(row, 14), _cat(_number(1), _text("0.9.4"))), "tag 14")
    assert_true(decode_node(row) == node, "reads back")
    node.agent_version = Optional[String]("")
    assert_true(decode_node(_node_row(node)) == node, "an empty version reads back")

    _expect(_err(_with(row, 14, List[UInt8]())), DecodeError.bad_length(14), "no bytes")
    _expect(_err(_with(row, 14, _fill(0, 7))), DecodeError.bad_length(14), "7 bytes")
    _expect(
        _err(_with(row, 14, _cat(_number(1), _b(0xFF, 0xFE)))),
        DecodeError.not_utf8(14),
        "a version that is not UTF-8",
    )


def test_a_version_another_epoch_wrote_reads_as_none() raises:
    """A hello a build that does not know tag 14 takes moves the epoch on and
    leaves the tag as the hello before wrote it: that row reads with no version,
    a rewrite of it drops the tag, and a beat such a build applies (the epoch
    unchanged) leaves the version readable. Catches the version of an earlier
    session read as that of the agent now in session."""
    var node = _full_node()
    node.epoch = 4
    node.carried = Carried()
    var ours = _node_row(node)
    var earlier_hello = _with(ours, 2, _number(5))
    var read = decode_node(earlier_hello)
    assert_equal(read.epoch, 5)
    assert_false(Bool(read.agent_version), "no version of another epoch")
    assert_false(_has(_node_row(read), 14), "the rewrite drops the tag")

    var earlier_beat = _with(ours, 11, _number(99))
    var kept = decode_node(earlier_beat).agent_version
    assert_true(Bool(kept) and kept.value() == "2.0.1", "the version of this epoch")


def _optional_and_additive(tag: Int, which: Int, first: UInt64, second: UInt64) raises:
    """The checks of the swap size, the start time and the silence limit: absent
    from a row written before the field, no tag for none, the epoch then the
    number for one (0 included), and a value that is not two `u64` refused."""
    assert_false(Bool(_get(decode_node(_required_only()), which)), "a row from before the field")
    var node = _bare_node()
    assert_false(_has(_node_row(node), tag), "no tag for none")
    var values = List[UInt64]()
    values.append(first)
    values.append(second)
    for i in range(len(values)):
        _set(node, which, Optional[UInt64](values[i]))
        var row = _node_row(node)
        assert_true(
            _is(_field_of(row, tag), _cat(_number(1), _number(values[i]))),
            "the epoch then the number, tag " + String(tag),
        )
        assert_true(decode_node(row) == node, "reads back, tag " + String(tag))
    var row = _node_row(node)
    var sizes = List[Int]()
    sizes.append(0)
    sizes.append(7)
    sizes.append(8)
    sizes.append(15)
    sizes.append(17)
    for i in range(len(sizes)):
        _expect(
            _err(_with(row, tag, _fill(0, sizes[i]))),
            DecodeError.bad_length(UInt16(tag)),
            String(sizes[i]) + " bytes, tag " + String(tag),
        )


def _another_epoch(tag: Int, which: Int, expected: UInt64) raises:
    """The checks of a value another epoch wrote: it reads as none, a rewrite
    drops the tag, and a beat that leaves the epoch unchanged leaves it
    readable."""
    var node = _full_node()
    node.epoch = 4
    _set(node, which, Optional[UInt64](expected))
    node.carried = Carried()
    var ours = _node_row(node)
    var earlier_hello = _with(ours, 2, _number(5))
    var read = decode_node(earlier_hello)
    assert_equal(read.epoch, 5)
    assert_false(Bool(_get(read, which)), "no value of another epoch, tag " + String(tag))
    assert_false(_has(_node_row(read), tag), "the rewrite drops tag " + String(tag))

    var earlier_beat = _with(ours, 11, _number(99))
    assert_true(
        _some(_get(decode_node(earlier_beat), which), expected),
        "the value of this epoch, tag " + String(tag),
    )


def test_the_swap_size_is_optional_and_additive() raises:
    """A swap size of 0 (a host with no swap) and one of 32 GiB are written with
    the row's epoch and read back; a value that is not two u64 is refused. Catches
    a swap size lost, invented or misread by the codec."""
    _optional_and_additive(17, 0, 0, UInt64(32) << 30)


def test_a_swap_size_another_epoch_wrote_reads_as_none() raises:
    """A swap size of an earlier epoch reads as none, a rewrite drops the tag, and
    a beat that leaves the epoch unchanged leaves the size readable. Catches the
    swap size of an earlier session read as that of the host now in session."""
    _another_epoch(17, 0, UInt64(32) << 30)


def test_the_agent_start_time_is_optional_and_additive() raises:
    """A start time of 0 and one of 1_700_000_000 are written with the row's epoch
    and read back; a value that is not two u64 is refused. Catches a start time
    lost, invented or misread by the codec."""
    _optional_and_additive(18, 1, 0, 1_700_000_000)


def test_an_agent_start_time_another_epoch_wrote_reads_as_none() raises:
    """A start time of an earlier epoch reads as none, a rewrite drops the tag, and
    a beat that leaves the epoch unchanged leaves the time readable. Catches the
    start time of an earlier session read as that of the agent now in session."""
    _another_epoch(18, 1, 1_700_000_000)


def test_the_silence_limit_is_optional_and_additive() raises:
    """A limit of 0 and one of 1_800_000 milliseconds are written with the row's
    epoch and read back; a value that is not two u64 is refused. Catches a silence
    limit lost, invented or misread by the codec."""
    _optional_and_additive(19, 2, 0, 1_800_000)


def test_a_silence_limit_another_epoch_wrote_reads_as_none() raises:
    """A limit of an earlier epoch reads as none, a rewrite drops the tag, and a
    beat that leaves the epoch unchanged leaves the limit readable. Catches the
    limit of an earlier welcome read as the promise of the session now held."""
    _another_epoch(19, 2, 1_800_000)


def test_the_orphans_read_back_as_written_and_their_layout_is_pinned() raises:
    """Each orphan is its id and first-seen time under tag 15, the ones an operator
    asked to end are listed under tag 16 (absent when there is none), and a row
    with no orphan writes neither tag. Catches orphans lost or changed on the way
    through a row, and a change of the bytes an earlier build reads."""
    var node = _bare_node()
    _ = node.state.orphans.insert("ghost-1", _orphan(5, False))
    _ = node.state.orphans.insert("ghost-2", _orphan(6, True))
    var row = _node_row(node)
    assert_true(decode_node(row) == node, "reads back")
    assert_true(
        _is(
            _field_of(row, 15),
            _f4(_text("ghost-1"), _time(5, 7), _text("ghost-2"), _time(6, 7)),
        ),
        "tag 15",
    )
    assert_true(_is(_field_of(row, 16), _f1(_text("ghost-2"))), "tag 16")

    var single = _bare_node()
    _ = single.state.orphans.insert("ghost-1", _orphan(5, False))
    var single_row = _node_row(single)
    assert_false(_has(single_row, 16), "no end asked")
    assert_true(decode_node(single_row) == single, "one orphan reads back")
    assert_equal(len(decode_node(_required_only()).state.orphans), 0)


def test_the_start_streak_reads_back_as_written_and_its_layout_is_pinned() raises:
    """The refused starts are a u32 under tag 50, the next probe a time under tag
    51 and the refused probes a u32 under tag 52, each absent when it is none, so
    a row with no streak and a row an earlier build wrote read as none refused, no
    probe refused and no probe time. Catches a streak lost or changed on the way
    through a row, and a change of the bytes an earlier build reads."""
    var node = _bare_node()
    node.state.starts = StartStreak(
        failed=4, probes=2, next_probe=Optional[StoreTime](StoreTime(8_000_000_009))
    )
    var row = _node_row(node)
    assert_true(decode_node(row) == node, "reads back")
    assert_true(_is(_field_of(row, 50), be_u32(4)), "tag 50")
    assert_true(_is(_field_of(row, 51), _time(8, 9)), "tag 51")
    assert_true(_is(_field_of(row, 52), be_u32(2)), "tag 52")

    node.state.starts = StartStreak(failed=1, probes=0, next_probe=None)
    var partial = _node_row(node)
    assert_false(_has(partial, 51), "no probe time")
    assert_false(_has(partial, 52), "no probes refused")
    assert_true(decode_node(partial) == node, "a partial streak reads back")

    var bare = _node_row(_bare_node())
    assert_false(_has(bare, 50), "bare, tag 50")
    assert_false(_has(bare, 51), "bare, tag 51")
    assert_false(_has(bare, 52), "bare, tag 52")
    assert_true(
        decode_node(_required_only()).state.starts == StartStreak.default(),
        "a row from before the streak",
    )


def main() raises:
    test_the_agent_process_is_optional_and_additive()
    test_the_agent_version_is_optional_and_additive()
    test_a_version_another_epoch_wrote_reads_as_none()
    test_the_swap_size_is_optional_and_additive()
    test_a_swap_size_another_epoch_wrote_reads_as_none()
    test_the_agent_start_time_is_optional_and_additive()
    test_an_agent_start_time_another_epoch_wrote_reads_as_none()
    test_the_silence_limit_is_optional_and_additive()
    test_a_silence_limit_another_epoch_wrote_reads_as_none()
    test_the_orphans_read_back_as_written_and_their_layout_is_pinned()
    test_the_start_streak_reads_back_as_written_and_its_layout_is_pinned()
    print("test_codec_node_fields_epochs: PASS")
