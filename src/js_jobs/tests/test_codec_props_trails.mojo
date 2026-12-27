# =============================================================================
# test_codec_props_trails.mojo: the queue trail, the attempt trail and the
# prediction of a row, over fixed cases.
#
# The port of the generators of crates/js-jobs/src/codec_props_queue.rs
# (the queue trail: any code, detail and time, a few more events than the bound),
# codec_props_attempt.rs (the retry policy and the attempts) and
# codec_props_prediction.rs (every basis of the CPU and of the memory, either
# mode, a host's projection for each resource or none), run as the
# `a_generated_job_reads_back_as_written` and
# `a_generated_allocation_reads_back_as_written` properties of codec_props.rs.
#
# Differences from the Rust tests: proptest's generated values are replaced by
# fixed ones that take every code, kind, outcome and basis in turn, and
# a prediction's slots are the arithmetic series of a seed.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import (
    CpuBasis,
    CpuPrediction,
    CurveChecks,
    CurveMode,
    HostId,
    HostProjection,
    JobEventKind,
    MemoryBasis,
    MemoryPrediction,
    MemorySeries,
    Prediction,
    QueueCode,
    RetryPolicy,
    Slots,
)
from js_jobs._ordered import OrderedSet
from js_jobs.attempt import (
    Attempt,
    AttemptRecord,
    AttemptTrail,
    AttemptUsage,
)
from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import Carried, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import allocation, at, full_job, shape
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.queue import JobEvent, MAX_JOB_EVENTS, QueueTrail
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import AttemptOutcome, ResultReason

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


def _host(name: String) raises -> HostId:
    """The host `name`."""
    return HostId.new(name)


def _queue_codes() -> List[QueueCode]:
    """Every code of a queue status."""
    var out = List[QueueCode]()
    out.append(QueueCode.Unspecified)
    out.append(QueueCode.WaitingForCapacity)
    out.append(QueueCode.WaitingForWholeHost)
    out.append(QueueCode.QuotaBackoff)
    out.append(QueueCode.FailingOver)
    out.append(QueueCode.Placed)
    out.append(QueueCode.WaitingForMachine)
    out.append(QueueCode.WaitingForRetry)
    return out^


def _event_kinds() -> List[JobEventKind]:
    """Every kind of a job's event."""
    var out = List[JobEventKind]()
    out.append(JobEventKind.Unspecified)
    out.append(JobEventKind.WaitingForCapacity)
    out.append(JobEventKind.WaitingForWholeHost)
    out.append(JobEventKind.QuotaBackoff)
    out.append(JobEventKind.FailingOver)
    out.append(JobEventKind.Placed)
    out.append(JobEventKind.Requeued)
    out.append(JobEventKind.WaitingForMachine)
    out.append(JobEventKind.RetryScheduled)
    return out^


def _queue_trails() raises -> List[QueueTrail]:
    """Queue trails a row could hold: every code, a detail of text, a time or
    none, the events of every kind with and without a host, and a few more
    events than the bound."""
    var out = List[QueueTrail]()
    var codes = _queue_codes()
    for i in range(len(codes)):
        out.append(
            QueueTrail.of_row(
                codes[i],
                String("waiting ") + String(i),
                Optional[StoreTime](at(UInt64(i))),
                UInt32(i),
                List[JobEvent](),
                0,
            )
        )
    var kinds = _event_kinds()
    var events = List[JobEvent]()
    for i in range(MAX_JOB_EVENTS + 3):
        var host = Optional[HostId]()
        if i % 2 == 0:
            host = Optional[HostId](_host(String("host-") + String(i)))
        events.append(
            JobEvent(
                at=at(UInt64(i)),
                kind=kinds[i % len(kinds)],
                detail=String("event ") + String(i) + String(" é"),
                host=host^,
            )
        )
    out.append(
        QueueTrail.of_row(
            QueueCode.WaitingForRetry,
            String(""),
            None,
            UInt32.MAX,
            events^,
            UInt32.MAX,
        )
    )
    return out^


def test_a_queue_trail_reads_back_as_written() raises:
    """A job holding each queue trail of the fixed set reads back as written.
    Catches a queue field written and not read back, a code or an event kind
    renumbered, or events dropped or reordered by the codec."""
    var trails = _queue_trails()
    for i in range(len(trails)):
        var job = full_job()
        job.queue = trails[i].copy()
        var read = decode_job(_job_row(job))
        assert_true(read == job, "queue trail " + String(i) + " reads back")


def _usage(memory: UInt64, swap: UInt64, with_series: Bool) -> Optional[AttemptUsage]:
    """What an attempt used."""
    var series = Optional[MemorySeries]()
    if with_series:
        var points = List[UInt32]()
        points.append(256)
        points.append(7)
        series = MemorySeries.new(4, points^, 9_500_000, True)
    return Optional[AttemptUsage](
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](memory),
            peak_swap_bytes=Optional[UInt64](swap),
            memory_series=series^,
        )
    )


def _attempt_trails() raises -> List[AttemptTrail]:
    """Attempt trails a row could hold: no history, one attempt of each outcome
    with and without an exit code and usage, a not-before time and hosts, and
    the largest counts."""
    var out = List[AttemptTrail]()
    var outcomes = List[AttemptOutcome]()
    outcomes.append(AttemptOutcome.Succeeded)
    outcomes.append(AttemptOutcome.Failed)
    outcomes.append(AttemptOutcome.HostLost)
    outcomes.append(AttemptOutcome.StartFailed)
    outcomes.append(AttemptOutcome.Cancelled)
    out.append(AttemptTrail())
    var history = List[Attempt]()
    var hosts = OrderedSet[HostId]()
    for i in range(len(outcomes)):
        var host = _host(String("host-") + String(i))
        _ = hosts.insert(host.copy())
        var usage = Optional[AttemptUsage]()
        if i % 2 == 0:
            usage = _usage(UInt64(4096 * (i + 1)), UInt64(i), i == 2)
        var exit_code = Optional[Int32]()
        if i % 2 == 1:
            exit_code = Optional[Int32](Int32(-9) + Int32(i))
        history.append(
            Attempt(
                number=UInt32(i + 1),
                host=host^,
                queued_at=at(UInt64(i)),
                placed_at=at(UInt64(i + 1)),
                started_at=Optional[StoreTime](at(UInt64(i + 2))),
                ended_at=at(UInt64(i + 3)),
                end=AttemptRecord(
                    outcome=outcomes[i],
                    exit_code=exit_code^,
                    reason=Optional[ResultReason](ResultReason.Exit),
                    start_failure=None,
                    start_failure_detail=None,
                    usage=usage^,
                ),
                retried=i % 2 == 0,
                carried=Carried(),
            )
        )
    out.append(
        AttemptTrail.from_parts(
            UInt32(6), history^, 3, Optional[StoreTime](at(40)), hosts^
        )
    )
    out.append(
        AttemptTrail.from_parts(
            UInt32.MAX, List[Attempt](), UInt32.MAX, None, OrderedSet[HostId]()
        )
    )
    return out^


def test_an_attempt_trail_reads_back_as_written() raises:
    """A job holding each attempt trail of the fixed set, with each retry
    policy of the fixed set, reads back as written. Catches an attempt field
    written and not read back, an outcome renumbered, or a retry policy cut."""
    var trails = _attempt_trails()
    var policies = List[Optional[RetryPolicy]]()
    policies.append(None)
    policies.append(Optional[RetryPolicy](
            RetryPolicy(
                max_attempts=0, initial_backoff_ns=None, max_backoff_ns=None
            )
        ))
    policies.append(
        Optional[RetryPolicy](
            RetryPolicy(
                max_attempts=UInt32.MAX,
                initial_backoff_ns=Optional[UInt64](0),
                max_backoff_ns=Optional[UInt64](3_999_999_999_999),
            )
        )
    )
    for i in range(len(trails)):
        var job = full_job()
        job.attempt = trails[i].copy()
        job.spec.retry = policies[i % len(policies)].copy()
        var read = decode_job(_job_row(job))
        assert_true(read == job, "attempt trail " + String(i) + " reads back")


def _slots(seed: UInt64) -> Slots:
    """Exactly 65 slots: the multiples of `seed`, each one larger than the
    last until the products wrap."""
    var values = List[UInt64]()
    for i in range(65):
        values.append(seed * UInt64(i + 1))
    return Slots.new(values^).value().copy()


def _projection(seed: UInt64) -> HostProjection:
    """A host's projection of one resource."""
    return HostProjection(charged=_slots(seed), residual=seed + 1, limit=seed + 2)


def _predictions() -> List[Prediction]:
    """Predictions of every basis of the CPU and of the memory, both modes, a
    host's projection for each resource or none."""
    var out = List[Prediction]()
    for i in range(5):
        var cpu: CpuBasis
        if i == 0:
            cpu = CpuBasis.Curve(_slots(3))
        elif i == 1:
            cpu = CpuBasis.Named()
        elif i == 2:
            cpu = CpuBasis.NoProfile()
        elif i == 3:
            cpu = CpuBasis.Gated(CurveChecks(True, False, True, False))
        else:
            cpu = CpuBasis.Gated(CurveChecks(False, True, False, True))
        var memory: MemoryBasis
        if i == 0:
            memory = MemoryBasis.Curve(_slots(UInt64.MAX // 70))
        elif i == 1:
            memory = MemoryBasis.Named()
        elif i == 2:
            memory = MemoryBasis.NoProfile()
        elif i == 3:
            memory = MemoryBasis.Unscored()
        else:
            memory = MemoryBasis.HeldOut()
        var kind_curve = Optional[Slots]()
        if i % 2 == 0:
            kind_curve = Optional[Slots](_slots(UInt64(i + 1)))
        var host_cpu = Optional[HostProjection]()
        var host_memory = Optional[HostProjection]()
        if i != 1:
            host_cpu = Optional[HostProjection](_projection(UInt64(i + 5)))
        if i != 2:
            host_memory = Optional[HostProjection](_projection(UInt64.MAX // 70))
        var mode = CurveMode.Shadow
        if i % 2 == 1:
            mode = CurveMode.On
        out.append(
            Prediction(
                at_ms=UInt64.MAX - UInt64(i),
                mode=mode,
                cpu=CpuPrediction(
                    flat_millis=UInt64(1000 * i),
                    basis=cpu^,
                    booked_by_curve=i % 2 == 0,
                    kind_curve=kind_curve^,
                ),
                memory=MemoryPrediction(flat_mib=UInt64(512 * i), basis=memory^),
                host_cpu=host_cpu^,
                host_memory=host_memory^,
            )
        )
    return out^


def test_an_allocation_with_a_prediction_reads_back_as_written() raises:
    """An allocation holding each prediction of the fixed set reads back as
    written. Catches a prediction cut, or a basis, a mode or a host's projection
    read as another."""
    var predictions = _predictions()
    for i in range(len(predictions)):
        var record = allocation(shape())
        record.prediction = Optional[Prediction](predictions[i].copy())
        var read = decode_allocation(_allocation_row(record))
        assert_true(read == record, "prediction " + String(i) + " reads back")


def main() raises:
    test_a_queue_trail_reads_back_as_written()
    test_an_attempt_trail_reads_back_as_written()
    test_an_allocation_with_a_prediction_reads_back_as_written()
    print("test_codec_props_trails: PASS")
