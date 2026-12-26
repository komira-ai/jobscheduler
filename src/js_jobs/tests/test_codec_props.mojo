# =============================================================================
# test_codec_props.mojo: the row encoding over a fixed set of records, and a
# table of malformed rows that each name the error they raise.
#
# The port of the fixed-input half of crates/js-jobs/src/codec_props.rs:
# `a_generated_job_reads_back_as_written`,
# `a_generated_allocation_reads_back_as_written`,
# `a_malformed_job_row_raises_the_error_that_names_what_is_wrong`,
# `a_malformed_allocation_row_raises_the_error_that_names_what_is_wrong`,
# `the_rows_module_reads_and_writes_what_the_codec_does` and
# `the_fixtures_the_generators_share_read_back`. The edited-row and arbitrary
# byte properties are in test_codec_props_sweep.mojo, the queue, attempt and
# prediction cases in test_codec_props_trails.mojo.
#
# Differences from the Rust tests:
# - The proptest generators are replaced by fixed records: the full job and the
#   bare job with one thing varied at a time (the extremes of every number, text
#   of several scripts, every state, class, result reason and file form).
# - Tags are written as numbers.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import ExecMode
from js_jobs.class_ import JobClass
from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import Carried, FORMAT, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import (
    allocation,
    at,
    bare_job,
    full_job,
    full_result,
    full_spec,
    shape,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record import Booked, Needs
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.rows import (
    decode_allocation_row,
    decode_job_row,
    encode_allocation_row,
    encode_job_row,
)
from js_jobs.states import (
    AllocationStep,
    EndReason,
    JobState,
    LostCause,
    NetworkPolicy,
    ResultReason,
    SizedFrom,
    StartFailure,
)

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


def _states() -> List[JobState]:
    """Every state of a job."""
    var out = List[JobState]()
    out.append(JobState.Queued)
    out.append(JobState.Placed)
    out.append(JobState.Starting)
    out.append(JobState.Running)
    out.append(JobState.Succeeded)
    out.append(JobState.Failed)
    out.append(JobState.Cancelled)
    out.append(JobState.Lost)
    out.append(JobState.failed_to_start(StartFailure.NoCapacity))
    out.append(JobState.failed_to_start(StartFailure.StartTimeout))
    out.append(JobState.failed_to_start(StartFailure.ExclusiveNotReady))
    out.append(JobState.failed_to_start(StartFailure.AgentRefused))
    out.append(JobState.failed_to_start(StartFailure.InputUnavailable))
    return out^


def _jobs() -> List[JobRecord]:
    """Jobs that vary what the codec varies: the extremes of every number,
    text of several scripts and the empty text, every state, class and result
    reason, both forms of the files, a job of layers alone."""
    var out = List[JobRecord]()
    out.append(full_job())
    out.append(bare_job())

    var low = full_job()
    low.priority = Int32.MIN
    low.submitted_at = StoreTime(0)
    low.failed_prepares = UInt32.MAX
    low.retry_memory_bytes = Optional[UInt64](UInt64.MAX)
    low.spec.wall_limit_secs = UInt64.MAX
    out.append(low^)

    var high = bare_job()
    high.priority = Int32.MAX
    high.submitted_at = StoreTime(UInt64.MAX)
    high.placed_at = Optional[StoreTime](StoreTime(UInt64.MAX))
    high.started_at = Optional[StoreTime](StoreTime(1))
    high.ended_at = Optional[StoreTime](StoreTime(UInt64.MAX))
    high.spec.wall_limit_secs = 0
    out.append(high^)

    var texts = full_job()
    texts.spec.command = List[String]()
    texts.spec.command.append(String("café"))
    texts.spec.command.append(String(""))
    texts.spec.command.append(String("€𝄞"))
    texts.spec.args = List[String]()
    texts.spec.args.append(String("--name=ü"))
    texts.start_failure_detail = Optional[String](String("ü input"))
    texts.result.value().stdout_tail = String("héllo\n")
    texts.result.value().stderr_tail = String("")
    texts.result.value().input_failure = Optional[String](String("€"))
    out.append(texts^)

    var states = _states()
    for i in range(len(states)):
        var job = full_job()
        job.state = states[i]
        out.append(job^)

    var whole = full_job()
    whole.spec.needs = Needs.whole_host()
    out.append(whole^)

    var no_exec = full_job()
    no_exec.spec.constraints.exec = None
    no_exec.spec.constraints.os = None
    no_exec.spec.constraints.arch = None
    out.append(no_exec^)

    var sandbox = full_job()
    sandbox.spec.constraints.exec = Optional[ExecMode](ExecMode.SandboxExec)
    sandbox.spec.network = NetworkPolicy.Open
    out.append(sandbox^)

    var imageless = full_job()
    imageless.spec.image = None
    out.append(imageless^)

    var digested = full_job()
    digested.spec.files = digested.spec.files.digested()
    out.append(digested^)

    for code in range(5):
        var classed = full_job()
        classed.class_ = JobClass.of_code(UInt8(code)).value()
        out.append(classed^)

    var lost = full_job()
    lost.state = JobState.Lost
    lost.lost_cause = Optional[LostCause](LostCause.HostSilent)
    out.append(lost^)

    var reasons = List[ResultReason]()
    reasons.append(ResultReason.Exit)
    reasons.append(ResultReason.WallLimit)
    reasons.append(ResultReason.Memory)
    reasons.append(ResultReason.Cancelled)
    reasons.append(ResultReason.InputFailed)
    reasons.append(ResultReason.HostMemory)
    for i in range(len(reasons)):
        var job = full_job()
        job.result.value().reason = reasons[i]
        job.result.value().exit_code = Optional[Int32](Int32.MIN)
        out.append(job^)
    return out^


def _allocations() -> List[AllocationRecord]:
    """Allocations that vary what the codec varies: both kinds of booking, the
    extremes of every number, every step, end reason and size origin, host ports
    from none to every one."""
    var out = List[AllocationRecord]()
    out.append(allocation(shape()))
    out.append(allocation(Booked.whole_host()))
    out.append(
        allocation(
            Booked.shape(UInt64.MAX, UInt64.MAX, UInt64.MAX, UInt64.MAX, UInt64.MAX)
        )
    )
    out.append(allocation(Booked.shape(0, 0, 0, 0, 0)))
    var steps = List[AllocationStep]()
    steps.append(AllocationStep.Booked)
    steps.append(AllocationStep.Releasing)
    steps.append(AllocationStep.Freed)
    for i in range(len(steps)):
        var record = allocation(shape())
        record.step = steps[i]
        record.freed_at = None
        record.end_reason = None
        out.append(record^)
    var ends = List[EndReason]()
    ends.append(EndReason.Exited)
    ends.append(EndReason.WallLimit)
    ends.append(EndReason.Memory)
    ends.append(EndReason.Cancelled)
    ends.append(EndReason.HostAbsent)
    ends.append(EndReason.FailedPrepare)
    ends.append(EndReason.StartTimeout)
    ends.append(EndReason.Refused)
    for i in range(len(ends)):
        var record = allocation(shape())
        record.end_reason = Optional[EndReason](ends[i])
        out.append(record^)
    var origins = List[SizedFrom]()
    origins.append(SizedFrom.Class)
    origins.append(SizedFrom.Fallback)
    origins.append(SizedFrom.Cold)
    origins.append(SizedFrom.OverCap)
    for i in range(len(origins)):
        var record = allocation(shape())
        record.sized_from = Optional[SizedFrom](origins[i])
        out.append(record^)
    var ported = allocation(shape())
    ported.host_ports = List[UInt16]()
    ported.host_ports.append(1)
    ported.host_ports.append(80)
    ported.host_ports.append(UInt16.MAX)
    out.append(ported^)
    var waiting = allocation(Booked.whole_host())
    waiting.prepare_deadline = Optional[StoreTime](StoreTime(UInt64.MAX))
    waiting.wall_limit_secs = Optional[UInt64](UInt64.MAX)
    out.append(waiting^)
    return out^


def test_a_generated_job_reads_back_as_written() raises:
    """Every job of the fixed set reads back as it was written. Catches a field
    written and not read back, or read into another field, for the extremes of
    every number, text of several scripts, every state, class and result
    reason, and both forms of the files."""
    var jobs = _jobs()
    for i in range(len(jobs)):
        var read = decode_job(_job_row(jobs[i]))
        assert_true(read == jobs[i], "job " + String(i) + " reads back")


def test_a_generated_allocation_reads_back_as_written() raises:
    """Every allocation of the fixed set reads back as it was written. Catches a
    field written and not read back, or read into another field, for both kinds
    of booking, the extremes of every number, every step, end reason and size
    origin, and host ports."""
    var allocations = _allocations()
    for i in range(len(allocations)):
        var read = decode_allocation(_allocation_row(allocations[i]))
        assert_true(read == allocations[i], "allocation " + String(i) + " reads back")


def _job_case(why: String, row: List[UInt8], error: DecodeError) raises:
    """Raises unless `row` is refused as a job with `error`."""
    _expect(_job_error(row), error, why)


def _allocation_case(why: String, row: List[UInt8], error: DecodeError) raises:
    """Raises unless `row` is refused as an allocation with `error`."""
    _expect(_allocation_error(row), error, why)


def _after(row: List[UInt8], tail: List[UInt8]) -> List[UInt8]:
    """`row` with `tail` after its last field."""
    return _cat(row, tail)


def test_a_malformed_job_row_raises_the_error_that_names_what_is_wrong() raises:
    """Each malformed job row (empty, a format byte of 0 or of a later build, a
    field cut at every place, a tag twice, a missing field, a value of the
    wrong width, text that is not UTF-8) raises the error that names it. Catches
    an error that is not the one that names what is wrong, or a malformed row
    read as a job."""
    var row = _job_row(full_job())
    var f = Int(FORMAT)
    _job_case("empty", List[UInt8](), DecodeError.empty())
    _job_case("format byte 0", _b(0), DecodeError.bad_format())
    _job_case("a newer format", _b(Int(_LATER_FORMAT)), DecodeError.newer())
    _job_case("the highest format", _b(255), DecodeError.newer())
    _job_case("half a tag", _b(f, 0), DecodeError.truncated())
    _job_case("a tag and no length", _b(f, 0, 1), DecodeError.truncated())
    _job_case("half a length", _b(f, 0, 1, 0, 0), DecodeError.truncated())
    _job_case(
        "a value cut short", _b(f, 0, 1, 0, 0, 0, 5, 97), DecodeError.truncated()
    )
    _job_case(
        "a length of u32::MAX",
        _b(f, 0, 1, 255, 255, 255, 255, 97),
        DecodeError.truncated(),
    )
    _job_case(
        "a length of u32::MAX and no value",
        _b(f, 0, 1, 255, 255, 255, 255),
        DecodeError.truncated(),
    )
    _job_case(
        "one byte after the last field",
        _after(row, _b(0)),
        DecodeError.truncated(),
    )
    _job_case(
        "a tag and no length after the last field",
        _after(row, _b(0, 99, 0, 0)),
        DecodeError.truncated(),
    )
    _job_case(
        "a value cut short after the last field",
        _after(row, _b(0, 99, 0, 0, 0, 5, 1)),
        DecodeError.truncated(),
    )
    var twice = List[_Fld]()
    twice.append(_Fld(1, _text("a")))
    twice.append(_Fld(1, _text("a")))
    _job_case("a tag twice", _literal_row(twice), DecodeError.duplicate_tag(1))
    _job_case("no fields", _b(f), DecodeError.missing(1))
    _job_case("no image", _without(row, 2), DecodeError.missing(2))
    _job_case("no state", _without(row, 22), DecodeError.missing(22))
    _job_case("an unknown state", _with(row, 22, _b(200)), DecodeError.newer())
    _job_case("an unknown network policy", _with(row, 17, _b(9)), DecodeError.newer())
    _job_case(
        "a priority of 3 bytes", _with(row, 21, _b(0, 0, 0)), DecodeError.bad_length(21)
    )
    _job_case(
        "a wall limit of 4 bytes",
        _with(row, 16, _b(0, 0, 0, 0)),
        DecodeError.bad_length(16),
    )
    _job_case("a state of 2 bytes", _with(row, 22, _b(0, 0)), DecodeError.bad_length(22))
    _job_case(
        "an operating system that is not UTF-8",
        _with(row, 12, _b(0xFF, 0xFE)),
        DecodeError.not_utf8(12),
    )
    _job_case(
        "a stdout tail that is not UTF-8",
        _with(row, 33, _b(0xC3, 0x28)),
        DecodeError.not_utf8(33),
    )
    _job_case("an id with a space", _with(row, 1, _text("a b")), DecodeError.bad_value(1))


def test_a_malformed_allocation_row_raises_the_error_that_names_what_is_wrong() raises:
    """Each malformed allocation row raises the error that names it. Catches an
    error that is not the one that names what is wrong, or a malformed row read
    as an allocation."""
    var row = _allocation_row(allocation(shape()))
    var f = Int(FORMAT)
    _allocation_case("empty", List[UInt8](), DecodeError.empty())
    _allocation_case("format byte 0", _b(0), DecodeError.bad_format())
    _allocation_case(
        "a newer format", _b(Int(_LATER_FORMAT), 0, 1), DecodeError.newer()
    )
    _allocation_case(
        "a length of u32::MAX",
        _b(f, 0, 1, 255, 255, 255, 255),
        DecodeError.truncated(),
    )
    _allocation_case(
        "one byte after the last field",
        _after(row, _b(0)),
        DecodeError.truncated(),
    )
    var twice = List[_Fld]()
    twice.append(_Fld(3, _text("a")))
    twice.append(_Fld(3, _text("a")))
    _allocation_case(
        "a tag twice", _literal_row(twice), DecodeError.duplicate_tag(3)
    )
    _allocation_case("no host", _without(row, 3), DecodeError.missing(3))
    _allocation_case("no step", _without(row, 9), DecodeError.missing(9))
    _allocation_case("an unknown step", _with(row, 9, _b(77)), DecodeError.newer())
    _allocation_case(
        "an unknown end reason", _with(row, 12, _b(77)), DecodeError.newer()
    )
    _allocation_case(
        "an allocation id of 15 bytes",
        _with(row, 2, _b(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
        DecodeError.bad_length(2),
    )
    _allocation_case(
        "a host that is not UTF-8", _with(row, 3, _b(0xFF)), DecodeError.not_utf8(3)
    )
    _allocation_case(
        "host ports that repeat",
        _with(row, 13, _b(0, 5, 0, 5)),
        DecodeError.bad_value(13),
    )


def test_the_rows_module_reads_and_writes_what_the_codec_does() raises:
    """The functions of the `rows` module write the bytes of the codec and read
    them back, and refuse what the codec refuses. Catches a `rows` function that
    is not the codec's."""
    var job = full_job()
    var row = encode_job_row(job)
    assert_true(row == _job_row(job), "the job row is the codec's")
    assert_true(decode_job_row(row) == job, "the job reads back")
    var why = Optional[DecodeError]()
    try:
        _ = decode_job_row(List[UInt8]())
    except e:
        why = e^
    _expect(why, DecodeError.empty(), "an empty job row")

    var record = allocation(shape())
    var alloc = encode_allocation_row(record)
    assert_true(alloc == _allocation_row(record), "the allocation row is the codec's")
    assert_true(decode_allocation_row(alloc) == record, "the allocation reads back")
    var refused = Optional[DecodeError]()
    try:
        _ = decode_allocation_row(_b(0))
    except e:
        refused = e^
    _expect(refused, DecodeError.bad_format(), "an allocation row of format 0")


def test_the_fixtures_the_generators_share_read_back() raises:
    """The hand-written fixtures, the bare job and the full job with the full
    spec, result and retention end, read back as written. Catches a fixture the
    codec cannot read, which would make every test built on it vacuous."""
    var bare = bare_job()
    assert_true(decode_job(_job_row(bare)) == bare, "the bare job reads back")
    var full = full_job()
    full.spec = full_spec()
    full.result = full_result()
    full.retention_ends = Optional[StoreTime](at(9))
    assert_true(decode_job(_job_row(full)) == full, "the full job reads back")


def main() raises:
    test_a_generated_job_reads_back_as_written()
    test_a_generated_allocation_reads_back_as_written()
    test_a_malformed_job_row_raises_the_error_that_names_what_is_wrong()
    test_a_malformed_allocation_row_raises_the_error_that_names_what_is_wrong()
    test_the_rows_module_reads_and_writes_what_the_codec_does()
    test_the_fixtures_the_generators_share_read_back()
    print("test_codec_props: PASS")
