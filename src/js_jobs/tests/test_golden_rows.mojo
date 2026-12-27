# =============================================================================
# test_golden_rows.mojo: job rows an older build wrote, which this build must
# still read.
#
# The two rows are the files `golden/job-before-network.bin` and
# `golden/job-before-results.bin` (the files of `crates/js-jobs/tests/golden`,
# which this package's BUCK file names in `test_data`, so the directory is in the
# test's current directory as `golden`; its README.md lists the fields of both).
# Once a release has written rows, a golden file is never rewritten.
#
# The port of what the Rust suite checks of them:
# `a_row_without_the_newest_tag_reads_with_defaults` (crates/js-jobs/src/suite/
# rows.rs) and `a_job_without_a_result_decodes` (src/suite/retention.rs), as far
# as they decode the row and need no job store.
#
# Differences from the Rust checks:
# - The Rust checks put the rows into a store and read them with `get_job`; here
#   `decode_job` reads the bytes. What needs the store (placing the golden-1 job
#   and ending the golden-2 job again, which must not change it) is in the
#   job store suite, not here.
# - Added here: the raw fields of each file are the table of the README, byte
#   for byte, and a row that is read and written again reads back unchanged and
#   carries no field.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import HostId, ImageDigestRef, JobId, Labels, Resources
from js_jobs.codec.core import Carried, Fields, Writer, be_i32, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import at
from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.files import JobFiles
from js_jobs.queue import QueueTrail
from js_jobs.record import Constraints, Needs
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result_ops import sweep
from js_jobs.states import JobState, NetworkPolicy

# Where the BUCK file puts the goldens, from the test's current directory.
comptime _BEFORE_NETWORK = "golden/job-before-network.bin"
comptime _BEFORE_RESULTS = "golden/job-before-results.bin"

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


def _golden(path: String) raises -> List[UInt8]:
    """The bytes of the golden file `path`."""
    var bytes = Path(path).read_bytes()
    if len(bytes) == 0:
        raise Error(path + " is empty")
    return bytes^


def _rep(text: String, count: Int) -> String:
    """`text` repeated `count` times."""
    var out = String("")
    for _ in range(count):
        out += text
    return out^


def _expect_fields(
    row: List[UInt8], expected: List[_Fld], what: String
) raises:
    """Raises unless the fields of `row` are exactly `expected`: the same tags
    and the same bytes."""
    var fields = Fields.parse(row, _NEWEST_JOB)
    assert_equal(Int(fields.format), 1, what + ": the format byte")
    var tags = fields.tags()
    assert_equal(len(tags), len(expected), what + ": the number of fields")
    for i in range(len(expected)):
        assert_equal(
            Int(tags[i]), expected[i].tag, what + ": field " + String(i) + " tag"
        )
        var value = fields.get_raw(tags[i])
        assert_true(
            _is(value, expected[i].value),
            what + ": the bytes of field " + String(expected[i].tag),
        )


def _common_fields(id: String, digit: String, mut f: List[_Fld]):
    """The fields both goldens hold up to the wall limit: id, image, command,
    args, env, cpu millis, memory bytes, accelerators, disk bytes, capabilities
    and wall limit."""
    f.append(_Fld(1, _text(id)))
    f.append(_Fld(2, _text("team/app:1@sha256:" + _rep(digit, 64))))
    f.append(_Fld(3, _f1(_text("run"))))
    f.append(_Fld(4, List[UInt8]()))
    f.append(_Fld(5, List[UInt8]()))
    f.append(_Fld(7, be_u64(1000)))
    f.append(_Fld(8, be_u64(UInt64(1) << 30)))
    f.append(_Fld(9, be_u64(0)))
    f.append(_Fld(11, be_u64(0)))
    f.append(_Fld(15, List[UInt8]()))
    f.append(_Fld(16, be_u64(600)))


def test_the_fields_of_each_golden_are_the_table_of_its_readme() raises:
    """Each file holds the fields its README lists, with the bytes the table
    gives: the older job has no network, ports, files or retention end, the
    ended one no result and no retention end. Catches a golden file rewritten
    or replaced by another, which would stop the test of what an older build
    wrote from testing it."""
    var before_network = List[_Fld]()
    _common_fields("golden-1", "c", before_network)
    before_network.append(_Fld(20, List[UInt8]()))
    before_network.append(_Fld(21, be_i32(3)))
    before_network.append(_Fld(22, _b(0)))
    before_network.append(_Fld(23, _seconds(5)))
    before_network.append(_Fld(28, _b(0)))
    _expect_fields(_golden(_BEFORE_NETWORK), before_network, "before the network")

    var before_results = List[_Fld]()
    _common_fields("golden-2", "d", before_results)
    before_results.append(_Fld(17, _b(0)))
    before_results.append(_Fld(18, List[UInt8]()))
    before_results.append(_Fld(19, List[UInt8]()))
    before_results.append(_Fld(20, List[UInt8]()))
    before_results.append(_Fld(21, be_i32(0)))
    before_results.append(_Fld(22, _b(4)))
    before_results.append(_Fld(23, _seconds(5)))
    before_results.append(_Fld(24, _seconds(6)))
    before_results.append(_Fld(25, _seconds(7)))
    before_results.append(_Fld(26, _seconds(8)))
    before_results.append(_Fld(27, _text("host-a")))
    before_results.append(_Fld(28, _b(0)))
    _expect_fields(_golden(_BEFORE_RESULTS), before_results, "before the results")


def test_a_row_without_the_newest_tag_reads_with_defaults() raises:
    """The job row written before the network policy, the ports and the files
    reads with their defaults (no network, no ports, no files, no retention
    end, no client), as a job that was never prepared, with no queue status,
    no layers, mounts or host ports, and every field it holds as written.
    Catches a row of an older build that is refused, or a field it lacks that is
    not read as its default."""
    var job = decode_job(_golden(_BEFORE_NETWORK))
    assert_true(job.spec.network == NetworkPolicy.Nothing, "network none")
    assert_equal(len(job.spec.ports), 0, "no ports")
    assert_true(
        job.spec.files == JobFiles(), "no files, as an empty set of contents"
    )
    assert_false(Bool(job.retention_ends), "no retention end")
    assert_false(Bool(job.client), "no client")
    assert_equal(Int(job.failed_prepares), 0, "no failed prepares")
    assert_equal(len(job.prepare_bars), 0, "no prepare bars")
    assert_true(
        job.queue == QueueTrail(), "no queue status, attempt or event"
    )
    assert_equal(len(job.spec.layers), 0, "no layers")
    assert_equal(len(job.spec.mounts), 0, "no mounts")
    assert_equal(len(job.spec.host_ports), 0, "no host ports")
    assert_false(Bool(job.start_failure_detail), "no start failure detail")

    assert_true(job.id == JobId.parse("golden-1"), "the id")
    var image = ImageDigestRef.parse("team/app:1@sha256:" + _rep("c", 64))
    assert_true(Bool(job.spec.image), "an image")
    assert_true(job.spec.image.value() == image, "the image")
    assert_equal(len(job.spec.command), 1, "one word of command")
    assert_equal(job.spec.command[0], "run", "the command")
    assert_equal(len(job.spec.args), 0, "no args")
    assert_equal(len(job.spec.env), 0, "no env")
    assert_true(
        job.spec.needs == Needs.shape(Resources.new(1000, UInt64(1) << 30, 0, None)),
        "a shape of one CPU and a GiB",
    )
    assert_true(job.spec.constraints == Constraints.default(), "no constraints")
    assert_equal(Int(job.spec.wall_limit_secs), 600, "the wall limit")
    assert_true(job.spec.labels == Labels.default(), "no labels")
    assert_equal(Int(job.priority), 3, "the priority")
    assert_true(job.state == JobState.Queued, "queued")
    assert_true(job.submitted_at == at(5), "submitted at 5 s")
    assert_false(job.cancel_requested, "no cancel")
    assert_false(Bool(job.result), "no result")
    assert_equal(len(job.carried), 0, "no field is carried")

    var again = decode_job(encode_job(job))
    assert_true(again == job, "the row written again reads back unchanged")
    assert_equal(len(again.carried), 0, "nothing is carried after a rewrite")


def test_a_job_without_a_result_decodes() raises:
    """The job row written before results were stored reads as an ended job
    with no result and no retention end, and so does the queued row of the
    older build; neither is ever swept. Catches a row from before results that
    is refused, read with a result or a retention end, or swept."""
    var ended = decode_job(_golden(_BEFORE_RESULTS))
    assert_true(ended.id == JobId.parse("golden-2"), "the id")
    assert_true(ended.state == JobState.Succeeded, "succeeded")
    assert_true(Bool(ended.placed_at) and ended.placed_at.value() == at(6), "placed at 6 s")
    assert_true(Bool(ended.started_at) and ended.started_at.value() == at(7), "started at 7 s")
    assert_true(Bool(ended.ended_at) and ended.ended_at.value() == at(8), "ended at 8 s")
    assert_true(
        Bool(ended.host) and ended.host.value() == HostId.new("host-a"),
        "on host-a",
    )
    assert_false(Bool(ended.result), "no result")
    assert_false(Bool(ended.retention_ends), "no retention end")
    assert_true(ended.spec.network == NetworkPolicy.Nothing, "network none")
    assert_equal(len(ended.spec.ports), 0, "no ports")
    assert_equal(Int(ended.priority), 0, "priority 0")
    assert_equal(len(ended.carried), 0, "no field is carried")

    var queued = decode_job(_golden(_BEFORE_NETWORK))
    assert_false(Bool(queued.result), "a queued row has no result")
    assert_false(Bool(queued.retention_ends), "a queued row has no retention end")

    var jobs = List[JobRecord]()
    jobs.append(ended.copy())
    jobs.append(queued^)
    assert_equal(
        len(sweep(jobs, StoreTime(UInt64.MAX))),
        0,
        "a job with no retention end was swept",
    )

    var again = decode_job(encode_job(ended))
    assert_true(again == ended, "the row written again reads back unchanged")


def main() raises:
    test_the_fields_of_each_golden_are_the_table_of_its_readme()
    test_a_row_without_the_newest_tag_reads_with_defaults()
    test_a_job_without_a_result_decodes()
    print("test_golden_rows: PASS")
