# =============================================================================
# test_view_job.mojo: what the job service shows of a job's record: its state,
# start failure, host, times, cancel flag, queue status, events and attempts
# (js_job_service.view.job).
#
# The port of `every_way_a_job_ends_is_shown` (the job's side),
# `cancel_requested_is_the_flag_only_before_the_end_and_when_lost`,
# `a_refused_start_shows_its_code_and_detail` (the job's side) of
# crates/js-lease-server/src/job_api/read_view_tests.rs, of the cases of
# read_attempts_tests.rs (`a_job_never_retried_shows_attempt_one`,
# `a_job_waiting_for_its_retry_shows_the_attempt_that_ended_and_the_wait`,
# `the_next_placement_counts_the_next_attempt_and_hides_the_wait`,
# `every_outcome_and_start_failure_is_shown`,
# `a_job_that_ended_while_it_waited_shows_no_wait_and_keeps_its_history`,
# `the_history_shows_the_newest_attempts_and_counts_the_dropped`) and of
# read_queue_tests.rs (`a_job_past_the_queue_shows_placed_or_no_status_with_
# its_events`, `every_code_and_kind_is_shown_as_its_own_value`).
#
# Differences from the Rust tests: a record is built by hand and shown with
# `view.job`; no store records it, so a time is set on the record directly,
# and the rig's two transports are not here (the job service's own tests
# read the same records through both).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    Attempt,
    AttemptOutcome,
    AttemptRecord,
    AttemptTrail,
    JobEvent,
    JobRecord,
    JobState,
    LostCause,
    QueueTrail,
    ResultReason,
    StartFailure,
)
from js_jobs._ordered import OrderedSet
from js_jobs.codec.core import Carried
from js_jobs.codec.fixtures import at, bare_job
from js_jobs.ids import ClientName
from js_proto import job as pb
from js_state import StoreTime
from js_types import HostId, JobEventKind, JobId, QueueCode

from js_job_service.view import job, millis


def _record(id: String) raises -> JobRecord:
    """A queued job `id` with nothing recorded of it."""
    var record = bare_job()
    record.id = JobId.parse(id)
    record.spec.retry = None
    return record^


def _states() -> List[JobState]:
    """Every state a job has."""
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


def _shown_states() -> List[Int]:
    """The job service's state of each of `_states`, in order."""
    var out = List[Int]()
    out.append(pb.JobState.JOB_STATE_QUEUED)
    out.append(pb.JobState.JOB_STATE_PLACED)
    out.append(pb.JobState.JOB_STATE_STARTING)
    out.append(pb.JobState.JOB_STATE_RUNNING)
    out.append(pb.JobState.JOB_STATE_SUCCEEDED)
    out.append(pb.JobState.JOB_STATE_FAILED)
    out.append(pb.JobState.JOB_STATE_CANCELLED)
    out.append(pb.JobState.JOB_STATE_LOST)
    for _ in range(5):
        out.append(pb.JobState.JOB_STATE_FAILED_TO_START)
    return out^


def _shown_failures() -> List[Int]:
    """The job service's start failure of each of `_states`, in order."""
    var out = List[Int]()
    for _ in range(8):
        out.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    out.append(pb.StartFailureCode.START_FAILURE_CODE_NO_CAPACITY)
    out.append(pb.StartFailureCode.START_FAILURE_CODE_START_TIMEOUT)
    out.append(pb.StartFailureCode.START_FAILURE_CODE_EXCLUSIVE_NOT_READY)
    out.append(pb.StartFailureCode.START_FAILURE_CODE_AGENT_REFUSED)
    out.append(pb.StartFailureCode.START_FAILURE_CODE_INPUT_UNAVAILABLE)
    return out^


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def test_every_state_and_start_failure_is_shown_as_its_own_value() raises:
    """Each of the thirteen states of a record is shown as its own state, and
    each start failure as its own code (unspecified in every state that is not
    a failure to start).
    Catches a state or a start failure mapped to another, and a failure shown
    on a job that did not fail to start."""
    var states = _states()
    var shown_states = _shown_states()
    var shown_failures = _shown_failures()
    for i in range(len(states)):
        var record = _record("s-1")
        record.state = states[i]
        var shown = job(record)
        assert_equal(shown.state.number(), shown_states[i], String(states[i]))
        assert_equal(shown.start_failure.number(), shown_failures[i], String(states[i]))


def test_cancel_requested_is_the_flag_only_before_the_end_and_when_lost() raises:
    """For a record in each state with the cancel flag set and with it clear,
    the job's `cancel_requested` is the flag in each state that has not ended
    and in lost, and false in every other ended state. A record a store wrote
    before this rule (a cancelled job with the flag set) shows the same.
    Catches an ended state that shows the flag, and a live or lost state that
    drops it."""
    var states = _states()
    for i in range(len(states)):
        var shows = (not states[i].is_ended()) or states[i] == JobState.Lost
        for flag in range(2):
            var record = _record("c-1")
            record.state = states[i]
            record.cancel_requested = flag == 1
            assert_equal(
                job(record).cancel_requested,
                (flag == 1) and shows,
                String(states[i]) + " " + String(flag),
            )


def test_a_job_shows_its_host_client_times_and_agent_code() raises:
    """A record's id, host, client, the four times (each in milliseconds, an
    absent one absent), the agent's code of a refused start, the priority and
    the lost cause are shown; the registry's silence and the callback status,
    which the read calls set, are left absent.
    Catches a field dropped, a time in the wrong unit, an absent time shown as
    0, and a silence or a callback status invented from the record."""
    var record = _record("full-1")
    record.state = JobState.failed_to_start(StartFailure.AgentRefused)
    record.host = Optional[HostId](_host("host-a"))
    record.client = Optional[ClientName](ClientName.parse("ci-1"))
    record.submitted_at = StoreTime(1_999_999_999)
    record.placed_at = Optional[StoreTime](StoreTime(2_000_000_000))
    record.started_at = Optional[StoreTime](StoreTime(3_500_000_000))
    record.ended_at = Optional[StoreTime](StoreTime(4_000_000_001))
    record.start_failure_detail = Optional[String]("input-not-allowed")
    record.lost_cause = Optional[LostCause](LostCause.HostSilent)
    var shown = job(record)
    assert_equal(shown.id, "full-1")
    assert_equal(shown.spec.value().job_id, "full-1")
    assert_equal(shown.host_id, "host-a")
    assert_equal(shown.client.value(), "ci-1")
    var times = shown.times.value().copy()
    assert_equal(times.queued_at_ms, 1999)
    assert_equal(times.placed_at_ms.value(), 2000)
    assert_equal(times.started_at_ms.value(), 3500)
    assert_equal(times.ended_at_ms.value(), 4000)
    assert_equal(shown.start_failure_detail, "input-not-allowed")
    assert_equal(shown.lost_cause.number(), pb.LostCause.LOST_CAUSE_HOST_SILENT)
    assert_false(Bool(shown.host_silent_since_ms))
    assert_false(Bool(shown.callback_status))

    var queued = job(_record("bare-1"))
    assert_equal(queued.host_id, "")
    assert_false(Bool(queued.client))
    assert_equal(queued.start_failure_detail, "")
    assert_equal(queued.lost_cause.number(), pb.LostCause.LOST_CAUSE_UNSPECIFIED)
    var bare_times = queued.times.value().copy()
    assert_equal(bare_times.queued_at_ms, 0)
    assert_false(Bool(bare_times.placed_at_ms))
    assert_false(Bool(bare_times.started_at_ms))
    assert_false(Bool(bare_times.ended_at_ms))


def test_a_time_is_shown_in_whole_milliseconds() raises:
    """A store time shows as its nanoseconds divided by a million, rounded
    down, also at the largest time.
    Catches a unit mixed up, a time rounded up, and an overflow."""
    assert_equal(millis(StoreTime(0)), 0)
    assert_equal(millis(StoreTime(999_999)), 0)
    assert_equal(millis(StoreTime(1_000_000)), 1)
    assert_equal(millis(StoreTime(1_999_999)), 1)
    assert_equal(millis(StoreTime(UInt64.MAX)), UInt64.MAX // 1_000_000)


def test_the_priority_is_shown_on_the_spec() raises:
    """The record's priority, which the spec does not hold, is shown on the
    spec message, negative values too.
    Catches a priority left at 0."""
    var record = _record("p-1")
    record.priority = -4
    assert_equal(job(record).spec.value().priority, -4)


def _note_events() -> List[JobEvent]:
    """One event of each kind, a second apart, each naming its own host but
    the first."""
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
    var out = List[JobEvent]()
    for i in range(len(kinds)):
        var host = Optional[HostId]()
        if i > 0:
            try:
                host = Optional[HostId](HostId.new("host-" + String(i)))
            except:
                pass
        out.append(
            JobEvent(
                at=at(UInt64(i)),
                kind=kinds[i],
                detail="event " + String(i),
                host=host^,
            )
        )
    return out^


def test_every_code_and_kind_is_shown_as_its_own_value() raises:
    """Every queue code and event kind of the record is shown as the job
    service's value of the same name, with the detail and the time the code
    last changed; a queued job nothing was recorded of shows no status, no
    attempts and no events.
    Catches a code or kind mapped to another value."""
    var fresh = job(_record("fresh-1"))
    assert_false(Bool(fresh.queue_status))
    assert_equal(fresh.attempts, 0)
    assert_equal(len(fresh.events), 0)
    assert_equal(fresh.dropped_events, 0)

    var codes = List[QueueCode]()
    codes.append(QueueCode.WaitingForCapacity)
    codes.append(QueueCode.WaitingForWholeHost)
    codes.append(QueueCode.QuotaBackoff)
    codes.append(QueueCode.FailingOver)
    codes.append(QueueCode.Placed)
    codes.append(QueueCode.WaitingForMachine)
    codes.append(QueueCode.WaitingForRetry)
    var wanted = List[Int]()
    wanted.append(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_CAPACITY)
    wanted.append(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_WHOLE_HOST)
    wanted.append(pb.QueueStatusCode.QUEUE_STATUS_CODE_QUOTA_BACKOFF)
    wanted.append(pb.QueueStatusCode.QUEUE_STATUS_CODE_FAILING_OVER)
    wanted.append(pb.QueueStatusCode.QUEUE_STATUS_CODE_PLACED)
    wanted.append(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_MACHINE)
    wanted.append(pb.QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_RETRY)
    for i in range(len(codes)):
        var record = _record("code-1")
        record.queue = QueueTrail.of_row(
            codes[i], "why " + String(i), Optional[StoreTime](at(UInt64(i + 1))), 0, List[JobEvent](), 0
        )
        var status = job(record).queue_status.value().copy()
        assert_equal(status.code.number(), wanted[i], String(codes[i]))
        assert_equal(status.detail, "why " + String(i))
        assert_equal(status.since_ms, UInt64(i + 1) * 1000)

    var record = _record("kinds-1")
    record.queue = QueueTrail.of_row(
        QueueCode.Placed, "", None, 9, _note_events(), 3
    )
    var shown = job(record)
    assert_equal(shown.attempts, 9)
    assert_equal(shown.dropped_events, 3)
    var kinds = List[Int]()
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_UNSPECIFIED)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_WAITING_FOR_CAPACITY)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_WAITING_FOR_WHOLE_HOST)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_QUOTA_BACKOFF)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_FAILING_OVER)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_PLACED)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_REQUEUED)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_WAITING_FOR_MACHINE)
    kinds.append(pb.JobEventKind.JOB_EVENT_KIND_RETRY_SCHEDULED)
    assert_equal(len(shown.events), len(kinds))
    for i in range(len(kinds)):
        var event = shown.events[i].copy()
        assert_equal(event.kind.number(), kinds[i], String(i))
        assert_equal(event.at_ms, UInt64(i) * 1000)
        assert_equal(event.detail, "event " + String(i))
        if i == 0:
            assert_false(Bool(event.host_id))
        else:
            assert_equal(event.host_id.value(), "host-" + String(i))


def test_a_queued_job_with_no_code_shows_no_status_and_a_missing_time_as_zero() raises:
    """A queued job whose trail holds attempts and events but no code shows no
    status, and a code recorded with no time shows the time 0.
    Catches a status made of an unspecified code, and an absent time that
    fails the view."""
    var record = _record("nocode-1")
    record.queue = QueueTrail.of_row(
        QueueCode.Unspecified, "kept", None, 2, _note_events(), 0
    )
    var shown = job(record)
    assert_false(Bool(shown.queue_status))
    assert_equal(shown.attempts, 2)
    assert_equal(len(shown.events), 9)
    record.queue = QueueTrail.of_row(QueueCode.QuotaBackoff, "wait", None, 0, List[JobEvent](), 0)
    assert_equal(job(record).queue_status.value().since_ms, 0)


def test_a_job_past_the_queue_shows_placed_or_no_status_with_its_events() raises:
    """A job past the queue shows `placed` while running, and none once it
    ended without being placed (its last code is a wait), with its attempts
    and events kept in both.
    Catches a running job shown as waiting, an ended job shown waiting for a
    host it no longer waits for, and events dropped at the end."""
    var running = _record("ran-1")
    running.state = JobState.Running
    running.queue = QueueTrail.of_row(
        QueueCode.Placed, "placed", Optional[StoreTime](at(2)), 1, _note_events(), 0
    )
    var shown = job(running)
    assert_equal(
        shown.queue_status.value().code.number(),
        pb.QueueStatusCode.QUEUE_STATUS_CODE_PLACED,
    )
    assert_equal(shown.attempts, 1)
    assert_equal(len(shown.events), 9)

    for i in range(2):
        var expired = _record("expired-1")
        expired.state = JobState.failed_to_start(StartFailure.NoCapacity)
        if i == 1:
            expired.state = JobState.Cancelled
        expired.queue = QueueTrail.of_row(
            QueueCode.WaitingForCapacity, "no room", Optional[StoreTime](at(2)), 0, _note_events(), 0
        )
        shown = job(expired)
        assert_false(Bool(shown.queue_status))
        assert_equal(len(shown.events), 9)


def _attempt(
    number: UInt32,
    host: String,
    var end: AttemptRecord,
    started: Optional[StoreTime],
    retried: Bool,
) raises -> Attempt:
    """The ended attempt `number` on `host`, queued at 10 s, placed at 20 s and
    ended at 40 s."""
    return Attempt(
        number=number,
        host=_host(host),
        queued_at=at(10),
        placed_at=at(20),
        started_at=started,
        ended_at=at(40),
        end=end^,
        retried=retried,
        carried=Carried(),
    )


def _exited(code: Int32) -> AttemptRecord:
    return AttemptRecord(
        outcome=AttemptOutcome.Failed,
        exit_code=Optional[Int32](code),
        reason=Optional[ResultReason](ResultReason.Exit),
        start_failure=None,
        start_failure_detail=None,
        usage=None,
    )


def _trail(
    number: UInt32,
    var history: List[Attempt],
    dropped: UInt32,
    wait: Optional[StoreTime],
) -> AttemptTrail:
    return AttemptTrail.from_parts(
        number, history^, dropped, wait, OrderedSet[HostId]()
    )


def test_a_job_never_retried_shows_attempt_one() raises:
    """A job never retried shows attempt 1, an empty history, no wait and
    nothing dropped, in the queue, placed and running.
    Catches an attempt read as 0 for a row that holds no attempt fields, and a
    wait invented for a job never retried."""
    var states = List[JobState]()
    states.append(JobState.Queued)
    states.append(JobState.Placed)
    states.append(JobState.Running)
    for i in range(len(states)):
        var record = _record("plain-1")
        record.state = states[i]
        var shown = job(record)
        assert_equal(shown.attempt, 1)
        assert_equal(len(shown.attempt_history), 0)
        assert_false(Bool(shown.retry_not_before_ms))
        assert_equal(shown.dropped_attempts, 0)
        assert_false(Bool(shown.spec.value().retry))


def test_a_job_waiting_for_its_retry_shows_the_attempt_that_ended_and_the_wait() raises:
    """A job whose first attempt ran on host-a and exited with code 7, and
    that was queued for its retry, shows state queued, attempt 1, one history
    entry with every field (number, host, failed, the four times, exit code 7,
    reason exit, no start failure, no detail, retried), and the time its next
    attempt may be placed.
    Catches a history field left unmapped and a wait that is not shown while
    the job is queued."""
    var record = _record("retry-1")
    var history = List[Attempt]()
    history.append(
        _attempt(1, "host-a", _exited(7), Optional[StoreTime](at(30)), True)
    )
    record.attempt = _trail(1, history^, 0, Optional[StoreTime](at(50)))
    var shown = job(record)
    assert_equal(shown.state.number(), pb.JobState.JOB_STATE_QUEUED)
    assert_equal(shown.attempt, 1)
    assert_equal(shown.retry_not_before_ms.value(), 50_000)
    assert_equal(shown.dropped_attempts, 0)
    assert_equal(len(shown.attempt_history), 1)
    var entry = shown.attempt_history[0].copy()
    assert_equal(entry.number, 1)
    assert_equal(entry.host_id, "host-a")
    assert_equal(entry.outcome.number(), pb.AttemptOutcome.ATTEMPT_OUTCOME_FAILED)
    var times = entry.times.value().copy()
    assert_equal(times.queued_at_ms, 10_000)
    assert_equal(times.placed_at_ms.value(), 20_000)
    assert_equal(times.started_at_ms.value(), 30_000)
    assert_equal(times.ended_at_ms.value(), 40_000)
    assert_equal(entry.exit_code.value(), 7)
    assert_equal(entry.reason.number(), pb.ResultReason.RESULT_REASON_EXIT)
    assert_equal(
        entry.start_failure.number(),
        pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED,
    )
    assert_equal(entry.start_failure_detail, "")
    assert_true(entry.retried)


def test_the_next_placement_counts_the_next_attempt_and_hides_the_wait() raises:
    """The record keeps the time of the wait after the next placement, which
    no longer waits for it: a job placed, starting or running shows its
    current attempt number, its history, and no wait, while the same record
    queued shows the wait.
    Catches a wait shown on a job that was placed since."""
    var states = List[JobState]()
    states.append(JobState.Placed)
    states.append(JobState.Starting)
    states.append(JobState.Running)
    states.append(JobState.Queued)
    for i in range(len(states)):
        var record = _record("next-1")
        record.state = states[i]
        var history = List[Attempt]()
        history.append(_attempt(1, "host-a", _exited(1), None, True))
        history.append(_attempt(2, "host-b", _exited(1), None, True))
        record.attempt = _trail(3, history^, 0, Optional[StoreTime](at(50)))
        var shown = job(record)
        assert_equal(shown.attempt, 3)
        assert_equal(len(shown.attempt_history), 2)
        assert_equal(Bool(shown.retry_not_before_ms), states[i] == JobState.Queued)


def _case(
    outcome: AttemptOutcome,
    exit_code: Optional[Int32],
    reason: Optional[ResultReason],
    start_failure: Optional[StartFailure],
    detail: Optional[String],
) -> AttemptRecord:
    return AttemptRecord(
        outcome=outcome,
        exit_code=exit_code.copy(),
        reason=reason,
        start_failure=start_failure,
        start_failure_detail=detail.copy(),
        usage=None,
    )


def test_every_outcome_and_start_failure_is_shown() raises:
    """An ended attempt is shown with its outcome (each of the five), its exit
    code (a code, none), its reason (each of the five its record can hold, none
    shown as unspecified), its start failure (each of the five, none shown as
    unspecified) and its agent code (given, absent shown as empty).
    Catches an outcome, a start failure or a reason mapped to a neighbour, and
    an absent field shown as a value."""
    var none_code = Optional[Int32]()
    var no_reason = Optional[ResultReason]()
    var no_failure = Optional[StartFailure]()
    var no_detail = Optional[String]()
    var records = List[AttemptRecord]()
    var outcomes = List[Int]()
    var codes = List[Optional[Int32]]()
    var reasons = List[Int]()
    var failures = List[Int]()
    var details = List[String]()

    records.append(_case(AttemptOutcome.Succeeded, Optional[Int32](0), Optional[ResultReason](ResultReason.Exit), no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_SUCCEEDED)
    codes.append(Optional[Int32](0))
    reasons.append(pb.ResultReason.RESULT_REASON_EXIT)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.Failed, Optional[Int32](2), Optional[ResultReason](ResultReason.Exit), no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_FAILED)
    codes.append(Optional[Int32](2))
    reasons.append(pb.ResultReason.RESULT_REASON_EXIT)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.Failed, none_code, Optional[ResultReason](ResultReason.WallLimit), no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_WALL_LIMIT)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.Failed, none_code, Optional[ResultReason](ResultReason.Memory), no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_MEMORY)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.Failed, none_code, Optional[ResultReason](ResultReason.InputFailed), no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_INPUT_FAILED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.Failed, Optional[Int32](137), Optional[ResultReason](ResultReason.HostMemory), no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_FAILED)
    codes.append(Optional[Int32](137))
    reasons.append(pb.ResultReason.RESULT_REASON_HOST_MEMORY)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.Cancelled, Optional[Int32](137), Optional[ResultReason](ResultReason.Cancelled), no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_CANCELLED)
    codes.append(Optional[Int32](137))
    reasons.append(pb.ResultReason.RESULT_REASON_CANCELLED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.HostLost, none_code, no_reason, no_failure, no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_UNSPECIFIED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED)
    details.append("")

    records.append(_case(AttemptOutcome.StartFailed, none_code, no_reason, Optional[StartFailure](StartFailure.NoCapacity), no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_UNSPECIFIED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_NO_CAPACITY)
    details.append("")

    records.append(_case(AttemptOutcome.StartFailed, none_code, no_reason, Optional[StartFailure](StartFailure.StartTimeout), no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_UNSPECIFIED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_START_TIMEOUT)
    details.append("")

    records.append(_case(AttemptOutcome.StartFailed, none_code, no_reason, Optional[StartFailure](StartFailure.ExclusiveNotReady), no_detail))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_UNSPECIFIED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_EXCLUSIVE_NOT_READY)
    details.append("")

    records.append(_case(AttemptOutcome.StartFailed, none_code, no_reason, Optional[StartFailure](StartFailure.AgentRefused), Optional[String]("bad-mount")))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_UNSPECIFIED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_AGENT_REFUSED)
    details.append("bad-mount")

    records.append(_case(AttemptOutcome.StartFailed, none_code, no_reason, Optional[StartFailure](StartFailure.InputUnavailable), Optional[String]("input-unavailable")))
    outcomes.append(pb.AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED)
    codes.append(none_code)
    reasons.append(pb.ResultReason.RESULT_REASON_UNSPECIFIED)
    failures.append(pb.StartFailureCode.START_FAILURE_CODE_INPUT_UNAVAILABLE)
    details.append("input-unavailable")

    for i in range(len(records)):
        var record = _record("map-1")
        var history = List[Attempt]()
        history.append(_attempt(1, "host-a", records[i].copy(), None, True))
        record.attempt = _trail(2, history^, 0, None)
        var entry = job(record).attempt_history[0].copy()
        assert_equal(entry.outcome.number(), outcomes[i], String(i))
        assert_equal(Bool(entry.exit_code), Bool(codes[i]), String(i))
        if codes[i]:
            assert_equal(entry.exit_code.value(), codes[i].value(), String(i))
        assert_equal(entry.reason.number(), reasons[i], String(i))
        assert_equal(entry.start_failure.number(), failures[i], String(i))
        assert_equal(entry.start_failure_detail, details[i], String(i))
        assert_false(Bool(entry.times.value().started_at_ms), String(i))


def test_a_job_that_ended_while_it_waited_shows_no_wait_and_keeps_its_history() raises:
    """A job that ended while it waited for its retry (its queue wait ran out)
    shows its end state and no wait though its record keeps the time, with its
    first attempt in the history still marked retried and attempt 1.
    Catches a wait shown on a job past the queue, and a history cleared at the
    end."""
    var record = _record("gone-1")
    record.state = JobState.failed_to_start(StartFailure.NoCapacity)
    var history = List[Attempt]()
    var lost = _case(AttemptOutcome.HostLost, None, None, None, None)
    history.append(_attempt(1, "host-a", lost^, None, True))
    record.attempt = _trail(1, history^, 0, Optional[StoreTime](at(50)))
    var shown = job(record)
    assert_equal(shown.state.number(), pb.JobState.JOB_STATE_FAILED_TO_START)
    assert_false(Bool(shown.retry_not_before_ms))
    assert_equal(shown.attempt, 1)
    assert_equal(len(shown.attempt_history), 1)
    assert_true(shown.attempt_history[0].retried)
    assert_equal(
        shown.attempt_history[0].outcome.number(),
        pb.AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST,
    )


def test_the_history_shows_the_newest_attempts_and_counts_the_dropped() raises:
    """A job retried 260 times shows the newest attempts its record keeps,
    numbered 5 to 260 in order, the 4 older ones counted in
    `dropped_attempts`, and attempt 260.
    Catches a history shown whole past its bound, a dropped count left at 0
    and a history dropped from the wrong end."""
    var record = _record("many-1")
    var history = List[Attempt]()
    for n in range(1, 261):
        history.append(_attempt(UInt32(n), "host-a", _exited(1), None, True))
    record.attempt = _trail(260, history^, 0, None)
    var shown = job(record)
    assert_equal(shown.attempt, 260)
    assert_equal(shown.dropped_attempts, 4)
    assert_equal(len(shown.attempt_history), 256)
    assert_equal(shown.attempt_history[0].number, 5)
    assert_equal(shown.attempt_history[255].number, 260)
    for i in range(1, len(shown.attempt_history)):
        assert_equal(
            shown.attempt_history[i].number,
            shown.attempt_history[i - 1].number + 1,
        )


def main() raises:
    test_every_state_and_start_failure_is_shown_as_its_own_value()
    test_cancel_requested_is_the_flag_only_before_the_end_and_when_lost()
    test_a_job_shows_its_host_client_times_and_agent_code()
    test_a_time_is_shown_in_whole_milliseconds()
    test_the_priority_is_shown_on_the_spec()
    test_every_code_and_kind_is_shown_as_its_own_value()
    test_a_queued_job_with_no_code_shows_no_status_and_a_missing_time_as_zero()
    test_a_job_past_the_queue_shows_placed_or_no_status_with_its_events()
    test_a_job_never_retried_shows_attempt_one()
    test_a_job_waiting_for_its_retry_shows_the_attempt_that_ended_and_the_wait()
    test_the_next_placement_counts_the_next_attempt_and_hides_the_wait()
    test_every_outcome_and_start_failure_is_shown()
    test_a_job_that_ended_while_it_waited_shows_no_wait_and_keeps_its_history()
    test_the_history_shows_the_newest_attempts_and_counts_the_dropped()
    print("test_view_job.mojo: PASS")
