# =============================================================================
# test_codec_core_records.mojo: the row encoding of a job and of an allocation:
# round trips, every enum value with its fixed code, the fields a later build
# adds (an unknown tag is carried forward), and the defaults of a field a row
# lacks.
#
# The port of the first half of crates/js-jobs/src/codec_tests.rs
# (`a_record_reads_back_as_written`, `every_enum_value_has_its_own_fixed_code`,
# `an_enum_value_this_build_does_not_know_is_newer`,
# `every_store_time_is_written_as_it_is`,
# `a_field_this_build_does_not_know_is_written_back`,
# `a_field_the_row_lacks_reads_as_its_default`). The other half is in
# test_codec_core_errors.mojo.
#
# Differences from the Rust tests:
# - Tags are written as numbers (the tags of crates/js-jobs/src/codec.rs and of
#   its field modules), not through the tag constants, so a renumbering done
#   consistently in the encoder and the decoder still fails here.
# - A time is a count of nanoseconds in a `UInt64`, so the largest time is
#   `StoreTime(UInt64.MAX)` (seconds 18446744073, nanoseconds 709551615) and
#   not Rust's `Duration::MAX`.
# - `field_of`, `set_field` and `without` are private helpers of this file, on
#   `Fields` and `Writer`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import ExecMode, Resources
from js_jobs.codec.alloc_row import decode_allocation
from js_jobs.codec.core import Carried, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import (
    allocation,
    at,
    bare_job,
    full_job,
    full_result,
    shape,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.alloc_row import encode_allocation
from js_jobs.record import Booked, Needs
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import (
    AllocationStep,
    EndReason,
    JobState,
    NetworkPolicy,
    ResultReason,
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


def _read_job(row: List[UInt8]) raises -> JobRecord:
    """The job `row` holds."""
    return decode_job(row)


def _read_allocation(row: List[UInt8]) raises -> AllocationRecord:
    """The allocation `row` holds."""
    return decode_allocation(row)


def _bare_result() -> JobRecord:
    """A job whose result has nothing optional set."""
    var job = bare_job()
    var result = full_result()
    result.exit_code = None
    result.reason = ResultReason.Cancelled
    result.stdout_tail = String("")
    result.stderr_tail = String("")
    result.truncated = False
    result.timing.queued_at = at(1)
    result.timing.placed_at = None
    result.timing.started_at = None
    result.timing.ended_at = at(2)
    result.usage = None
    result.logs = None
    result.cpu_series = None
    result.memory_series = None
    result.input_failure = None
    job.result = result^
    return job^


def test_a_record_reads_back_as_written() raises:
    """A job with everything set, a job with nothing optional set and a job
    whose result has nothing optional set read back as written, and so do an
    allocation of a shape, of the whole host and one still booked. Catches a
    field written and not read back (or read into another field), on a record
    with everything set and on one with nothing optional set, for both kinds of
    row."""
    var jobs = List[JobRecord]()
    jobs.append(full_job())
    jobs.append(bare_job())
    jobs.append(_bare_result())
    for i in range(len(jobs)):
        var read = _read_job(_job_row(jobs[i]))
        assert_true(read == jobs[i], "job " + String(i) + " reads back")
    var booked = allocation(Booked.whole_host())
    booked.step = AllocationStep.Booked
    booked.freed_at = None
    booked.end_reason = None
    var allocations = List[AllocationRecord]()
    allocations.append(allocation(shape()))
    allocations.append(allocation(Booked.whole_host()))
    allocations.append(booked^)
    for i in range(len(allocations)):
        var read = _read_allocation(_allocation_row(allocations[i]))
        assert_true(read == allocations[i], "allocation " + String(i) + " reads back")


def _job_states() -> List[JobState]:
    """Every state of a job, in the order of its codes 0 to 12."""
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


def test_every_enum_value_has_its_own_fixed_code() raises:
    """Each state, execution mode, network policy, allocation step, end reason
    and result reason is written as its code, a literal here, and the code
    reads back as the value. Catches a code renumbered in the encoder and the
    decoder alike: each value is compared with its code as a literal here, both
    ways, so two values cannot share one and none can move."""
    var job = _job_row(full_job())
    var states = _job_states()
    for code in range(13):
        var record = full_job()
        record.state = states[code]
        var written = _job_row(record)
        assert_true(
            _is(_field_of(written, 22), _b(code)),
            "state " + String(code) + " is written as its code",
        )
        var read = _read_job(_with(job, 22, _b(code)))
        assert_true(read.state == states[code], "state code " + String(code))

    var execs = List[ExecMode]()
    execs.append(ExecMode.Container)
    execs.append(ExecMode.SandboxExec)
    for code in range(2):
        var record = full_job()
        record.spec.constraints.exec = Optional[ExecMode](execs[code])
        assert_true(
            _is(_field_of(_job_row(record), 14), _b(code)),
            "exec " + String(code) + " is written as its code",
        )
        assert_true(
            _read_job(_with(job, 14, _b(code))) == record,
            "exec code " + String(code),
        )

    var networks = List[NetworkPolicy]()
    networks.append(NetworkPolicy.Nothing)
    networks.append(NetworkPolicy.AllowList)
    networks.append(NetworkPolicy.Open)
    for code in range(3):
        var record = full_job()
        record.spec.network = networks[code]
        assert_true(
            _is(_field_of(_job_row(record), 17), _b(code)),
            "network " + String(code) + " is written as its code",
        )
        assert_true(
            _read_job(_with(job, 17, _b(code))) == record,
            "network code " + String(code),
        )

    var row = _allocation_row(allocation(shape()))
    var steps = List[AllocationStep]()
    steps.append(AllocationStep.Booked)
    steps.append(AllocationStep.Releasing)
    steps.append(AllocationStep.Freed)
    for code in range(3):
        var record = allocation(shape())
        record.step = steps[code]
        assert_true(
            _is(_field_of(_allocation_row(record), 9), _b(code)),
            "step " + String(code) + " is written as its code",
        )
        assert_true(
            _read_allocation(_with(row, 9, _b(code))) == record,
            "step code " + String(code),
        )

    var reasons = List[EndReason]()
    reasons.append(EndReason.Exited)
    reasons.append(EndReason.WallLimit)
    reasons.append(EndReason.Memory)
    reasons.append(EndReason.Cancelled)
    reasons.append(EndReason.HostAbsent)
    reasons.append(EndReason.FailedPrepare)
    reasons.append(EndReason.StartTimeout)
    reasons.append(EndReason.Refused)
    for code in range(8):
        var record = allocation(shape())
        record.end_reason = Optional[EndReason](reasons[code])
        assert_true(
            _is(_field_of(_allocation_row(record), 12), _b(code)),
            "end reason " + String(code) + " is written as its code",
        )
        assert_true(
            _read_allocation(_with(row, 12, _b(code))) == record,
            "end reason code " + String(code),
        )

    var results = List[ResultReason]()
    results.append(ResultReason.Exit)
    results.append(ResultReason.WallLimit)
    results.append(ResultReason.Memory)
    results.append(ResultReason.Cancelled)
    results.append(ResultReason.InputFailed)
    results.append(ResultReason.HostMemory)
    for code in range(6):
        var record = full_job()
        record.result.value().reason = results[code]
        assert_true(
            _is(_field_of(_job_row(record), 31), _b(code)),
            "result reason " + String(code) + " is written as its code",
        )
        assert_true(
            _read_job(_with(job, 31, _b(code))) == record,
            "result reason code " + String(code),
        )


def test_an_enum_value_this_build_does_not_know_is_newer() raises:
    """A state, execution mode, network policy, result reason or isolation, an
    allocation step or end reason, a format byte, or a reserved label that this
    build does not know is `Newer`, not a known value and not corrupt. Catches
    a value of a later build read as some value this build knows (or refused as
    corrupt), which would let an old build act on a state it does not
    understand."""
    var job = _job_row(full_job())
    var tags = List[Int]()
    var codes = List[Int]()
    # (state, 13), (exec, 2), (network, 3), (result reason, 6), (isolation, 2)
    tags.append(22)
    codes.append(13)
    tags.append(14)
    codes.append(2)
    tags.append(17)
    codes.append(3)
    tags.append(31)
    codes.append(6)
    tags.append(47)
    codes.append(2)
    for i in range(len(tags)):
        _expect(
            _job_error(_with(job, tags[i], _b(codes[i]))),
            DecodeError.newer(),
            "tag " + String(tags[i]),
        )
    var row = _allocation_row(allocation(shape()))
    # (step, 3), (end reason, 8)
    _expect(
        _allocation_error(_with(row, 9, _b(3))), DecodeError.newer(), "tag 9"
    )
    _expect(
        _allocation_error(_with(row, 12, _b(8))), DecodeError.newer(), "tag 12"
    )
    var later = List[UInt8]()
    later.append(_LATER_FORMAT)
    _expect(_job_error(later), DecodeError.newer(), "a later format")
    var later_label = _f2(_text("jobscheduler.dev/later"), _text("x"))
    _expect(
        _job_error(_with(job, 20, later_label)),
        DecodeError.newer(),
        "a reserved label a later build sets",
    )


def test_every_store_time_is_written_as_it_is() raises:
    """The largest reading of the store's clock is written as it is and reads
    back, and nanoseconds that make a whole second are refused. Catches a time
    cut to fit, or nanoseconds that make a whole second read as a time."""
    var latest = StoreTime(UInt64.MAX)
    var job = full_job()
    job.submitted_at = latest
    job.ended_at = Optional[StoreTime](latest)
    assert_true(_read_job(_job_row(job)) == job, "the largest time reads back")
    var value = _cat(be_u64(18_446_744_073), be_u32(709_551_615))
    var submitted = full_job()
    submitted.submitted_at = latest
    assert_true(
        _is(_field_of(_job_row(submitted), 23), value),
        "the largest time is seconds then nanoseconds",
    )
    var whole_second = _cat(be_u64(0), be_u32(1_000_000_000))
    _expect(
        _job_error(_with(_job_row(full_job()), 23, whole_second)),
        DecodeError.bad_value(23),
        "nanoseconds that make a whole second",
    )


def test_a_field_this_build_does_not_know_is_written_back() raises:
    """A tag no build has used, on a job row and on an allocation row, is read
    into the record's carried fields and written back by the next write of the
    row, whatever else the record changed. Catches a reader that drops a field
    it does not know, or a writer that does not put it back, so a build one
    release back would lose a newer build's data."""
    var later = _text("later")
    var job = _with(_job_row(full_job()), 900, later)
    var read = _read_job(job)
    assert_equal(len(read.carried), 1, "one field carried")
    assert_true(_is(read.carried.get(900), later), "the carried bytes of 900")
    var moved = read.copy()
    moved.state = JobState.Succeeded
    assert_true(
        _is(_field_of(_job_row(moved), 900), later),
        "the rewrite of the job keeps field 900",
    )

    var row = _with(_allocation_row(allocation(shape())), 901, later)
    var allocated = _read_allocation(row)
    assert_true(
        _is(_field_of(_allocation_row(allocated), 901), later),
        "the rewrite of the allocation keeps field 901",
    )


def _strip(row: List[UInt8], tags: List[Int]) raises -> List[UInt8]:
    """`row` without each of `tags`."""
    var out = row.copy()
    for i in range(len(tags)):
        out = _without(out, tags[i])
    return out^


def test_a_field_the_row_lacks_reads_as_its_default() raises:
    """A job row without each optional field reads with the default of each,
    a row without a reason has no result, and an allocation row without its
    resource fields books a shape of none. Catches a field the row lacks that is
    refused instead of read as its default, so a row an older build wrote would
    not read."""
    var tags = List[Int]()
    # command, args, env, cpu millis, memory, gpus, gpu class, disk,
    # capabilities, network, ports, files, labels, priority, cancel requested
    for tag in [3, 4, 5, 7, 8, 9, 10, 11, 15, 17, 18, 19, 20, 21, 28]:
        tags.append(tag)
    # exit code, stdout, stderr, truncated, placed at, started at, usage, cpu
    # throttle, cpu pressure, cpu peak, cpu series
    for tag in [32, 33, 34, 35, 37, 38, 40, 60, 61, 62, 64]:
        tags.append(tag)
    # deadline floor, client, logs, failed prepares, prepare bars, held
    # refusals, capacity refusals, input refusals
    for tag in [41, 42, 43, 45, 46, 59, 63, 82]:
        tags.append(tag)
    var row = _strip(_job_row(full_job()), tags)
    var job = _read_job(row)
    assert_false(Bool(job.deadline_floor), "a row before floors has none")
    assert_false(Bool(job.client), "a row before clients were named has none")
    assert_equal(Int(job.failed_prepares), 0, "a row before prepares were counted")
    assert_equal(len(job.prepare_bars), 0, "and before they barred")
    assert_equal(len(job.held_refusals), 0, "and before held refusals were kept")
    assert_equal(
        len(job.capacity_refusals), 0, "and before capacity refusals were kept"
    )
    assert_equal(
        len(job.input_refusals), 0, "and before input refusals were kept"
    )
    var expected = full_result()
    expected.exit_code = None
    expected.stdout_tail = String("")
    expected.stderr_tail = String("")
    expected.truncated = False
    expected.timing.placed_at = None
    expected.timing.started_at = None
    expected.usage = None
    expected.logs = None
    expected.cpu_series = None
    assert_true(Bool(job.result), "the row holds a result")
    assert_true(job.result.value() == expected, "the result reads with defaults")

    # A row without a reason, as every row before results were stored, has no
    # result.
    var before_results = List[Int]()
    for tag in range(31, 41):
        before_results.append(tag)
    for tag in [43, 58, 60, 61, 62, 64, 65]:
        before_results.append(tag)
    var old = _read_job(_strip(_job_row(full_job()), before_results))
    assert_false(Bool(old.result), "a row without a reason has no result")
    assert_equal(len(old.carried), 0, "nothing is carried")

    assert_equal(len(job.spec.command), 0, "no command")
    assert_equal(len(job.spec.args), 0, "no args")
    assert_equal(len(job.spec.env), 0, "no env")
    assert_equal(len(job.spec.constraints.capabilities), 0, "no capabilities")
    assert_equal(len(job.spec.ports), 0, "no ports")
    assert_equal(len(job.spec.files.names()), 0, "no files")
    assert_true(
        job.spec.needs == Needs.shape(Resources.default()),
        "no resources is a shape of none",
    )
    assert_true(job.spec.network == NetworkPolicy.Nothing, "no network")
    assert_equal(Int(job.priority), 0, "priority 0")
    assert_false(job.cancel_requested, "no cancel")
    assert_true(job.spec.labels == bare_job().spec.labels, "no labels")

    var alloc_tags = List[Int]()
    # cpu millis, memory, disk, accelerators
    alloc_tags.append(5)
    alloc_tags.append(6)
    alloc_tags.append(7)
    alloc_tags.append(8)
    var alloc_row = _strip(_allocation_row(allocation(shape())), alloc_tags)
    assert_true(
        _read_allocation(alloc_row).booked == Booked.shape(0, 0, 0, 0, 0),
        "an allocation row without resources books none",
    )


def main() raises:
    test_a_record_reads_back_as_written()
    test_every_enum_value_has_its_own_fixed_code()
    test_an_enum_value_this_build_does_not_know_is_newer()
    test_every_store_time_is_written_as_it_is()
    test_a_field_this_build_does_not_know_is_written_back()
    test_a_field_the_row_lacks_reads_as_its_default()
    print("test_codec_core_records: PASS")
