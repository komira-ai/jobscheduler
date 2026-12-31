# =============================================================================
# js_job_service/view.mojo -- the job tables' records as the job service's
# messages
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/read/view.rs, without the
# spec half, which is `view_spec.mojo` (`shown_spec`, Rust's `view::spec`, and
# what it calls). A `JobRecord` is shown as a `Job` (`job`), an ended job's
# stored result as a `JobResult` (`result`), a callback row's status as a
# `CallbackStatus` (`callback_status`). Every function here is total: a
# record always has a message, and nothing is read but the record.
#
# Where the record and the message differ in shape (all as in Rust):
#
# - The record's command is a list and the message's a single program: the
#   program is the list's first item, the rest goes before the arguments.
# - A file's contents are secret: every file is named, with empty contents; a
#   callback shows an empty signing key.
# - The ISA level, the least operating-system version, the accelerator, the
#   Xcode version and the fuse device are shown in their fields; the
#   `unix-sockets` and `local-mounts` capabilities as `native`, absent when the
#   job holds neither; any other capability (`layered-rootfs`, `vm-mounts`,
#   `mount-provider.<name>`, ...) is not shown.
# - `host_silent_since_ms` and `callback_status` are left absent: the read
#   calls set them (the registry's silence is not served here, and the
#   callback status comes from the job's `callback/` row, `statuses.mojo`).
# - `cancel_requested` is the record's flag while the job has not ended and on
#   a job that ended lost; a job that ended any other way shows it false.
# - The queue status is shown while the job is queued, and past the queue only
#   when its last code is `placed`; attempts and events are shown in every
#   state.
# - The attempts: the current attempt number (from 1), the ended attempts the
#   history keeps and how many were dropped, and, only while the job is
#   queued, when its next attempt may be placed.
#
# The differences from the Rust code:
#
# - A store time is `StoreTime` in nanoseconds and `millis` divides it by a
#   million (Rust's `Duration::as_millis`, which cannot overflow a `UInt64`
#   here, so there is no largest-value case).
# - A result's usage CPU time is nanoseconds and shows as whole microseconds.
# - A function that Rust gives the name of the thing it shows (`state`,
#   `outcome`, `reason`, `attempt`, `event`, `usage`) keeps it; its parameter
#   is named for the record, so the call reads the same.
# =============================================================================

from js_jobs import (
    Attempt,
    AttemptOutcome,
    CallbackState,
    CallbackStatus,
    JobEvent,
    JobRecord,
    JobResult,
    JobState,
    LostCause,
    ResourceUsage,
    ResultReason,
    StartFailure,
)
from js_proto import job as pb
from js_state import StoreTime
from js_types import JobEventKind, QueueCode

from .view_spec import shown_spec


def millis(time: StoreTime) -> UInt64:
    """`time` in milliseconds since the store clock's origin (the Unix epoch
    for the server's stores)."""
    return time.ns // 1_000_000


def _millis_of(time: Optional[StoreTime]) -> Optional[UInt64]:
    """`millis` of `time`, when there is one."""
    if time:
        return Optional[UInt64](millis(time.value()))
    return None


def state(state: JobState) -> pb.JobState:
    """The state of the job service that `state` is shown as."""
    if state.is_failed_to_start():
        return pb.JobState(pb.JobState.JOB_STATE_FAILED_TO_START)
    if state == JobState.Queued:
        return pb.JobState(pb.JobState.JOB_STATE_QUEUED)
    if state == JobState.Placed:
        return pb.JobState(pb.JobState.JOB_STATE_PLACED)
    if state == JobState.Starting:
        return pb.JobState(pb.JobState.JOB_STATE_STARTING)
    if state == JobState.Running:
        return pb.JobState(pb.JobState.JOB_STATE_RUNNING)
    if state == JobState.Succeeded:
        return pb.JobState(pb.JobState.JOB_STATE_SUCCEEDED)
    if state == JobState.Failed:
        return pb.JobState(pb.JobState.JOB_STATE_FAILED)
    if state == JobState.Cancelled:
        return pb.JobState(pb.JobState.JOB_STATE_CANCELLED)
    return pb.JobState(pb.JobState.JOB_STATE_LOST)


def start_failure_code(failure: Optional[StartFailure]) -> pb.StartFailureCode:
    """The start failure code of the job service that `failure` is shown as;
    unspecified for none."""
    if not failure:
        return pb.StartFailureCode(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    var code = failure.value()
    if code == StartFailure.NoCapacity:
        return pb.StartFailureCode(pb.StartFailureCode.START_FAILURE_CODE_NO_CAPACITY)
    if code == StartFailure.StartTimeout:
        return pb.StartFailureCode(pb.StartFailureCode.START_FAILURE_CODE_START_TIMEOUT)
    if code == StartFailure.ExclusiveNotReady:
        return pb.StartFailureCode(pb.StartFailureCode.START_FAILURE_CODE_EXCLUSIVE_NOT_READY)
    if code == StartFailure.AgentRefused:
        return pb.StartFailureCode(pb.StartFailureCode.START_FAILURE_CODE_AGENT_REFUSED)
    return pb.StartFailureCode(pb.StartFailureCode.START_FAILURE_CODE_INPUT_UNAVAILABLE)


def outcome(outcome: AttemptOutcome) -> pb.AttemptOutcome:
    """The outcome of the job service that `outcome` is shown as."""
    if outcome == AttemptOutcome.Succeeded:
        return pb.AttemptOutcome(pb.AttemptOutcome.ATTEMPT_OUTCOME_SUCCEEDED)
    if outcome == AttemptOutcome.Failed:
        return pb.AttemptOutcome(pb.AttemptOutcome.ATTEMPT_OUTCOME_FAILED)
    if outcome == AttemptOutcome.HostLost:
        return pb.AttemptOutcome(pb.AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST)
    if outcome == AttemptOutcome.StartFailed:
        return pb.AttemptOutcome(pb.AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED)
    return pb.AttemptOutcome(pb.AttemptOutcome.ATTEMPT_OUTCOME_CANCELLED)


def reason(reason: ResultReason) -> pb.ResultReason:
    """The reason of the job service that `reason` is shown as."""
    if reason == ResultReason.Exit:
        return pb.ResultReason(pb.ResultReason.RESULT_REASON_EXIT)
    if reason == ResultReason.WallLimit:
        return pb.ResultReason(pb.ResultReason.RESULT_REASON_WALL_LIMIT)
    if reason == ResultReason.Memory:
        return pb.ResultReason(pb.ResultReason.RESULT_REASON_MEMORY)
    if reason == ResultReason.Cancelled:
        return pb.ResultReason(pb.ResultReason.RESULT_REASON_CANCELLED)
    if reason == ResultReason.InputFailed:
        return pb.ResultReason(pb.ResultReason.RESULT_REASON_INPUT_FAILED)
    return pb.ResultReason(pb.ResultReason.RESULT_REASON_HOST_MEMORY)


def _reason_of(reason_: Optional[ResultReason]) -> pb.ResultReason:
    """`reason` of a recorded reason; unspecified for none."""
    if reason_:
        return reason(reason_.value())
    return pb.ResultReason(pb.ResultReason.RESULT_REASON_UNSPECIFIED)


def attempt(attempt: Attempt) -> pb.Attempt:
    """One ended attempt of a job as the job service shows it: its number,
    host, times (queued from when it became placeable), and how it ended."""
    var detail = String()
    if attempt.end.start_failure_detail:
        detail = attempt.end.start_failure_detail.value().copy()
    return pb.Attempt(
        number=attempt.number,
        host_id=attempt.host.as_str(),
        outcome=outcome(attempt.end.outcome),
        times=Optional[pb.JobTimes](
            pb.JobTimes(
                queued_at_ms=millis(attempt.queued_at),
                placed_at_ms=Optional[UInt64](millis(attempt.placed_at)),
                started_at_ms=_millis_of(attempt.started_at),
                ended_at_ms=Optional[UInt64](millis(attempt.ended_at)),
            )
        ),
        exit_code=attempt.end.exit_code.copy(),
        reason=_reason_of(attempt.end.reason),
        start_failure=start_failure_code(attempt.end.start_failure),
        start_failure_detail=detail^,
        retried=attempt.retried,
    )


def callback_status(status: CallbackStatus) -> pb.CallbackStatus:
    """Where a job's callback delivery stands, as the job service shows it:
    each time in milliseconds since the store clock's origin, and the last
    failure's class by its word."""
    var state_shown = pb.CallbackState(pb.CallbackState.CALLBACK_STATE_ABANDONED)
    if status.state == CallbackState.Armed:
        state_shown = pb.CallbackState(pb.CallbackState.CALLBACK_STATE_ARMED)
    elif status.state == CallbackState.Pending:
        state_shown = pb.CallbackState(pb.CallbackState.CALLBACK_STATE_PENDING)
    elif status.state == CallbackState.Delivered:
        state_shown = pb.CallbackState(pb.CallbackState.CALLBACK_STATE_DELIVERED)
    elif status.state == CallbackState.Expired:
        state_shown = pb.CallbackState(pb.CallbackState.CALLBACK_STATE_EXPIRED)
    var failure = String()
    if status.last_failure:
        failure = String(status.last_failure.value().as_str())
    return pb.CallbackStatus(
        state=state_shown,
        tries=status.tries,
        last_try_at_ms=_millis_of(status.last_try_at),
        last_failure=failure^,
        delivered_at_ms=_millis_of(status.delivered_at),
        deadline_at_ms=_millis_of(status.deadline_at),
    )


def times(record: JobRecord) -> pb.JobTimes:
    """The times of `record` as it holds them."""
    return pb.JobTimes(
        queued_at_ms=millis(record.submitted_at),
        placed_at_ms=_millis_of(record.placed_at),
        started_at_ms=_millis_of(record.started_at),
        ended_at_ms=_millis_of(record.ended_at),
    )


def cancel_requested(record: JobRecord) -> Bool:
    """Whether `record` shows `cancel_requested`, as `job.proto` defines it:
    its record's cancel flag while it has not ended, and on a job that ended
    lost; false on a job that ended any other way, whatever its record
    holds."""
    var open = (not record.state.is_ended()) or record.state == JobState.Lost
    return record.cancel_requested and open


def lost_cause(cause: Optional[LostCause]) -> pb.LostCause:
    """The cause the job service shows for `cause`, a lost job's; unspecified
    for none."""
    if cause:
        return pb.LostCause(pb.LostCause.LOST_CAUSE_HOST_SILENT)
    return pb.LostCause(pb.LostCause.LOST_CAUSE_UNSPECIFIED)


def queue_code(code: QueueCode) -> Optional[pb.QueueStatusCode]:
    """The job service's value of `code`; nothing for unspecified, which shows
    no status."""
    if code == QueueCode.WaitingForCapacity:
        return Optional[pb.QueueStatusCode](
            pb.QueueStatusCode(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_CAPACITY)
        )
    if code == QueueCode.WaitingForWholeHost:
        return Optional[pb.QueueStatusCode](
            pb.QueueStatusCode(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_WHOLE_HOST)
        )
    if code == QueueCode.QuotaBackoff:
        return Optional[pb.QueueStatusCode](
            pb.QueueStatusCode(pb.QueueStatusCode.QUEUE_STATUS_CODE_QUOTA_BACKOFF)
        )
    if code == QueueCode.FailingOver:
        return Optional[pb.QueueStatusCode](
            pb.QueueStatusCode(pb.QueueStatusCode.QUEUE_STATUS_CODE_FAILING_OVER)
        )
    if code == QueueCode.Placed:
        return Optional[pb.QueueStatusCode](
            pb.QueueStatusCode(pb.QueueStatusCode.QUEUE_STATUS_CODE_PLACED)
        )
    if code == QueueCode.WaitingForMachine:
        return Optional[pb.QueueStatusCode](
            pb.QueueStatusCode(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_MACHINE)
        )
    if code == QueueCode.WaitingForRetry:
        return Optional[pb.QueueStatusCode](
            pb.QueueStatusCode(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_RETRY)
        )
    return None


def queue_status(record: JobRecord) -> Optional[pb.QueueStatus]:
    """The queue status `record` shows: its record's code, detail and the time
    the code last changed; none while nothing was recorded, and none on a job
    past the queue that was never placed, whose last code (a wait) no longer
    holds."""
    var holds = record.state == JobState.Queued or record.queue.code() == QueueCode.Placed
    if not holds:
        return None
    var code = queue_code(record.queue.code())
    if not code:
        return None
    var since = UInt64(0)
    if record.queue.since():
        since = millis(record.queue.since().value())
    return Optional[pb.QueueStatus](
        pb.QueueStatus(
            code=code.value().copy(), detail=record.queue.detail(), since_ms=since
        )
    )


def event_kind(kind: JobEventKind) -> pb.JobEventKind:
    """The job service's value of the event kind `kind`."""
    if kind == JobEventKind.WaitingForCapacity:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_WAITING_FOR_CAPACITY)
    if kind == JobEventKind.WaitingForWholeHost:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_WAITING_FOR_WHOLE_HOST)
    if kind == JobEventKind.QuotaBackoff:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_QUOTA_BACKOFF)
    if kind == JobEventKind.FailingOver:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_FAILING_OVER)
    if kind == JobEventKind.Placed:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_PLACED)
    if kind == JobEventKind.Requeued:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_REQUEUED)
    if kind == JobEventKind.WaitingForMachine:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_WAITING_FOR_MACHINE)
    if kind == JobEventKind.RetryScheduled:
        return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_RETRY_SCHEDULED)
    return pb.JobEventKind(pb.JobEventKind.JOB_EVENT_KIND_UNSPECIFIED)


def event(event: JobEvent) -> pb.JobEvent:
    """One event of a job's history as the job service shows it."""
    var host = Optional[String]()
    if event.host:
        host = Optional[String](event.host.value().as_str())
    return pb.JobEvent(
        at_ms=millis(event.at),
        kind=event_kind(event.kind),
        detail=event.detail.copy(),
        host_id=host^,
    )


def job(record: JobRecord) -> pb.Job:
    """`record` as the job service shows it (Rust's `view::job`): its spec
    with the record's priority, state and start failure, its host, times,
    queue status, events and attempts. `host_silent_since_ms` and
    `callback_status` are absent: the read calls set them."""
    var failure = Optional[StartFailure]()
    if record.state.is_failed_to_start():
        failure = record.state.failure()
    var host = String()
    if record.host:
        host = record.host.value().as_str()
    var client = Optional[String]()
    if record.client:
        client = Optional[String](record.client.value().as_str())
    var events = List[pb.JobEvent]()
    var trail_events = record.queue.events()
    for i in range(len(trail_events)):
        events.append(event(trail_events[i]))
    var history = List[pb.Attempt]()
    var ended = record.attempt.history()
    for i in range(len(ended)):
        history.append(attempt(ended[i]))
    var retry_not_before = Optional[UInt64]()
    if record.state == JobState.Queued:
        retry_not_before = _millis_of(record.attempt.retry_not_before())
    var detail = String()
    if record.start_failure_detail:
        detail = record.start_failure_detail.value().copy()
    return pb.Job(
        id=record.id.as_str(),
        spec=Optional[pb.JobSpec](
            shown_spec(record.id.as_str(), record.spec, record.priority)
        ),
        state=state(record.state),
        start_failure=start_failure_code(failure),
        start_failure_detail=detail^,
        host_id=host^,
        times=Optional[pb.JobTimes](times(record)),
        host_silent_since_ms=None,
        cancel_requested=cancel_requested(record),
        client=client^,
        queue_status=queue_status(record),
        attempts=record.queue.attempts(),
        events=events^,
        dropped_events=record.queue.dropped_events(),
        attempt=record.attempt.number(),
        attempt_history=history^,
        retry_not_before_ms=retry_not_before^,
        callback_status=None,
        dropped_attempts=record.attempt.dropped(),
        lost_cause=lost_cause(record.lost_cause),
    )


def usage(usage: ResourceUsage) -> pb.ResourceUsage:
    """What a job used, as the job service shows it: CPU time in whole
    microseconds and the peak memory. The record keeps no disk or GPU
    count."""
    return pb.ResourceUsage(
        cpu_usec=usage.cpu_time_ns // 1_000,
        peak_memory_bytes=usage.peak_memory_bytes,
        disk_bytes=None,
        gpus=0,
    )


def _tail(text: String) -> List[UInt8]:
    """The bytes of an output tail."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def stored(
    state_shown: pb.JobState, attempt_number: UInt32, result: JobResult
) -> pb.JobResult:
    """The stored `result` of a job that ended in `state_shown` with its
    attempt `attempt_number`."""
    var shown_usage = Optional[pb.ResourceUsage]()
    if result.usage:
        shown_usage = Optional[pb.ResourceUsage](usage(result.usage.value()))
    return pb.JobResult(
        state=state_shown,
        exit_code=result.exit_code.copy(),
        reason=reason(result.reason),
        stdout_tail=_tail(result.stdout_tail),
        stderr_tail=_tail(result.stderr_tail),
        truncated=result.truncated,
        times=Optional[pb.JobTimes](
            pb.JobTimes(
                queued_at_ms=millis(result.timing.queued_at),
                placed_at_ms=_millis_of(result.timing.placed_at),
                started_at_ms=_millis_of(result.timing.started_at),
                ended_at_ms=Optional[UInt64](millis(result.timing.ended_at)),
            )
        ),
        usage=shown_usage^,
        input_failure=result.input_failure.copy(),
        attempt=attempt_number,
    )


def result(record: JobRecord) -> pb.JobResult:
    """The result of `record`, which has ended, from the result it stored: its
    state, exit code, reason, tails, times, usage and the code of an input that
    failed (Rust's `view::result`). A job that ended without a result (lost, or
    failed to start) shows its state and its record's times, and no exit code,
    reason, tail or usage. Both show the job's current attempt, which is its
    last."""
    var state_shown = state(record.state)
    var number = record.attempt.number()
    if record.result:
        return stored(state_shown, number, record.result.value())
    return pb.JobResult(
        state=state_shown,
        exit_code=None,
        reason=pb.ResultReason(pb.ResultReason.RESULT_REASON_UNSPECIFIED),
        stdout_tail=List[UInt8](),
        stderr_tail=List[UInt8](),
        truncated=False,
        times=Optional[pb.JobTimes](times(record)),
        usage=None,
        input_failure=None,
        attempt=number,
    )
