# =============================================================================
# test_codec_attempt_fields.mojo: the attempt fields of a job row: the defaults
# a row without them reads as, the bytes they are written as, the fields a build
# that does not know them carries, every outcome, failure and reason, and the
# usage an attempt keeps.
#
# The port of the first eleven tests of
# crates/js-jobs/src/codec/attempt_fields_tests.rs; the refusals (a bad policy,
# a bad field, a bad entry, a bad attempt row, the bound of the history) are in
# test_codec_attempt_fields_refusals.mojo.
#
# Differences from the Rust code: the helpers that read, set, remove and
# rearrange a row's fields are written here on `Fields` and `Writer`; a time is
# a `StoreTime` of nanoseconds and a wait a `UInt64` of nanoseconds; the series
# of the usage tests are built with the constructor of `MemorySeries`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId, JobId, MemorySeries, RetryPolicy
from js_jobs._ordered import OrderedSet
from js_jobs.attempt import (
    Attempt,
    AttemptRecord,
    AttemptRow,
    AttemptTrail,
    AttemptUsage,
)
from js_jobs.codec.attempt_fields import (
    ATTEMPT_MEMORY_SERIES_SWAP,
    decode_attempt_row,
    encode_attempt_row,
)
from js_jobs.codec.core import Carried, Fields, Writer, be_u16, be_u32, list_value
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import bare_job
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record_rows import JobRecord
from js_jobs.states import (
    AttemptOutcome,
    ResultReason,
    StartFailure,
)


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


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _policy(max_attempts: Int) -> RetryPolicy:
    return RetryPolicy(
        max_attempts=UInt32(max_attempts),
        initial_backoff_ns=Optional[UInt64](5_000_000_000),
        max_backoff_ns=Optional[UInt64](60_000_000_000),
    )


def _hosts(names: List[String]) raises -> OrderedSet[HostId]:
    var out = OrderedSet[HostId]()
    for i in range(len(names)):
        _ = out.insert(_host(names[i]))
    return out^


def _no_usage() -> Optional[AttemptUsage]:
    return Optional[AttemptUsage]()


def _first_attempt() raises -> Attempt:
    """An attempt with every optional field set."""
    return Attempt(
        number=1,
        host=_host("host-a"),
        queued_at=_st(10, 1),
        placed_at=_st(11, 2),
        started_at=Optional[StoreTime](_st(12, 3)),
        ended_at=_st(13, 4),
        end=AttemptRecord(
            outcome=AttemptOutcome.StartFailed,
            exit_code=Optional[Int32](-9),
            reason=Optional[ResultReason](ResultReason.WallLimit),
            start_failure=Optional[StartFailure](StartFailure.AgentRefused),
            start_failure_detail=Optional[String](String("no-gpu")),
            usage=_no_usage(),
        ),
        retried=True,
        carried=Carried(),
    )


def _second_attempt() raises -> Attempt:
    """An attempt with no optional field set."""
    return Attempt(
        number=2,
        host=_host("host-b"),
        queued_at=_st(20, 0),
        placed_at=_st(21, 0),
        started_at=Optional[StoreTime](),
        ended_at=_st(22, 0),
        end=AttemptRecord(
            outcome=AttemptOutcome.Succeeded,
            exit_code=Optional[Int32](),
            reason=Optional[ResultReason](),
            start_failure=Optional[StartFailure](),
            start_failure_detail=Optional[String](),
            usage=_no_usage(),
        ),
        retried=False,
        carried=Carried(),
    )


def _names(*values: String) -> List[String]:
    var out = List[String]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _attempted_job() raises -> JobRecord:
    """A job whose row has every attempt field set, with two ended attempts."""
    var job = bare_job()
    job.spec.retry = Optional[RetryPolicy](_policy(3))
    var history = List[Attempt]()
    history.append(_first_attempt())
    history.append(_second_attempt())
    job.attempt = AttemptTrail.from_parts(
        3,
        history^,
        4,
        Optional[StoreTime](_st(30, 9)),
        _hosts(_names("host-a", "host-b")),
    )
    return job^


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


def _round_trip(job: JobRecord) raises:
    """Asserts a rewrite and a read back of `job` give the job."""
    var row = encode_job(job)
    assert_true(decode_job(row) == job, "the job reads back")


def _usage_is(
    got: Optional[AttemptUsage], expected: Optional[AttemptUsage]
) -> Bool:
    if not got and not expected:
        return True
    if not got or not expected:
        return False
    return got.value() == expected.value()


def _first_usage(row: List[UInt8]) raises -> Optional[AttemptUsage]:
    var read = decode_job(row)
    return read.attempt.history()[0].end.usage.copy()


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _policy_tags() -> List[UInt16]:
    var out = List[UInt16]()
    out.append(67)
    for tag in range(69, 74):
        out.append(UInt16(tag))
    return out^


def test_a_record_without_attempt_tags_reads_as_attempt_one() raises:
    """A row with none of tags 67 and 69 to 73 reads as the first attempt with
    nothing ended and no policy, and a job at those defaults is written without
    them, so its bytes are what they were before the fields. Catches a reader
    that fails or invents a history for a row an older build wrote, and a writer
    that adds a tag for a default, which would change every existing job's
    bytes."""
    var job = bare_job()
    job.spec.retry = Optional[RetryPolicy]()
    var row = encode_job(job)
    var tags = _policy_tags()
    for i in range(len(tags)):
        assert_true(not _field_of(row, tags[i]), "a default tag is written")
    var read = decode_job(row)
    assert_equal(read.attempt.number(), UInt32(1))
    assert_equal(len(read.attempt.history()), 0)
    assert_equal(read.attempt.dropped(), UInt32(0))
    assert_true(not read.attempt.retry_not_before(), "not before")
    assert_equal(len(read.attempt.hosts()), 0)
    assert_true(not read.spec.retry, "retry")
    assert_true(read == job, "record")
    assert_equal(encode_job(read), row)


def test_a_build_without_the_new_tags_carries_them() raises:
    """A build that does not know tags 67 and 69 to 73 reads a row that holds
    them, keeps them as fields it does not know, and writes them back byte for
    byte when it rewrites the job for a change of a field it does know; this
    build reads that row as the original attempts and policy. Catches a codec
    whose fields are lost by a build one release back, which would erase a job's
    attempts and policy whenever an older server rewrites its row."""
    var job = _attempted_job()
    var row = encode_job(job)
    var tags = _policy_tags()
    var stripped = _rearranged(row, tags)
    var older = decode_job(stripped)
    assert_true(older.attempt == AttemptTrail(), "not read")
    assert_true(not older.spec.retry, "no policy read")
    for i in range(len(tags)):
        older.carried.insert(tags[i], _field_of(row, tags[i]).value().copy())
    older.cancel_requested = True
    var rewritten = encode_job(older)
    for i in range(len(tags)):
        assert_equal(
            _field_of(rewritten, tags[i]).value(), _field_of(row, tags[i]).value()
        )
    var expected = job.copy()
    expected.cancel_requested = True
    assert_true(decode_job(rewritten) == expected, "read back")


def test_the_attempt_fields_have_these_bytes() raises:
    """A job row's tags 67 and 69 to 73 are these bytes, for a record on its
    third attempt with two ended attempts (one with every optional field, one
    with none), a not-before time, four dropped attempts, two hosts and a
    policy; they read back as the record. Catches a changed tag number, width,
    order of an entry's fields or encoding of a time, which no round trip would
    show and which breaks a build one release away."""
    var job = _attempted_job()
    var row = encode_job(job)
    var first_fields = List[List[UInt8]]()
    first_fields.append(_fld(1, _b(0, 0, 0, 1)))
    first_fields.append(_fld(2, _text("host-a")))
    first_fields.append(_fld(3, _b(3)))
    first_fields.append(_fld(4, _tm(10, 1)))
    first_fields.append(_fld(5, _tm(11, 2)))
    first_fields.append(_fld(6, _tm(12, 3)))
    first_fields.append(_fld(7, _tm(13, 4)))
    first_fields.append(_fld(8, _b(0xFF, 0xFF, 0xFF, 0xF7)))
    first_fields.append(_fld(9, _b(1)))
    first_fields.append(_fld(10, _b(11)))
    first_fields.append(_fld(11, _text("no-gpu")))
    first_fields.append(_fld(12, _b(1)))
    var second_fields = List[List[UInt8]]()
    second_fields.append(_fld(1, _b(0, 0, 0, 2)))
    second_fields.append(_fld(2, _text("host-b")))
    second_fields.append(_fld(3, _b(0)))
    second_fields.append(_fld(4, _tm(20, 0)))
    second_fields.append(_fld(5, _tm(21, 0)))
    second_fields.append(_fld(7, _tm(22, 0)))
    second_fields.append(_fld(12, _b(0)))
    var history = _two(_row_of(first_fields), _row_of(second_fields))
    assert_equal(_field_of(row, 69).value(), _b(0, 0, 0, 3))
    assert_equal(_field_of(row, 70).value(), _items(history))
    assert_equal(_field_of(row, 71).value(), _tm(30, 9))
    assert_equal(_field_of(row, 72).value(), _b(0, 0, 0, 4))
    assert_equal(
        _field_of(row, 73).value(),
        _items(_two(_text("host-a"), _text("host-b"))),
    )
    assert_equal(
        _field_of(row, 67).value(), _three(_b(0, 0, 0, 3), _tm(5, 0), _tm(60, 0))
    )
    assert_true(decode_job(row) == job, "read back")


def test_an_attempt_row_has_these_bytes() raises:
    """An attempt row is these bytes (its job, number, host, and when it was
    placed and ended), and reads back as its job, number and where and when it
    ran. Catches a changed tag or encoding of the row a log read of an old
    attempt depends on."""
    var attempt = _first_attempt()
    attempt.number = 2
    attempt.placed_at = _st(5, 6)
    attempt.ended_at = _st(7, 8)
    var row = encode_attempt_row(JobId.parse("job-1"), attempt)
    var fields = List[List[UInt8]]()
    fields.append(_fld(1, _text("job-1")))
    fields.append(_fld(2, _b(0, 0, 0, 2)))
    fields.append(_fld(3, _text("host-a")))
    fields.append(_fld(4, _tm(5, 6)))
    fields.append(_fld(5, _tm(7, 8)))
    assert_equal(row, _row_of(fields))
    var read = decode_attempt_row(row)
    assert_true(read.job == JobId.parse("job-1"), "job")
    assert_equal(read.number, UInt32(2))
    assert_true(
        read.attempt
        == AttemptRow(host=_host("host-a"), placed_at=_st(5, 6), ended_at=_st(7, 8)),
        "attempt",
    )


def test_every_outcome_failure_reason_and_policy_reads_back() raises:
    """Every outcome, every start failure, every reason, a retried and an
    unretried attempt, and every shape of a policy (both waits, none, only the
    first, only the second) read back as written. Catches a code swapped,
    missing or mapped to another value in either direction, and a wait of a
    policy that is lost or moved to the other."""
    var outcomes = List[AttemptOutcome]()
    outcomes.append(AttemptOutcome.Succeeded)
    outcomes.append(AttemptOutcome.Failed)
    outcomes.append(AttemptOutcome.HostLost)
    outcomes.append(AttemptOutcome.StartFailed)
    outcomes.append(AttemptOutcome.Cancelled)
    var failures = List[StartFailure]()
    failures.append(StartFailure.NoCapacity)
    failures.append(StartFailure.StartTimeout)
    failures.append(StartFailure.ExclusiveNotReady)
    failures.append(StartFailure.AgentRefused)
    failures.append(StartFailure.InputUnavailable)
    var reasons = List[ResultReason]()
    reasons.append(ResultReason.Exit)
    reasons.append(ResultReason.WallLimit)
    reasons.append(ResultReason.Memory)
    reasons.append(ResultReason.Cancelled)
    reasons.append(ResultReason.InputFailed)
    reasons.append(ResultReason.HostMemory)
    var history = List[Attempt]()
    for i in range(len(outcomes)):
        var attempt = _second_attempt()
        attempt.number = UInt32(i + 1)
        attempt.end.outcome = outcomes[i]
        attempt.retried = i % 2 == 0
        history.append(attempt^)
    for i in range(len(failures)):
        var attempt = _first_attempt()
        attempt.number = UInt32(i + 6)
        attempt.end.start_failure = Optional[StartFailure](failures[i])
        attempt.end.start_failure_detail = Optional[String]()
        history.append(attempt^)
    for i in range(len(reasons)):
        var attempt = _first_attempt()
        attempt.number = UInt32(i + 11)
        attempt.end.reason = Optional[ResultReason](reasons[i])
        attempt.retried = False
        history.append(attempt^)
    var job = bare_job()
    job.attempt = AttemptTrail.from_parts(
        17, history^, 0, Optional[StoreTime](), OrderedSet[HostId]()
    )
    _round_trip(job)
    var one = Optional[UInt64](2_000_000_005)
    var two = Optional[UInt64](90_000_000_000)
    var none = Optional[UInt64]()
    var shapes = List[RetryPolicy]()
    shapes.append(RetryPolicy(7, one, two))
    shapes.append(RetryPolicy(7, none, none))
    shapes.append(RetryPolicy(7, one, none))
    shapes.append(RetryPolicy(7, none, two))
    for i in range(len(shapes)):
        var with_policy = bare_job()
        with_policy.spec.retry = Optional[RetryPolicy](shapes[i])
        _round_trip(with_policy)
        assert_true(
            Bool(_field_of(encode_job(with_policy), 67)), "the policy is written"
        )


def _series_bytes(swap_flag: Int) -> List[UInt8]:
    """The bytes of the series of granularity 1, 1_500_000 microseconds, the
    partial flag `swap_flag`, and the points 256 and 6144."""
    var out = _b(0, 1)
    out.extend(Span(_be64(1_500_000)))
    out.append(UInt8(swap_flag))
    out.extend(Span(_b(0, 0, 1, 0, 0, 0, 0x18, 0)))
    return out^


def _series(partial: Bool) raises -> MemorySeries:
    var points = List[UInt32]()
    points.append(256)
    points.append(6144)
    return MemorySeries.new(1, points^, 1_500_000, partial).value().copy()


def _job_with_usage(usage: AttemptUsage) raises -> JobRecord:
    var attempt = _second_attempt()
    attempt.end.usage = Optional[AttemptUsage](usage.copy())
    var history = List[Attempt]()
    history.append(attempt^)
    var job = bare_job()
    job.attempt = AttemptTrail.from_parts(
        2, history^, 0, Optional[StoreTime](), _hosts(_names("host-b"))
    )
    return job^


def _head_fields() -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    out.append(_fld(1, _b(0, 0, 0, 2)))
    out.append(_fld(2, _text("host-b")))
    out.append(_fld(3, _b(0)))
    out.append(_fld(4, _tm(20, 0)))
    out.append(_fld(5, _tm(21, 0)))
    out.append(_fld(7, _tm(22, 0)))
    out.append(_fld(12, _b(0)))
    return out^


def _check_usage_case(
    kase: String, usage: AttemptUsage, tail: List[List[UInt8]]
) raises:
    var job = _job_with_usage(usage)
    var row = encode_job(job)
    var fields = _head_fields()
    for i in range(len(tail)):
        fields.append(tail[i].copy())
    var entry = _row_of(fields)
    assert_equal(_field_of(row, 70).value(), _items(_one(entry)), kase)
    assert_true(decode_job(row) == job, kase + " read back")


def test_an_attempts_usage_has_these_bytes() raises:
    """An attempt that keeps what it used writes it as tags 13 (its peak, a u64),
    14 (its swap peak, a u64) and 15 (its memory series: the granularity as a
    u16, the run length as a u64, the partial flag, then each point as a u32),
    after its other fields, and reads back as written; an attempt with only one
    of them writes only that one and reads back with only it. Catches a changed
    tag, width or order, a usage dropped on the way to the row or back, one part
    of it read as another, and a part written that the attempt does not have."""
    var peak = _fld(13, _be64(UInt64(6) << 30))
    var swap = _fld(14, _be64(UInt64(1) << 20))
    var points = _fld(15, _series_bytes(1))
    var every = List[List[UInt8]]()
    every.append(peak.copy())
    every.append(swap.copy())
    every.append(points.copy())
    _check_usage_case(
        "every part",
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](UInt64(6) << 30),
            peak_swap_bytes=Optional[UInt64](UInt64(1) << 20),
            memory_series=Optional[MemorySeries](_series(True)),
        ),
        every,
    )
    _check_usage_case(
        "its peak",
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](UInt64(6) << 30),
            peak_swap_bytes=Optional[UInt64](),
            memory_series=Optional[MemorySeries](),
        ),
        _one(peak),
    )
    _check_usage_case(
        "its swap peak",
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](),
            peak_swap_bytes=Optional[UInt64](UInt64(1) << 20),
            memory_series=Optional[MemorySeries](),
        ),
        _one(swap),
    )
    _check_usage_case(
        "its series",
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](),
            peak_swap_bytes=Optional[UInt64](),
            memory_series=Optional[MemorySeries](_series(True)),
        ),
        _one(points),
    )


def _series_usage(series: MemorySeries) -> Optional[AttemptUsage]:
    return Optional[AttemptUsage](
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](),
            peak_swap_bytes=Optional[UInt64](),
            memory_series=Optional[MemorySeries](series.copy()),
        )
    )


def test_an_attempts_series_that_counts_swap_is_marked_by_tag_16() raises:
    """An attempt whose memory series counts its pages in swap writes tag 16, a
    byte 1, after tag 15, whose bytes are a plain series', and reads back as
    counting swap; an entry without tag 16, as every one written before it,
    reads its series as counting no swap, and a 0 the same; a tag 16 beside no
    tag 15 reads with no usage; and a byte other than 0 or 1 is refused with the
    tag named. Catches the flag of a retried attempt's series lost across a
    write and a read, and a flag read without a series."""
    assert_equal(ATTEMPT_MEMORY_SERIES_SWAP, UInt16(16))
    var plain = _series(False)
    var counting = plain.copy()
    counting.counts_swap = True
    var attempt = _second_attempt()
    attempt.end.usage = _series_usage(counting)
    var history = List[Attempt]()
    history.append(attempt^)
    var job = bare_job()
    job.attempt = AttemptTrail.from_parts(
        2, history^, 0, Optional[StoreTime](), OrderedSet[HostId]()
    )
    var row = encode_job(job)
    assert_true(decode_job(row) == job, "read back")

    var fields = _entry_fields(1)
    fields.append(_fld(15, _series_bytes(0)))
    var marked = _with(fields, 16, _b(1))
    assert_true(
        _usage_is(
            _first_usage(_job_row_with_entry(_row_of(marked))),
            _series_usage(counting),
        ),
        "marked",
    )
    assert_true(
        _usage_is(
            _first_usage(_job_row_with_entry(_row_of(fields))), _series_usage(plain)
        ),
        "older",
    )
    var zero = _with(fields, 16, _b(0))
    assert_true(
        _usage_is(
            _first_usage(_job_row_with_entry(_row_of(zero))), _series_usage(plain)
        ),
        "zero",
    )
    var lone = _with(_entry_fields(1), 16, _b(1))
    assert_true(
        _usage_is(_first_usage(_job_row_with_entry(_row_of(lone))), _no_usage()),
        "no series",
    )
    _expect(
        _entry_error(_with(fields, 16, _b(2))), DecodeError.bad_value(16), "refused"
    )


def test_an_attempts_series_that_is_not_well_formed_is_not_written() raises:
    """An attempt whose series is not well formed (a granularity that is no power
    of two) keeps its peak and writes no series, so its row still reads. Catches
    a series written that no build could read back, which would make the job's
    whole row unreadable."""
    var attempt = _second_attempt()
    var points = List[UInt32]()
    points.append(1)
    points.append(2)
    var malformed = MemorySeries(
        granularity_secs=3,
        points=points^,
        run_usec=2_000_000,
        partial=False,
        counts_swap=False,
    )
    attempt.end.usage = Optional[AttemptUsage](
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](7),
            peak_swap_bytes=Optional[UInt64](),
            memory_series=Optional[MemorySeries](malformed^),
        )
    )
    var history = List[Attempt]()
    history.append(attempt^)
    var job = bare_job()
    job.attempt = AttemptTrail.from_parts(
        2, history^, 0, Optional[StoreTime](), OrderedSet[HostId]()
    )
    var expected = Optional[AttemptUsage](
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](7),
            peak_swap_bytes=Optional[UInt64](),
            memory_series=Optional[MemorySeries](),
        )
    )
    assert_true(_usage_is(_first_usage(encode_job(job)), expected), "the usage read back")


def test_a_policy_without_waits_writes_them_empty() raises:
    """A policy's value is three items: the attempts, then each wait as a time or
    empty. Catches a policy written with an empty wait as a zero time (a policy
    that then has no default) or its waits swapped."""
    var job = bare_job()
    job.spec.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=5,
            initial_backoff_ns=Optional[UInt64](),
            max_backoff_ns=Optional[UInt64](9_000_000_000),
        )
    )
    var row = encode_job(job)
    assert_equal(
        _field_of(row, 67).value(),
        _three(_b(0, 0, 0, 5), List[UInt8](), _tm(9, 0)),
    )


def test_an_attempt_keeps_a_tag_this_build_does_not_know() raises:
    """An attempt carrying a tag this build does not know keeps it across a read
    and a write, in the same bytes. Catches an entry that drops a later build's
    fields, which an older server would erase from every history it rewrites."""
    var fields = _entry_fields(1)
    fields.append(_fld(12, _b(0)))
    fields.append(_fld(99, _text("later")))
    var row = _job_row_with_entry(_row_of(fields))
    var job = decode_job(row)
    var kept = job.attempt.history()[0].carried.get(99)
    assert_true(Bool(kept), "carried")
    assert_equal(kept.value(), _text("later"))
    var again = encode_job(job)
    assert_equal(_field_of(again, 70).value(), _field_of(row, 70).value())


def test_an_attempt_without_the_retried_field_was_not_retried() raises:
    """An entry without the retried field reads as not retried. Catches a default
    of true, which would queue a retry that never happened."""
    var job = decode_job(_job_row_with_entry(_row_of(_entry_fields(1))))
    assert_true(not job.attempt.history()[0].retried, "retried")


def main() raises:
    test_a_record_without_attempt_tags_reads_as_attempt_one()
    test_a_build_without_the_new_tags_carries_them()
    test_the_attempt_fields_have_these_bytes()
    test_an_attempt_row_has_these_bytes()
    test_every_outcome_failure_reason_and_policy_reads_back()
    test_an_attempts_usage_has_these_bytes()
    test_an_attempts_series_that_counts_swap_is_marked_by_tag_16()
    test_an_attempts_series_that_is_not_well_formed_is_not_written()
    test_a_policy_without_waits_writes_them_empty()
    test_an_attempt_keeps_a_tag_this_build_does_not_know()
    test_an_attempt_without_the_retried_field_was_not_retried()
    print("test_codec_attempt_fields: PASS")
