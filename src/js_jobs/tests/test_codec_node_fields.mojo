# =============================================================================
# test_codec_node_fields.mojo: the node row codec, first part: round trips with
# every field set and with none of the optional ones, the layout byte for byte,
# the optional markers, the defaults of a row that holds only the required
# fields, a marker with nothing after it, the fields a later build adds and the
# required fields.
#
# The port of the first tests of crates/js-jobs/src/codec/node_fields_tests.rs
# (`a_node_reads_back_as_written`, `each_phase_is_written_as_its_wire_text`,
# `the_node_layout_is_pinned`, `the_optional_markers_are_written_only_when_set`,
# `a_row_with_only_the_required_fields_reads_as_the_defaults`,
# `a_marker_alone_reads_as_zeros`, `a_node_row_is_additive`,
# `a_required_field_the_row_lacks_is_refused`). The malformed values are in
# test_codec_node_fields_errors.mojo and the epoch-gated and counted fields in
# test_codec_node_fields_epochs.mojo.
#
# Differences from the Rust tests:
# - Tags are written as numbers, not through the tag constants.
# - A time is a count of nanoseconds in a `UInt64` (`Duration::new(10, 5)` is
#   `StoreTime(10_000_000_005)`).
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


def _reads_back(node: NodeRecord, what: String) raises:
    var back = decode_node(_node_row(node))
    assert_true(back == node, what)


def test_a_node_reads_back_as_written() raises:
    """A record with every field set, one with none of the optional ones, a beat
    without a sequence, a load without a CPU limit and each phase read back as
    written. Catches a field written and not read back (or read into another)."""
    var full = _full_node()
    _reads_back(full, "full")
    var bare = _bare_node()
    _reads_back(bare, "bare")

    var no_seq = full.copy()
    no_seq.last_beat = Optional[AppliedBeat](AppliedBeat(epoch=9, seq=None))
    _reads_back(no_seq, "a beat without a sequence")

    var unlimited = full.copy()
    var reading = _load()
    reading.actions_cpu_limited = False
    unlimited.state.load = Optional[LoadReading](reading^)
    _reads_back(unlimited, "a load without a CPU limit")

    var phases = List[Phase]()
    phases.append(Phase.Serving)
    phases.append(Phase.Preparing)
    phases.append(Phase.Restoring)
    phases.append(Phase.MemoryPressure)
    phases.append(Phase.Draining)
    phases.append(Phase.Quarantined)
    phases.append(Phase.Tainted)
    for i in range(len(phases)):
        var node = bare.copy()
        node.state.phase = phases[i]
        _reads_back(node, "phase " + String(phases[i].name()))


def test_each_phase_is_written_as_its_wire_text() raises:
    """Each phase is pinned by its text under tag 6, and a bare record writes
    only the always-present fields. Catches a change of the bytes an earlier
    build reads, a phase stored as anything but its wire text, and a field
    written for a record that does not hold it."""
    var names = List[String]()
    names.append("serving")
    names.append("preparing")
    names.append("restoring")
    names.append("memory-pressure")
    names.append("draining")
    names.append("quarantined")
    names.append("tainted")
    var phases = List[Phase]()
    phases.append(Phase.Serving)
    phases.append(Phase.Preparing)
    phases.append(Phase.Restoring)
    phases.append(Phase.MemoryPressure)
    phases.append(Phase.Draining)
    phases.append(Phase.Quarantined)
    phases.append(Phase.Tainted)
    for i in range(len(phases)):
        var node = _bare_node()
        node.state.phase = phases[i]
        assert_true(_is(_field_of(_node_row(node), 6), _text(names[i])), names[i])
    var fields = List[_Fld]()
    _push(fields, 1, _text("host-b"))
    _push(fields, 2, _number(1))
    _push(fields, 4, _text("pool-2"))
    _push(fields, 5, _time(2, 0))
    _push(fields, 6, _text("serving"))
    _push(fields, 7, List[UInt8]())
    _push(fields, 12, List[UInt8]())
    assert_true(_node_row(_bare_node()) == _literal_row(fields), "the bare row")


def _shape_fields(
    mut fields: List[_Fld],
    marker: Int,
    cpu: UInt64,
    mem: UInt64,
    gpus: UInt64,
    gpu_class: String,
    disk: UInt64,
    caps: List[UInt8],
):
    _push(fields, marker, List[UInt8]())
    _push(fields, marker + 1, _number(cpu))
    _push(fields, marker + 2, _number(mem))
    _push(fields, marker + 3, _number(gpus))
    _push(fields, marker + 4, _text(gpu_class))
    _push(fields, marker + 5, _number(disk))
    _push(fields, marker + 6, caps)


def test_the_node_layout_is_pinned() raises:
    """A record with every field set is written as this literal row (numeric
    tags, in tag order) and the literal row reads back as the record. Catches a
    change of the bytes an earlier build reads."""
    var fields = List[_Fld]()
    _push(fields, 1, _text("host-a"))
    _push(fields, 2, _number(3))
    _push(fields, 3, _fill(7, 32))
    _push(fields, 4, _text("pool-1"))
    _push(fields, 5, _time(10, 5))
    _push(fields, 6, _text("draining"))
    _push(
        fields,
        7,
        _framed(
            [_text("os"), _text("linux"), _text("rack"), _text("r1")]
        ),
    )
    _push(fields, 8, List[UInt8]())
    _push(fields, 9, List[UInt8]())
    _push(fields, 10, _number(3))
    _push(fields, 11, _number(12))
    _push(
        fields,
        12,
        _f4(_text("job-1"), be_u32(1), _text("job-2"), be_u32(2)),
    )
    _push(fields, 13, _text("proc-9"))
    _push(fields, 14, _cat(_number(3), _text("2.0.1")))
    _push(fields, 17, _cat(_number(3), _number(UInt64(32) << 30)))
    _push(fields, 18, _cat(_number(3), _number(1_700_000_000)))
    _shape_fields(fields, 20, 2000, 4096, 2, "a100", 9, _f2(_text("zone"), _text("a")))
    _shape_fields(
        fields,
        30,
        4000,
        8192,
        1,
        "h100",
        7,
        _f4(_text("kind"), _text("big"), _text("zone"), _text("b")),
    )
    _push(fields, 40, List[UInt8]())
    _push(fields, 41, _number(41))
    _push(fields, 42, _number(42))
    _push(fields, 43, _number(43))
    _push(fields, 44, _number(44))
    _push(fields, 45, _number(45))
    _push(fields, 46, List[UInt8]())
    _push(fields, 77, _b(1, 2, 3))
    var literal = _literal_row(fields)
    var full = _full_node()
    assert_equal(literal[0], FORMAT)
    assert_true(_node_row(full) == literal, "the record writes the literal row")
    assert_true(decode_node(literal) == full, "the literal row reads as the record")


def test_the_optional_markers_are_written_only_when_set() raises:
    """A load without its CPU-limit marker, a marker written for an unlimited
    load, and the two listing flags written when they hold their defaults are
    each absent. Catches a marker written for a default."""
    var node = _full_node()
    var reading = _load()
    reading.actions_cpu_limited = False
    node.state.load = Optional[LoadReading](reading^)
    node.state.first_listing_pending = False
    node.state.last_listing_clean = True
    var row = _node_row(node)
    assert_false(_has(row, 8), "tag 8")
    assert_false(_has(row, 9), "tag 9")
    assert_false(_has(row, 46), "tag 46")
    assert_true(_is(_field_of(row, 40), List[UInt8]()), "the load marker")
    var bare = _node_row(_bare_node())
    assert_false(_has(bare, 40), "no load")
    assert_false(_has(bare, 20), "no claim")
    assert_false(_has(bare, 30), "no shape")


def test_a_row_with_only_the_required_fields_reads_as_the_defaults() raises:
    """A row holding only the required fields reads with no session, shape,
    labels, load, beat, missed container, agent process or agent version, the
    phase quarantined, the first listing applied and the last listing clean.
    Catches a default that is anything else."""
    var read = decode_node(_required_only())
    var expected = _bare_node()
    expected.host = HostId.new("host-c")
    expected.epoch = 5
    expected.pool = "pool-3"
    expected.state.phase = Phase.Quarantined
    expected.heard_at = _at(6)
    assert_true(read == expected, "the defaults")


def test_a_marker_alone_reads_as_zeros() raises:
    """A shape marker alone is a zero shape with no capabilities, a load marker
    alone is a zero load, and a shape with a class but no GPU count is refused.
    Catches a marker with no fields after it read as a failure or as something
    but zeros."""
    var base = _required_only()
    var read = decode_node(_with(_with(base, 20, List[UInt8]()), 40, List[UInt8]()))
    var zero = Shape(Resources.new(0, 0, 0, None), TextMap())
    assert_true(Bool(read.claim) and read.claim.value() == zero, "a zero claim")
    assert_false(Bool(read.shape), "no shape")
    assert_true(
        Bool(read.state.load) and read.state.load.value() == LoadReading.default(),
        "a zero load",
    )
    var class_only = _with(_with(base, 30, List[UInt8]()), 34, _text("a100"))
    _expect(_err(class_only), DecodeError.bad_value(33), "a class but no GPUs")


def test_a_node_row_is_additive() raises:
    """An unknown tag is carried and written back with the same bytes, an unknown
    phase reads quarantined and a later format byte is Newer. Catches a later
    build's field dropped on a rewrite, a phase this build does not know read as
    serving, and a row of a later format taken for this one's."""
    var row = _with(_node_row(_bare_node()), 99, _b(4, 5, 6))
    var read = decode_node(row)
    var carried = Carried()
    carried.insert(99, _b(4, 5, 6))
    assert_true(read.carried == carried, "the unknown tag is carried")
    var rewritten = _node_row(read)
    assert_true(rewritten == row, "the rewrite is not the row it read")
    assert_true(_is(_field_of(rewritten, 99), _b(4, 5, 6)), "tag 99")

    var unknown = _with(_node_row(_bare_node()), 6, _text("hovering"))
    assert_true(decode_node(unknown).state.phase == Phase.Quarantined, "unknown phase")
    var later = List[UInt8]()
    later.append(_LATER_FORMAT)
    _expect(_err(later), DecodeError.newer(), "a later format")


def test_a_required_field_the_row_lacks_is_refused() raises:
    """Each of the host, epoch, pool and time heard is the error that names it,
    and a beat sequence without its epoch is refused. Catches a row missing a
    required field taken for a node."""
    var row = _node_row(_full_node())
    var tags = List[Int]()
    tags.append(1)
    tags.append(2)
    tags.append(4)
    tags.append(5)
    for i in range(len(tags)):
        _expect(
            _err(_without(row, tags[i])),
            DecodeError.missing(UInt16(tags[i])),
            "without field " + String(tags[i]),
        )
    _expect(_err(_without(row, 10)), DecodeError.missing(10), "a sequence without an epoch")
    _expect(_err(List[UInt8]()), DecodeError.empty(), "no bytes")


def main() raises:
    test_a_node_reads_back_as_written()
    test_each_phase_is_written_as_its_wire_text()
    test_the_node_layout_is_pinned()
    test_the_optional_markers_are_written_only_when_set()
    test_a_row_with_only_the_required_fields_reads_as_the_defaults()
    test_a_marker_alone_reads_as_zeros()
    test_a_node_row_is_additive()
    test_a_required_field_the_row_lacks_is_refused()
    print("test_codec_node_fields: PASS")
