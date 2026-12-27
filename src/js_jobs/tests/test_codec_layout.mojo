# =============================================================================
# test_codec_layout.mojo: the layout of the rows, pinned byte for byte.
#
# The port of crates/js-jobs/src/codec_layout_tests.rs
# (`the_layout_is_pinned_byte_for_byte`): the rows of a full job, of an
# allocation of a shape, of the whole host, with host ports and waiting to
# prepare, written out here with literal tags and codes, independent of the
# codec's constants and of its tag modules, so a renumbering done consistently
# in the encoder and the decoder still fails.
#
# Differences from the Rust test:
# - The full job is `plain_job()` of js_jobs.codec.fixtures (the job of
#   `rootfs_fields::tests::plain_job` in Rust).
# - A time is a count of nanoseconds, so the times written here are the whole
#   seconds the Rust test writes.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import (
    Carried,
    Fields,
    Writer,
    be_i32,
    be_u16,
    be_u32,
    be_u64,
)
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import (
    allocation,
    at,
    bare_job,
    plain_job,
    shape,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record import Booked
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


def _rep(text: String, count: Int) -> String:
    """`text` repeated `count` times."""
    var out = String("")
    for _ in range(count):
        out += text
    return out^


def _words(a: UInt64, b: UInt64, c: UInt64, d: UInt64) -> List[UInt8]:
    """Four 64-bit numbers, one after the other."""
    var out = be_u64(a)
    out.extend(Span(be_u64(b)))
    out.extend(Span(be_u64(c)))
    out.extend(Span(be_u64(d)))
    return out^


def _row_matches(
    written: List[UInt8], literal: List[UInt8], what: String
) raises:
    """Raises unless `written` is `literal` byte for byte."""
    if written != literal:
        raise Error(
            what
            + ": the row is not the literal row ("
            + String(len(written))
            + " bytes written, "
            + String(len(literal))
            + " expected)"
        )


def _full_job_row() -> List[_Fld]:
    """The literal row of `plain_job()`: the fields of the full job but the
    rootfs ones (tags 54 to 58), which the rootfs tests pin."""
    var until = _cat(_b(1), _seconds(8))
    var bars = _f4(_text("host-b"), until, _text("host-c"), _b(2))
    var f = List[_Fld]()
    f.append(_Fld(1, _text("full-1")))
    f.append(_Fld(2, _text("team/app:1@sha256:" + _rep("a", 64))))
    f.append(_Fld(3, _f1(_text("run"))))
    f.append(_Fld(4, _f2(_text("--fast"), _text("--seed=7"))))
    f.append(_Fld(5, _f4(_text("LEVEL"), _text("2"), _text("MODE"), _text("test"))))
    f.append(_Fld(7, be_u64(2000)))
    f.append(_Fld(8, be_u64(UInt64(1) << 30)))
    f.append(_Fld(9, be_u64(1)))
    f.append(_Fld(10, _text("accel-a")))
    f.append(_Fld(11, be_u64(UInt64(1) << 32)))
    f.append(_Fld(12, _text("linux")))
    f.append(_Fld(13, _text("x86_64")))
    f.append(_Fld(14, _b(0)))
    f.append(_Fld(15, _f2(_text("driver"), _text("550"))))
    f.append(_Fld(16, be_u64(600)))
    f.append(_Fld(17, _b(1)))
    f.append(_Fld(18, _b(0x1F, 0x90, 0, 80)))
    f.append(_Fld(19, _f2(_text("inputs/upload"), _text("upload-target"))))
    f.append(
        _Fld(
            20,
            _f4(
                _text("jobscheduler.dev/run"),
                _text("run-1"),
                _text("team"),
                _text("infra"),
            ),
        )
    )
    f.append(_Fld(21, be_i32(-4)))
    f.append(_Fld(22, _b(3)))
    f.append(_Fld(23, _seconds(1)))
    f.append(_Fld(24, _seconds(2)))
    f.append(_Fld(25, _seconds(3)))
    f.append(_Fld(26, _seconds(4)))
    f.append(_Fld(27, _text("host-a")))
    f.append(_Fld(28, _b(1)))
    f.append(_Fld(29, _seconds(5)))
    f.append(_Fld(30, _seconds(6)))
    f.append(_Fld(31, _b(1)))
    f.append(_Fld(32, be_i32(-9)))
    f.append(_Fld(33, _text("out")))
    f.append(_Fld(34, _text("err")))
    f.append(_Fld(35, _b(1)))
    f.append(_Fld(36, _seconds(1)))
    f.append(_Fld(37, _seconds(2)))
    f.append(_Fld(38, _seconds(3)))
    f.append(_Fld(39, _seconds(4)))
    f.append(_Fld(40, _cat(_seconds(7), be_u64(4096))))
    f.append(_Fld(41, _seconds(7)))
    f.append(_Fld(42, _text("ci-1")))
    f.append(_Fld(43, _words(2_621_440, 100, 1, 2)))
    f.append(_Fld(45, be_u32(2)))
    f.append(_Fld(46, bars^))
    f.append(_Fld(59, _f3(_text("host-d"), _text("host-a"), _text("host-d"))))
    f.append(_Fld(63, _f2(_text("host-e"), _text("host-a"))))
    var cpu = _b(0, 2)
    cpu.extend(Span(be_u64(5_500_000)))
    cpu.extend(Span(_b(1)))
    cpu.extend(Span(_b(0, 0, 0, 16, 0, 40)))
    f.append(_Fld(64, cpu^))
    var memory = _b(0, 4)
    memory.extend(Span(be_u64(9_500_000)))
    memory.extend(Span(_b(1)))
    memory.extend(Span(_b(0, 0, 1, 0, 0, 0, 0, 7)))
    f.append(_Fld(65, memory^))
    f.append(
        _Fld(66, _text("root//crates/js-sched:js-sched rust_compile build"))
    )
    f.append(_Fld(67, _f3(be_u32(3), _seconds(5), _seconds(60))))
    f.append(_Fld(82, _f2(_text("host-f"), _text("host-a"))))
    return f^


def _shared_fields() -> List[_Fld]:
    """The fields of the allocation of a shape: job, id, host, the four
    resources, step 2 (freed), created at 1 s, freed at 2 s, end reason 0."""
    var f = List[_Fld]()
    f.append(_Fld(1, _text("full-1")))
    f.append(_Fld(2, _rep_bytes(7, 16)))
    f.append(_Fld(3, _text("host-a")))
    f.append(_Fld(5, be_u64(1)))
    f.append(_Fld(6, be_u64(2)))
    f.append(_Fld(7, be_u64(3)))
    f.append(_Fld(8, be_u64(4)))
    f.append(_Fld(9, _b(2)))
    f.append(_Fld(10, _seconds(1)))
    f.append(_Fld(11, _seconds(2)))
    f.append(_Fld(12, _b(0)))
    return f^


def _whole_fields() -> List[_Fld]:
    """The fields of the allocation of the whole host: the same but the empty
    marker 4 in place of the four resources."""
    var f = List[_Fld]()
    f.append(_Fld(1, _text("full-1")))
    f.append(_Fld(2, _rep_bytes(7, 16)))
    f.append(_Fld(3, _text("host-a")))
    f.append(_Fld(4, List[UInt8]()))
    f.append(_Fld(9, _b(2)))
    f.append(_Fld(10, _seconds(1)))
    f.append(_Fld(11, _seconds(2)))
    f.append(_Fld(12, _b(0)))
    return f^


def _rep_bytes(value: Int, count: Int) -> List[UInt8]:
    """`count` bytes of `value`."""
    var out = List[UInt8]()
    for _ in range(count):
        out.append(UInt8(value))
    return out^


def test_the_layout_is_pinned_byte_for_byte() raises:
    """The row of a full job, the rows of an allocation of a shape, of the whole
    host, with host ports and waiting to prepare, and the fields a bare job
    leaves out are exactly the literal rows, and the literal rows read back as
    the records. Catches a change to the bytes of a row: the format byte, a
    tag's number, the tag order, the width of a tag, a length or a time, or the
    framing of a list or map."""
    var job = _literal_row(_full_job_row())
    var full = plain_job()
    _row_matches(_job_row(full), job, "the full job")
    assert_true(decode_job(job) == full, "the literal job row reads back")

    var shared = _literal_row(_shared_fields())
    _row_matches(_allocation_row(allocation(shape())), shared, "a shape")
    assert_true(
        decode_allocation(shared) == allocation(shape()),
        "the literal allocation row reads back",
    )

    var whole = _literal_row(_whole_fields())
    _row_matches(
        _allocation_row(allocation(Booked.whole_host())), whole, "the whole host"
    )

    var ported = allocation(shape())
    ported.host_ports = List[UInt16]()
    ported.host_ports.append(80)
    ported.host_ports.append(8080)
    var ported_fields = _shared_fields()
    ported_fields.append(_Fld(13, _b(0, 80, 0x1F, 0x90)))
    var ported_row = _literal_row(ported_fields)
    _row_matches(_allocation_row(ported), ported_row, "with host ports")
    assert_true(decode_allocation(ported_row) == ported, "host ports read back")

    var waiting = allocation(Booked.whole_host())
    waiting.prepare_deadline = Optional[StoreTime](at(9))
    waiting.wall_limit_secs = Optional[UInt64](1800)
    var waiting_fields = _whole_fields()
    waiting_fields.append(_Fld(14, _seconds(9)))
    waiting_fields.append(_Fld(15, be_u64(1800)))
    var waiting_row = _literal_row(waiting_fields)
    _row_matches(_allocation_row(waiting), waiting_row, "waiting to prepare")
    assert_true(decode_allocation(waiting_row) == waiting, "waiting reads back")

    var bare = _job_row(bare_job())
    assert_true(
        _is(_field_of(bare, 18), List[UInt8]()),
        "an empty list is written empty",
    )
    assert_false_of(_field_of(bare, 24), "None is not written")
    assert_false_of(_field_of(bare, 45), "a count of zero is not written")
    assert_false_of(_field_of(bare, 46), "no bars are not written")
    assert_true(
        _is(_field_of(bare, 6), List[UInt8]()), "a marker is empty"
    )
    var result_tags = List[Int]()
    for tag in range(31, 41):
        result_tags.append(tag)
    result_tags.append(43)
    result_tags.append(58)
    for i in range(len(result_tags)):
        assert_false_of(
            _field_of(bare, result_tags[i]),
            "a job with no result has no field " + String(result_tags[i]),
        )


def assert_false_of(found: Optional[List[UInt8]], what: String) raises:
    """Raises unless `found` is nothing."""
    if found:
        raise Error(what + ": the field is written")


def main() raises:
    test_the_layout_is_pinned_byte_for_byte()
    print("test_codec_layout: PASS")
