# =============================================================================
# test_codec_queue_fields.mojo: the queue fields of a job row (tags 48 to 53):
# each round-trips beside a later field, a row from before them reads with
# their defaults and a default writes no field, the layout is pinned byte for
# byte, a code or kind this build does not know reads as unspecified, and every
# way a value can fail to parse is refused by tag.
#
# Port of crates/js-jobs/src/codec/queue_fields_tests.rs.
#
# Differences from the Rust code: the helpers of `codec/tests` are local.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId, JobEventKind, QueueCode
from js_jobs.codec.core import Carried, Fields, Writer, list_value, time_bytes
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import bare_job, field_of, set_field
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.queue_fields import (
    JOB_QUEUE_ATTEMPTS,
    JOB_QUEUE_CODE,
    JOB_QUEUE_DETAIL,
    JOB_QUEUE_DROPPED_EVENTS,
    JOB_QUEUE_EVENTS,
    JOB_QUEUE_SINCE,
)
from js_jobs.queue import JobEvent, QueueTrail
from js_jobs.record_rows import JobRecord

def _b(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _t(value: String) -> List[UInt8]:
    """The bytes of the text `value`."""
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _fr(*items: List[UInt8]) -> List[UInt8]:
    """A list value of `items`: each as its length (four bytes) and its
    bytes."""
    var all = List[List[UInt8]]()
    for i in range(len(items)):
        all.append(items[i].copy())
    return list_value(all)


def _at(secs: UInt64) -> StoreTime:
    """The time `secs` whole seconds in."""
    return StoreTime(secs * 1_000_000_000)


def _seconds(secs: UInt64) -> List[UInt8]:
    """A time of whole seconds as a row holds it."""
    return time_bytes(_at(secs))


def _host(text: String) raises -> HostId:
    """The host `text`."""
    return HostId.new(text)


def _job_row(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`."""
    return encode_job(job)


def _field_is(
    row: List[UInt8], tag: UInt16, expected: List[UInt8], what: String
) raises:
    """Checks that field `tag` of `row` holds `expected`."""
    var found = field_of(row, tag)
    if not found:
        raise Error(what + ": the row has no field " + String(tag))
    if found.value() != expected:
        raise Error(what + ": field " + String(tag) + " holds other bytes")


def _field_absent(row: List[UInt8], tag: UInt16, what: String) raises:
    """Checks that `row` holds no field `tag`."""
    if field_of(row, tag):
        raise Error(what + ": the row holds field " + String(tag))


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var out = set_field(row, tag, value)
    if not out:
        raise Error("the row parses")
    return out.value().copy()


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, 2)
    _ = fields.take_raw(tag)
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _job_err(row: List[UInt8]) -> Optional[DecodeError]:
    """What decoding `row` as a job refuses it with, if it does."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    """Checks that `why` is `expected`."""
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _job_reads_as(row: List[UInt8], expected: JobRecord, what: String) raises:
    """Checks that `row` decodes to `expected`."""
    var got = decode_job(row)
    assert_true(got == expected, what + ": the row did not read as the record")


def _noted() raises -> JobRecord:
    """A job that failed over twice, was placed, and dropped one event."""
    var events = List[JobEvent]()
    events.append(
        JobEvent(
            at=_at(3),
            kind=JobEventKind.FailingOver,
            detail="refused",
            host=Optional[HostId](),
        )
    )
    events.append(
        JobEvent(
            at=_at(4),
            kind=JobEventKind.Placed,
            detail="placed",
            host=Optional[HostId](_host("host-a")),
        )
    )
    var job = bare_job()
    job.queue = QueueTrail.of_row(
        QueueCode.Placed, "placed", Optional[StoreTime](_at(4)), 3, events^, 1
    )
    return job^


def _tags() -> List[UInt16]:
    """The tags in order, as the design note numbers them."""
    var out = List[UInt16]()
    out.append(JOB_QUEUE_CODE)
    out.append(JOB_QUEUE_DETAIL)
    out.append(JOB_QUEUE_SINCE)
    out.append(JOB_QUEUE_ATTEMPTS)
    out.append(JOB_QUEUE_EVENTS)
    out.append(JOB_QUEUE_DROPPED_EVENTS)
    return out^


def _replaced(
    row: List[UInt8], tag: UInt16, value: List[UInt8]
) raises -> Optional[DecodeError]:
    """What decoding `row` with its field `tag` set to `value` refuses it
    with."""
    return _job_err(_with(_without(row, tag), tag, value))


def test_a_job_row_round_trips_its_queue_trail_with_a_later_field_beside_it() raises:
    """Each field is written under its tag in its shape, the record reads back
    as written, and a later build's field beside them is kept when the row is
    written again. Catches a field written under another tag, in another
    shape, or dropped by a rewrite."""
    var tags = _tags()
    var numbers = List[UInt16]()
    for n in range(48, 54):
        numbers.append(UInt16(n))
    assert_true(tags == numbers, "the tags")
    var job = _noted()
    var row = _job_row(job)
    _field_is(row, 48, _b(5), "the code is a byte")
    _field_is(row, 49, _t("placed"), "the detail")
    _field_is(row, 50, _seconds(4), "the time")
    _field_is(row, 51, _b(0, 0, 0, 3), "the attempts")
    var first = _fr(_seconds(3), _b(4), _t("refused"))
    var second = _fr(_seconds(4), _b(5), _t("placed"), _t("host-a"))
    _field_is(row, 52, _fr(first, second), "the events")
    _field_is(row, 53, _b(0, 0, 0, 1), "the dropped events")
    _job_reads_as(row, job, "the row")
    var read = decode_job(_with(row, 902, _t("later")))
    assert_true(read.queue == job.queue, "the trail with a later field")
    _field_is(_job_row(read), 902, _t("later"), "the later field")


def test_a_job_at_the_default_writes_no_queue_field() raises:
    """A job nothing was recorded of writes none of the fields, so its row has
    the bytes a build before them wrote. Catches a default that is written."""
    var row = _job_row(bare_job())
    var tags = _tags()
    for i in range(len(tags)):
        _field_absent(row, tags[i], "tag " + String(tags[i]))


def test_a_job_row_from_before_the_queue_fields_reads_with_defaults() raises:
    """A row from before the fields (or with any one of them left out) reads
    with that field's default: the backward compatibility of old records.
    Catches a row from before the fields refused, or read as having a trail."""
    var row = _job_row(_noted())
    var old = row.copy()
    var tags = _tags()
    for i in range(len(tags)):
        old = _without(old, tags[i])
    var read = decode_job(old)
    assert_true(read.queue == QueueTrail(), "the default trail")
    assert_true(read == bare_job(), "the bare job")
    var without_events = decode_job(_without(row, 52))
    assert_equal(len(without_events.queue.events()), 0)
    assert_equal(without_events.queue.attempts(), 3)


def test_every_code_and_kind_reads_back_and_an_unknown_byte_reads_as_unspecified() raises:
    """Each code and kind byte this build knows reads back as written, and a
    byte it does not know reads as unspecified rather than refusing the row.
    Catches a code or kind lost, swapped with another, or refused."""
    var codes = List[QueueCode]()
    codes.append(QueueCode.WaitingForCapacity)
    codes.append(QueueCode.WaitingForWholeHost)
    codes.append(QueueCode.QuotaBackoff)
    codes.append(QueueCode.FailingOver)
    codes.append(QueueCode.Placed)
    codes.append(QueueCode.WaitingForMachine)
    codes.append(QueueCode.WaitingForRetry)
    for i in range(len(codes)):
        var job = bare_job()
        job.queue = QueueTrail.of_row(
            codes[i], "", Optional[StoreTime](), 0, List[JobEvent](), 0
        )
        assert_true(decode_job(_job_row(job)).queue.code() == codes[i], "a code")
    var kinds = List[JobEventKind]()
    kinds.append(JobEventKind.Unspecified)
    kinds.append(JobEventKind.WaitingForCapacity)
    kinds.append(JobEventKind.WaitingForWholeHost)
    kinds.append(JobEventKind.QuotaBackoff)
    kinds.append(JobEventKind.FailingOver)
    kinds.append(JobEventKind.Placed)
    kinds.append(JobEventKind.Requeued)
    kinds.append(JobEventKind.WaitingForMachine)
    kinds.append(JobEventKind.RetryScheduled)
    for i in range(len(kinds)):
        var event = JobEvent(
            at=_at(1), kind=kinds[i], detail="", host=Optional[HostId]()
        )
        var events = List[JobEvent]()
        events.append(event.copy())
        var job = bare_job()
        job.queue = QueueTrail.of_row(
            QueueCode.Unspecified, "", Optional[StoreTime](), 0, events^, 0
        )
        var read = decode_job(_job_row(job)).queue.events()
        assert_equal(len(read), 1)
        assert_true(read[0] == event, "a kind")
    var row = _job_row(_noted())
    var unknown_code = _with(_without(row, 48), 48, _b(200))
    assert_true(
        decode_job(unknown_code).queue.code() == QueueCode.Unspecified,
        "an unknown code",
    )
    var event = _fr(_seconds(3), _b(200), _t("later"))
    var unknown_kind = _with(_without(row, 52), 52, _fr(event))
    assert_true(
        decode_job(unknown_kind).queue.events()[0].kind == JobEventKind.Unspecified,
        "an unknown kind",
    )


def test_a_queue_value_that_does_not_parse_is_refused_by_tag() raises:
    """A malformed value is refused by its tag. Catches a malformed value read
    as some other value instead of refused."""
    var row = _job_row(_noted())
    _expect(_replaced(row, 48, _b(1, 2)), DecodeError.bad_length(48), "a code")
    _expect(_replaced(row, 49, _b(0xFF)), DecodeError.not_utf8(49), "a detail")
    _expect(
        _replaced(row, 50, List[UInt8](length=3, fill=0)),
        DecodeError.bad_length(50),
        "a time",
    )
    _expect(
        _replaced(row, 51, List[UInt8](length=3, fill=0)),
        DecodeError.bad_length(51),
        "the attempts",
    )
    _expect(
        _replaced(row, 53, List[UInt8](length=5, fill=0)),
        DecodeError.bad_length(53),
        "the dropped events",
    )
    var bad = DecodeError.bad_value(52)
    _expect(_replaced(row, 52, _b(0, 0, 0, 9)), bad, "a cut list")
    _expect(_replaced(row, 52, _fr(_b(0, 0, 0, 9))), bad, "a cut event")
    _expect(
        _replaced(row, 52, _fr(_fr(_seconds(1), _b(1)))), bad, "two parts"
    )
    _expect(
        _replaced(
            row, 52, _fr(_fr(_seconds(1), _b(1), _t("d"), _t("h"), _t("x")))
        ),
        bad,
        "five parts",
    )
    _expect(
        _replaced(row, 52, _fr(_fr(List[UInt8](length=2, fill=0), _b(1), _t("d")))),
        DecodeError.bad_length(52),
        "a short time",
    )
    _expect(
        _replaced(row, 52, _fr(_fr(_seconds(1), _b(1, 2), _t("d")))),
        DecodeError.bad_length(52),
        "a two-byte kind",
    )
    _expect(
        _replaced(row, 52, _fr(_fr(_seconds(1), _b(1), _b(0xFF)))),
        DecodeError.not_utf8(52),
        "a detail that is not text",
    )
    _expect(
        _replaced(row, 52, _fr(_fr(_seconds(1), _b(1), _t("d"), _t("")))),
        bad,
        "an empty host",
    )


def main() raises:
    test_a_job_row_round_trips_its_queue_trail_with_a_later_field_beside_it()
    test_a_job_at_the_default_writes_no_queue_field()
    test_a_job_row_from_before_the_queue_fields_reads_with_defaults()
    test_every_code_and_kind_reads_back_and_an_unknown_byte_reads_as_unspecified()
    test_a_queue_value_that_does_not_parse_is_refused_by_tag()
    print("test_codec_queue_fields: PASS")
