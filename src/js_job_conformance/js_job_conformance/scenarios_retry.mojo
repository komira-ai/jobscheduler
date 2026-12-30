# =============================================================================
# js_job_conformance/scenarios_retry.mojo -- the retry and callback scenarios
# =============================================================================
#
# The port of crates/js-conformance/src/jobs/retry.rs (the retry and
# completion-callback scenarios of the job-service suite): each reads the job
# only through the client, and the hooks lose a job's host, fail its start,
# deliver its callback and move the clock, which is never real time.
# =============================================================================

from connect import GRPC_STATUS_FAILED_PRECONDITION

from js_job_service.testing import blank
from js_proto.job import (
    AttemptOutcome,
    Callback,
    CallbackState,
    Job,
    JobResult,
    JobSpec,
    JobState as WireState,
    QueueStatusCode,
    RetryPolicy,
    StartFailureCode,
)

from js_job_conformance.client import (
    Notes,
    cancelled,
    drive,
    read,
    result_of,
    result_raw,
    state_is,
    submitted,
    to_running,
)
from js_job_conformance.harness import (
    JobHarness,
    NS_PER_SECOND,
    Step,
    retry_policy,
    spec,
)

comptime MAX_WAIT: UInt64 = 60
"""The longest wait of the policies the scenarios submit, in seconds.
Advancing the clock by it passes any wait the policy can give."""

comptime CALLBACK_DEADLINE_SECONDS: UInt32 = 20
"""The deadline the callback of `call-deadline` names, shorter than the
retention window, so the deadline the job shows is the job's end plus it."""

comptime FARM_REQUEUES: UInt32 = 3
"""How many times the service requeues a job with no policy that the farm
loses, before the next such end ends it: the job runs `1 + FARM_REQUEUES`
attempts."""


def retrying(id: String, max_attempts: UInt32) raises -> JobSpec:
    """`spec` with a policy of `max_attempts` attempts, waiting 10 seconds
    before the second and at most `MAX_WAIT` between any two."""
    var made = spec(id)
    made.retry = Optional[RetryPolicy](
        retry_policy(max_attempts, 10, UInt32(MAX_WAIT))
    )
    return made^


def single_attempt(id: String) raises -> JobSpec:
    """`spec` with a policy of one attempt: the submitter's opt-out of the
    farm-fault requeue a job with no policy gets, so a lost host or a failed
    start ends the job."""
    return retrying(id, 1)


def calling_until(
    id: String, max_attempts: UInt32, deadline_seconds: Optional[UInt32]
) raises -> JobSpec:
    """`retrying` with a completion callback: an https receiver and a 32-byte
    key, and the callback's own deadline (none: the default)."""
    var made = retrying(id, max_attempts)
    var callback = blank[Callback]()
    callback.url = "https://receiver.example/conformance"
    for _ in range(32):
        callback.signing_key.append(7)
    callback.deadline_seconds = deadline_seconds
    made.callback = Optional[Callback](callback^)
    return made^


def calling(id: String, max_attempts: UInt32) raises -> JobSpec:
    """`calling_until` with the default deadline."""
    return calling_until(id, max_attempts, None)


@fieldwise_init
struct Row(Copyable, Equatable, Movable, Writable):
    """One ended attempt a job shows: number, outcome and whether another
    attempt followed."""

    var number: UInt32
    var outcome: Int
    var retried: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.number == other.number
            and self.outcome == other.outcome
            and self.retried == other.retried
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `(1, HostLost, true)`."""
        var name = String("Unspecified")
        if self.outcome == AttemptOutcome.ATTEMPT_OUTCOME_SUCCEEDED:
            name = "Succeeded"
        elif self.outcome == AttemptOutcome.ATTEMPT_OUTCOME_FAILED:
            name = "Failed"
        elif self.outcome == AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST:
            name = "HostLost"
        elif self.outcome == AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED:
            name = "StartFailed"
        elif self.outcome == AttemptOutcome.ATTEMPT_OUTCOME_CANCELLED:
            name = "Cancelled"
        var flag = String("true") if self.retried else String("false")
        writer.write("(", self.number, ", ", name, ", ", flag, ")")


def history(job: Optional[Job]) -> List[Row]:
    """The ended attempts a job shows."""
    var rows = List[Row]()
    if job:
        ref attempts = job.value().attempt_history
        for i in range(len(attempts)):
            rows.append(
                Row(
                    attempts[i].number,
                    attempts[i].outcome.value,
                    attempts[i].retried,
                )
            )
    return rows^


def _text(rows: List[Row]) -> String:
    """`rows` as a list is written: `[(1, HostLost, true)]`."""
    var text = String("[")
    for i in range(len(rows)):
        if i > 0:
            text += ", "
        text += String(rows[i])
    return text + "]"


def same_rows(a: List[Row], b: List[Row]) -> Bool:
    """Whether `a` and `b` list the same attempts in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def attempt_of(job: Optional[Job]) -> UInt32:
    """The attempt a job shows as its current one, 0 for a job that was not
    read."""
    if job:
        return job.value().attempt
    return 0


def _callback_is(job: Optional[Job], state: Int, tries: UInt32) -> Bool:
    """Whether `job` shows a callback status of `state` with `tries`."""
    return (
        Bool(job)
        and Bool(job.value().callback_status)
        and job.value().callback_status.value().state.value == state
        and job.value().callback_status.value().tries == tries
    )


def _has_callback_status(job: Optional[Job]) -> Bool:
    return Bool(job) and Bool(job.value().callback_status)


def wait_ms(job: Optional[Job]) -> Optional[UInt64]:
    """How long, in milliseconds, a job that waits for its retry waits: from
    the end of the attempt its history ends with to the time
    `retry_not_before_ms` gives."""
    if not job:
        return None
    ref shown = job.value()
    if len(shown.attempt_history) == 0:
        return None
    ref last = shown.attempt_history[len(shown.attempt_history) - 1]
    if not last.times or not last.times.value().ended_at_ms:
        return None
    if not shown.retry_not_before_ms:
        return None
    var until = shown.retry_not_before_ms.value()
    var ended = last.times.value().ended_at_ms.value()
    if until < ended:
        return None
    return Optional[UInt64](until - ended)


def waits_within_policy(job: Optional[Job]) -> Bool:
    """Whether `job` waits for its retry for a time within the policy: after
    the end of its last attempt and by `MAX_WAIT` at the latest."""
    var wait = wait_ms(job)
    return Bool(wait) and wait.value() >= 1 and wait.value() <= MAX_WAIT * 1000


def _waits_for_retry(job: Optional[Job]) -> Bool:
    """Whether `job` shows the queue status of a job that waits for its
    retry."""
    return (
        Bool(job)
        and Bool(job.value().queue_status)
        and job.value().queue_status.value().code.value
        == QueueStatusCode.QUEUE_STATUS_CODE_WAITING_FOR_RETRY
    )


def _no_retry_time(job: Optional[Job]) -> Bool:
    return Bool(job) and not job.value().retry_not_before_ms


def _result_is(result: Optional[JobResult], state: Int, attempt: UInt32) -> Bool:
    """Whether the result is of `state` and the attempt `attempt`."""
    return (
        Bool(result)
        and result.value().state.value == state
        and result.value().attempt == attempt
    )


def lose_and_wait[
    H: JobHarness
](mut h: H, mut notes: Notes, id: String) raises:
    """Loses the host of `id` and passes any wait its policy gives."""
    drive(h, notes, id, [Step.HostLost()])
    h.advance(MAX_WAIT * NS_PER_SECOND)


def _refused_not_finished[
    H: JobHarness
](mut h: H, mut notes: Notes, what: String, id: String) raises:
    var raw = result_raw(h, id)
    _ = notes.refused(
        what, raw.failed, GRPC_STATUS_FAILED_PRECONDITION, "not-finished"
    )


def on_host_loss[H: JobHarness](mut h: H) raises:
    """The host loss rows: a retried loss, one that runs out of attempts, one
    with a policy of one attempt, and one without a policy, which the service
    requeues at once until the job has run `1 + FARM_REQUEUES` attempts."""
    var notes = Notes()

    _ = submitted(h, notes, "SubmitJob", retrying("lost-once", 3))
    drive(h, notes, "lost-once", to_running())
    drive(h, notes, "lost-once", [Step.HostLost()])
    var job = read(h, notes, "lost-once")
    notes.expect(
        state_is(job, WireState.JOB_STATE_QUEUED),
        "a job whose host is lost with attempts left is queued again",
    )
    notes.expect(
        attempt_of(job) == 1, "the job still shows the attempt that ended"
    )
    var lost: List[Row] = [Row(1, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, True)]
    notes.expect(
        same_rows(history(job), lost),
        "the lost attempt is in the history as retried: "
        + _text(history(job)),
    )
    notes.expect(
        waits_within_policy(job),
        "the retry waits, for no longer than the policy's longest wait",
    )
    notes.expect(
        _waits_for_retry(job),
        "the queue status says it waits for its retry",
    )
    notes.expect(
        Bool(job) and job.value().host_id.byte_length() == 0,
        "the job holds no host while it waits",
    )
    notes.expect(
        not (Bool(job) and job.value().cancel_requested),
        "no cancel is shown",
    )
    _refused_not_finished(
        h, notes, "GetResult of a job that waits for its retry", "lost-once"
    )
    notes.expect(
        not h.step("lost-once", Step.HostLost()),
        "a host that is lost holds no job that waits for its retry",
    )
    h.advance(NS_PER_SECOND)
    var early = h.step("lost-once", Step.Place())
    notes.expect(
        not early, "the retry is not placed before its wait has passed"
    )
    h.advance(MAX_WAIT * NS_PER_SECOND)
    drive(h, notes, "lost-once", to_running())
    job = read(h, notes, "lost-once")
    notes.expect(
        state_is(job, WireState.JOB_STATE_RUNNING) and attempt_of(job) == 2,
        "the next attempt runs as attempt 2",
    )
    notes.expect(
        _no_retry_time(job), "a job past the queue shows no retry time"
    )
    drive(h, notes, "lost-once", [Step.Exit(0)])
    job = read(h, notes, "lost-once")
    notes.expect(
        state_is(job, WireState.JOB_STATE_SUCCEEDED) and attempt_of(job) == 2,
        "the job succeeds on its second attempt",
    )
    var both: List[Row] = [
        Row(1, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, True),
        Row(2, AttemptOutcome.ATTEMPT_OUTCOME_SUCCEEDED, False),
    ]
    notes.expect(
        same_rows(history(job), both),
        "both attempts are in the history: " + _text(history(job)),
    )
    var result = result_of(h, notes, "lost-once")
    notes.expect(
        _result_is(result, WireState.JOB_STATE_SUCCEEDED, 2),
        "the result is the last attempt's",
    )

    _ = submitted(h, notes, "SubmitJob", retrying("lost-out", 2))
    drive(h, notes, "lost-out", [Step.Place()])
    lose_and_wait(h, notes, "lost-out")
    drive(h, notes, "lost-out", [Step.Place(), Step.Start()])
    drive(h, notes, "lost-out", [Step.HostLost()])
    job = read(h, notes, "lost-out")
    notes.expect(
        state_is(job, WireState.JOB_STATE_LOST) and attempt_of(job) == 2,
        "a job whose attempts ran out ends lost on its last",
    )
    var out: List[Row] = [
        Row(1, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, True),
        Row(2, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, False),
    ]
    notes.expect(
        same_rows(history(job), out),
        "the last attempt is not retried: " + _text(history(job)),
    )
    notes.expect(
        _no_retry_time(job), "a job that ended shows no retry time"
    )
    result = result_of(h, notes, "lost-out")
    notes.expect(
        _result_is(result, WireState.JOB_STATE_LOST, 2),
        "the result of a lost job names its state and its last attempt",
    )
    notes.expect(
        not h.step("lost-out", Step.HostLost()),
        "a job that ended is not lost again",
    )

    _ = submitted(h, notes, "SubmitJob", single_attempt("lost-single"))
    drive(h, notes, "lost-single", to_running())
    drive(h, notes, "lost-single", [Step.HostLost()])
    job = read(h, notes, "lost-single")
    notes.expect(
        state_is(job, WireState.JOB_STATE_LOST) and attempt_of(job) == 1,
        "a job with a policy of one attempt ends lost on its only attempt",
    )
    var single: List[Row] = [Row(1, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, False)]
    notes.expect(
        same_rows(history(job), single),
        "its attempt is not retried: " + _text(history(job)),
    )

    _ = submitted(h, notes, "SubmitJob", spec("lost-bare"))
    for lost_count in range(1, Int(FARM_REQUEUES) + 1):
        drive(h, notes, "lost-bare", to_running())
        drive(h, notes, "lost-bare", [Step.HostLost()])
        job = read(h, notes, "lost-bare")
        var waited = wait_ms(job)
        notes.expect(
            state_is(job, WireState.JOB_STATE_QUEUED)
            and attempt_of(job) == UInt32(lost_count),
            "a job without a policy whose host is lost is queued again, loss "
            + String(lost_count),
        )
        notes.expect(
            (not waited) or waited.value() == 0,
            "the requeue of a job without a policy waits no time",
        )
    drive(h, notes, "lost-bare", to_running())
    drive(h, notes, "lost-bare", [Step.HostLost()])
    job = read(h, notes, "lost-bare")
    notes.expect(
        state_is(job, WireState.JOB_STATE_LOST)
        and attempt_of(job) == 1 + FARM_REQUEUES,
        "a job without a policy ends lost on its fourth attempt",
    )
    var bare: List[Row] = [
        Row(1, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, True),
        Row(2, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, True),
        Row(3, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, True),
        Row(4, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, False),
    ]
    notes.expect(
        same_rows(history(job), bare),
        "each attempt but the last is retried: " + _text(history(job)),
    )
    notes.verdict("RetryOnHostLoss")


def on_start_failure[H: JobHarness](mut h: H) raises:
    """The start failure rows: a retried start that timed out, one that runs
    out of attempts, a job with a policy of one attempt, a job without a
    policy, which the service requeues at once until it has run
    `1 + FARM_REQUEUES` attempts, and a job whose start cannot fail any
    more."""
    var notes = Notes()

    _ = submitted(h, notes, "SubmitJob", retrying("slow-once", 2))
    drive(h, notes, "slow-once", [Step.Place(), Step.StartFailed()])
    var job = read(h, notes, "slow-once")
    notes.expect(
        state_is(job, WireState.JOB_STATE_QUEUED) and attempt_of(job) == 1,
        "a job whose start timed out with attempts left is queued again",
    )
    var slow: List[Row] = [Row(1, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, True)]
    notes.expect(
        same_rows(history(job), slow),
        "the attempt is in the history as retried: " + _text(history(job)),
    )
    var named = (
        Bool(job)
        and len(job.value().attempt_history) > 0
        and job.value().attempt_history[0].start_failure.value
        == StartFailureCode.START_FAILURE_CODE_START_TIMEOUT
    )
    notes.expect(named, "the attempt names its start failure")
    notes.expect(
        waits_within_policy(job), "the retry waits within the policy"
    )
    h.advance(MAX_WAIT * NS_PER_SECOND)
    drive(h, notes, "slow-once", [Step.Place(), Step.Start()])
    drive(h, notes, "slow-once", [Step.StartFailed()])
    job = read(h, notes, "slow-once")
    notes.expect(
        state_is(job, WireState.JOB_STATE_FAILED_TO_START)
        and attempt_of(job) == 2,
        "a job whose attempts ran out ends failed to start on its last",
    )
    notes.expect(
        Bool(job)
        and job.value().start_failure.value
        == StartFailureCode.START_FAILURE_CODE_START_TIMEOUT,
        "the job names its start failure",
    )
    var out: List[Row] = [
        Row(1, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, True),
        Row(2, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, False),
    ]
    notes.expect(
        same_rows(history(job), out),
        "the last attempt is not retried: " + _text(history(job)),
    )
    var result = result_of(h, notes, "slow-once")
    notes.expect(
        _result_is(result, WireState.JOB_STATE_FAILED_TO_START, 2),
        "the result names the state and the last attempt",
    )

    _ = submitted(h, notes, "SubmitJob", single_attempt("slow-single"))
    drive(h, notes, "slow-single", [Step.Place(), Step.StartFailed()])
    job = read(h, notes, "slow-single")
    notes.expect(
        state_is(job, WireState.JOB_STATE_FAILED_TO_START)
        and attempt_of(job) == 1,
        "a job with a policy of one attempt ends failed to start on its"
        " only attempt",
    )
    var single: List[Row] = [Row(1, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, False)]
    notes.expect(
        same_rows(history(job), single), "its attempt is not retried"
    )

    _ = submitted(h, notes, "SubmitJob", spec("slow-bare"))
    for failed in range(1, Int(FARM_REQUEUES) + 1):
        drive(h, notes, "slow-bare", [Step.Place(), Step.StartFailed()])
        job = read(h, notes, "slow-bare")
        notes.expect(
            state_is(job, WireState.JOB_STATE_QUEUED)
            and attempt_of(job) == UInt32(failed),
            "a job without a policy whose start failed is queued again,"
            " failure "
            + String(failed),
        )
    drive(h, notes, "slow-bare", [Step.Place(), Step.StartFailed()])
    job = read(h, notes, "slow-bare")
    notes.expect(
        state_is(job, WireState.JOB_STATE_FAILED_TO_START)
        and attempt_of(job) == 1 + FARM_REQUEUES,
        "a job without a policy ends failed to start on its fourth attempt",
    )
    var bare: List[Row] = [
        Row(1, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, True),
        Row(2, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, True),
        Row(3, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, True),
        Row(4, AttemptOutcome.ATTEMPT_OUTCOME_START_FAILED, False),
    ]
    notes.expect(
        same_rows(history(job), bare), "each attempt but the last is retried"
    )

    _ = submitted(h, notes, "SubmitJob", retrying("slow-running", 2))
    drive(h, notes, "slow-running", to_running())
    notes.expect(
        not h.step("slow-running", Step.StartFailed()),
        "the start of a job that runs has not failed",
    )
    job = read(h, notes, "slow-running")
    notes.expect(
        state_is(job, WireState.JOB_STATE_RUNNING),
        "a refused move leaves the job as it was",
    )
    notes.verdict("RetryOnStartFailure")


def not_on_nonzero_exit[H: JobHarness](mut h: H) raises:
    """A job that exits with a nonzero code ends failed, whatever its
    policy."""
    var notes = Notes()
    _ = submitted(h, notes, "SubmitJob", retrying("exits", 3))
    drive(h, notes, "exits", to_running())
    drive(h, notes, "exits", [Step.Exit(3)])
    var job = read(h, notes, "exits")
    notes.expect(
        state_is(job, WireState.JOB_STATE_FAILED) and attempt_of(job) == 1,
        "a nonzero exit ends the job failed, with attempts left",
    )
    var failed: List[Row] = [Row(1, AttemptOutcome.ATTEMPT_OUTCOME_FAILED, False)]
    notes.expect(
        same_rows(history(job), failed),
        "the attempt is not retried: " + _text(history(job)),
    )
    var shown_code = (
        Bool(job)
        and len(job.value().attempt_history) > 0
        and Bool(job.value().attempt_history[0].exit_code)
        and job.value().attempt_history[0].exit_code.value() == 3
    )
    notes.expect(shown_code, "the attempt shows its exit code")
    notes.expect(_no_retry_time(job), "no retry time is shown")
    var result = result_of(h, notes, "exits")
    var only = (
        _result_is(result, WireState.JOB_STATE_FAILED, 1)
        and Bool(result.value().exit_code)
        and result.value().exit_code.value() == 3
    )
    notes.expect(only, "the result is the only attempt's")
    notes.verdict("NoRetryOnNonzeroExit")


def not_on_cancel[H: JobHarness](mut h: H) raises:
    """A job whose cancel was asked for is not retried when its host is
    lost."""
    var notes = Notes()
    _ = submitted(h, notes, "SubmitJob", retrying("asked", 3))
    drive(h, notes, "asked", to_running())
    var job = cancelled(h, notes, "asked")
    notes.expect(
        Bool(job) and job.value().cancel_requested,
        "a cancel of a running job is only asked for",
    )
    drive(h, notes, "asked", [Step.HostLost()])
    job = read(h, notes, "asked")
    notes.expect(
        state_is(job, WireState.JOB_STATE_LOST) and attempt_of(job) == 1,
        "a cancel wins over a retry: the job ends lost on its first attempt",
    )
    var lost: List[Row] = [Row(1, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, False)]
    notes.expect(
        same_rows(history(job), lost),
        "the attempt is not retried: " + _text(history(job)),
    )
    notes.expect(
        Bool(job) and job.value().cancel_requested,
        "a job that ended lost still shows the cancel asked for",
    )
    notes.verdict("NoRetryOnCancel")


def callback_once[H: JobHarness](mut h: H) raises:
    """The callback of a job with attempts: armed through every retry, due at
    the final end, delivered once; a callback that names its deadline is due
    until the job's end plus it."""
    var notes = Notes()
    var armed = CallbackState.CALLBACK_STATE_ARMED
    var pending = CallbackState.CALLBACK_STATE_PENDING
    var delivered = CallbackState.CALLBACK_STATE_DELIVERED

    var sent = submitted(h, notes, "SubmitJob", calling("call-ok", 3))
    notes.expect(
        _callback_is(sent, armed, 0),
        "a job with a callback is armed when it is submitted",
    )
    var shows_url = (
        Bool(sent)
        and Bool(sent.value().spec)
        and Bool(sent.value().spec.value().callback)
        and len(sent.value().spec.value().callback.value().signing_key) == 0
        and sent.value().spec.value().callback.value().url.byte_length() > 0
    )
    notes.expect(shows_url, "the job shows its callback's URL and never its key")
    drive(h, notes, "call-ok", to_running())
    lose_and_wait(h, notes, "call-ok")
    var job = read(h, notes, "call-ok")
    notes.expect(
        _callback_is(job, armed, 0), "a retry does not make the callback due"
    )
    notes.expect(
        not h.step("call-ok", Step.DeliverCallback()),
        "no callback is delivered while the job waits for a retry",
    )
    drive(h, notes, "call-ok", to_running())
    job = read(h, notes, "call-ok")
    notes.expect(
        _callback_is(job, armed, 0),
        "the callback stays armed while the next attempt runs",
    )
    notes.expect(
        not h.step("call-ok", Step.DeliverCallback()),
        "no callback is delivered while the job runs",
    )
    drive(h, notes, "call-ok", [Step.Exit(0)])
    job = read(h, notes, "call-ok")
    notes.expect(
        _callback_is(job, pending, 0),
        "the callback is due when the job ends",
    )
    notes.expect(
        Bool(job)
        and Bool(job.value().callback_status)
        and Bool(job.value().callback_status.value().deadline_at_ms),
        "a callback that is due has its deadline",
    )
    drive(h, notes, "call-ok", [Step.DeliverCallback()])
    job = read(h, notes, "call-ok")
    notes.expect(
        _callback_is(job, delivered, 1),
        "the callback is delivered with one try",
    )
    notes.expect(
        Bool(job)
        and Bool(job.value().callback_status)
        and Bool(job.value().callback_status.value().delivered_at_ms),
        "a delivered callback shows when",
    )
    notes.expect(
        not h.step("call-ok", Step.DeliverCallback()),
        "a callback is delivered once",
    )

    _ = submitted(h, notes, "SubmitJob", calling("call-out", 2))
    drive(h, notes, "call-out", to_running())
    lose_and_wait(h, notes, "call-out")
    drive(h, notes, "call-out", to_running())
    job = read(h, notes, "call-out")
    notes.expect(
        _callback_is(job, armed, 0),
        "the callback is armed on the last attempt",
    )
    drive(h, notes, "call-out", [Step.HostLost()])
    job = read(h, notes, "call-out")
    notes.expect(
        state_is(job, WireState.JOB_STATE_LOST)
        and _callback_is(job, pending, 0),
        "a job lost on its last attempt has its callback due",
    )
    drive(h, notes, "call-out", [Step.DeliverCallback()])
    job = read(h, notes, "call-out")
    notes.expect(
        _callback_is(job, delivered, 1),
        "the callback of a lost job is delivered once",
    )

    _ = submitted(h, notes, "SubmitJob", calling("call-cancel", 3))
    drive(h, notes, "call-cancel", to_running())
    lose_and_wait(h, notes, "call-cancel")
    job = cancelled(h, notes, "call-cancel")
    notes.expect(
        state_is(job, WireState.JOB_STATE_CANCELLED) and attempt_of(job) == 1,
        "a cancel ends a job that waits for its retry at once, on the attempt"
        " that ended",
    )
    var lost: List[Row] = [Row(1, AttemptOutcome.ATTEMPT_OUTCOME_HOST_LOST, True)]
    notes.expect(
        same_rows(history(job), lost),
        "no attempt follows the cancel: " + _text(history(job)),
    )
    job = read(h, notes, "call-cancel")
    notes.expect(
        _callback_is(job, pending, 0),
        "the callback of a cancelled job is due",
    )
    notes.expect(
        not h.step("call-cancel", Step.Place()),
        "a cancelled job is not placed again",
    )
    drive(h, notes, "call-cancel", [Step.DeliverCallback()])
    job = read(h, notes, "call-cancel")
    notes.expect(
        _callback_is(job, delivered, 1),
        "the callback of a cancelled job is delivered once",
    )

    var asked = calling_until(
        "call-deadline", 1, Optional[UInt32](CALLBACK_DEADLINE_SECONDS)
    )
    _ = submitted(h, notes, "SubmitJob", asked^)
    drive(h, notes, "call-deadline", to_running())
    drive(h, notes, "call-deadline", [Step.Exit(0)])
    job = read(h, notes, "call-deadline")
    var ended = Optional[UInt64]()
    var deadline = Optional[UInt64]()
    if job:
        if job.value().times:
            ended = job.value().times.value().ended_at_ms
        if job.value().callback_status:
            deadline = job.value().callback_status.value().deadline_at_ms
    var asked_ms = UInt64(CALLBACK_DEADLINE_SECONDS) * 1000
    var due = (
        Bool(ended)
        and Bool(deadline)
        and deadline.value() == ended.value() + asked_ms
    )
    var ended_text = String("None")
    if ended:
        ended_text = "Some(" + String(ended.value()) + ")"
    var deadline_text = String("None")
    if deadline:
        deadline_text = "Some(" + String(deadline.value()) + ")"
    notes.expect(
        due,
        "a callback that names its deadline is due until the job's end plus"
        " it: ended "
        + ended_text
        + ", deadline "
        + deadline_text,
    )

    _ = submitted(h, notes, "SubmitJob", spec("call-none"))
    drive(h, notes, "call-none", to_running())
    drive(h, notes, "call-none", [Step.Exit(0)])
    job = read(h, notes, "call-none")
    notes.expect(
        not _has_callback_status(job),
        "a job that asked for no callback shows no status",
    )
    notes.expect(
        not h.step("call-none", Step.DeliverCallback()),
        "a job that asked for no callback has none to deliver",
    )
    notes.verdict("CallbackOnceAfterRetries")
