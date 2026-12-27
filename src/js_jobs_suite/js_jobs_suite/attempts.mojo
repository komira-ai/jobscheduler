# =============================================================================
# attempts.mojo: the checks of a job's attempts and of the callback operations
# on jobs that ask for no callback.
#
# The port of the checks of crates/js-jobs/src/suite/attempts.rs: what a retry
# is refused for (a host-memory end's bound among it), and the callback
# operations on a job that asks for none (no callback status, none due, an
# answer to a claim no row holds is stale and writes nothing). The helpers the
# checks of attempts_run.rs share are in common_attempts.mojo; this file keeps
# the ones only these four checks use (`host_memory`, `retry_and_run`,
# `HOST_MEMORY_ENDS`).
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; an assertion that
#   fails raises an `Error` whose text starts with `"<name>: "`, with the
#   message of Rust's assertion (see say.mojo).
# - A result the Rust code compares as `Result<T, JobStoreError>` is read by a
#   helper that catches the typed error (`_RowRead`, `_StatusRead`,
#   `_retry_error`, `_answer_error`) and compared as an optional error.
# - A time of `1 << 40` seconds is `StoreTime(UInt64.MAX)`: a store time holds
#   nanoseconds in a `UInt64` here, and the check only needs a time past every
#   callback's due time. `u32::MAX` is `UInt32.MAX` and `usize::MAX` is
#   `Int.MAX`.
# - The `?`-free `expect` calls of Rust are plain calls whose refusals raise an
#   `Error` that names the step.
# =============================================================================

from js_jobs.attempt import AttemptRecord, AttemptRow
from js_jobs.callback import CallbackClaim, Held
from js_jobs.error import JobStoreError
from js_jobs.ids import InstanceId
from js_jobs.record_rows import JobRecord
from js_jobs.states import AttemptOutcome, EndReason, JobState, ResultReason
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import (
    CallbackAnswer,
    FailureClass,
    JobId,
    RetryPolicy,
    SigningKey,
)

from .common_attempts import (
    job_of,
    now_of,
    place_and_run,
    retrying,
    running_spec,
    timed_out,
)
from .common_whole import injected
from .fixtures import full_spec, job_id, secs
from .harness import Rig, rig
from .say import check, expect_eq, expect_opt_eq


# ---- helpers of these checks ------------------------------------------------


struct _RowRead(Movable):
    """What `attempt_row` answered: the row, or the error."""

    # The row, when the call answered one.
    var row: Optional[AttemptRow]
    # The error, when the call failed.
    var error: Optional[JobStoreError]

    def __init__(
        out self, var row: Optional[AttemptRow], var error: Optional[JobStoreError]
    ):
        """A read's answer."""
        self.row = row^
        self.error = error^


def _row_read[B: Backend](rg: Rig[B], id: JobId, number: UInt32) -> _RowRead:
    """Reads attempt `number` of the job `id`, catching the store's error."""
    try:
        var row = rg.jobs.attempt_row(id, number)
        return _RowRead(row^, Optional[JobStoreError]())
    except e:
        return _RowRead(Optional[AttemptRow](), Optional[JobStoreError](e^))


def _expect_no_row[
    B: Backend
](rg: Rig[B], id: JobId, number: UInt32, name: String, what: String) raises:
    """Rust's `assert_eq!(rig.jobs.attempt_row(id, number), Ok(None), ..)`."""
    var read_ = _row_read(rg, id, number)
    if read_.error is not None:
        raise Error(
            name + ": " + what + " (left: Err(" + String(read_.error.value()) + "))"
        )
    check(read_.row is None, name, what + " (left: Ok(Some(..)), right: Ok(None))")


def _expect_row_error[
    B: Backend
](
    rg: Rig[B],
    id: JobId,
    number: UInt32,
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(rig.jobs.attempt_row(id, number), Err(want), ..)`."""
    var read_ = _row_read(rg, id, number)
    expect_opt_eq(read_.error, Optional[JobStoreError](want.copy()), name, what)


struct _StatusRead(Movable):
    """What `callback_status` answered: whether a status, or the error."""

    # Whether the call answered a status.
    var present: Bool
    # The error, when the call failed.
    var error: Optional[JobStoreError]

    def __init__(out self, present: Bool, var error: Optional[JobStoreError]):
        """A read's answer."""
        self.present = present
        self.error = error^


def _status_read[B: Backend](rg: Rig[B], id: JobId) -> _StatusRead:
    """Reads the callback status of the job `id`, catching the store's
    error."""
    try:
        var status = rg.jobs.callback_status(id)
        return _StatusRead(status is not None, Optional[JobStoreError]())
    except e:
        return _StatusRead(False, Optional[JobStoreError](e^))


def _expect_no_status[
    B: Backend
](rg: Rig[B], id: JobId, name: String, what: String) raises:
    """Rust's `assert_eq!(rig.jobs.callback_status(id), Ok(None), ..)`."""
    var read_ = _status_read(rg, id)
    if read_.error is not None:
        raise Error(
            name + ": " + what + " (left: Err(" + String(read_.error.value()) + "))"
        )
    check(not read_.present, name, what + " (left: Ok(Some(..)), right: Ok(None))")


def _expect_status_error[
    B: Backend
](
    rg: Rig[B], id: JobId, want: JobStoreError, name: String, what: String
) raises:
    """Rust's `assert_eq!(rig.jobs.callback_status(id), Err(want), ..)`."""
    var read_ = _status_read(rg, id)
    expect_opt_eq(read_.error, Optional[JobStoreError](want.copy()), name, what)


def _retry_error[
    B: Backend
](
    rg: Rig[B], id: JobId, end: AttemptRecord, not_before: StoreTime
) -> Optional[JobStoreError]:
    """The error `retry_txn` of the job `id` fails with, nothing when it
    succeeds."""
    try:
        _ = rg.jobs.retry_txn(id, end.copy(), not_before)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _expect_retry_error[
    B: Backend
](
    rg: Rig[B],
    id: JobId,
    end: AttemptRecord,
    not_before: StoreTime,
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(rig.jobs.retry_txn(..), Err(want), ..)`."""
    expect_opt_eq(
        _retry_error(rg, id, end, not_before),
        Optional[JobStoreError](want.copy()),
        name,
        what,
    )


def _retry[
    B: Backend
](
    rg: Rig[B], id: JobId, end: AttemptRecord, not_before: StoreTime, what: String
) raises -> JobRecord:
    """A retry that the store takes; `what` names it when it is refused."""
    try:
        return rg.jobs.retry_txn(id, end.copy(), not_before)
    except e:
        raise Error(what + ": " + String(e))


def _free[
    B: Backend
](rg: Rig[B], id: JobId, reason: EndReason, what: String) raises:
    """Frees the allocation of the job `id`; `what` names the step when it is
    refused."""
    try:
        _ = rg.jobs.free(id, reason)
    except e:
        raise Error(what + ": " + String(e))


def _request_cancel[
    B: Backend
](rg: Rig[B], id: JobId, what: String) raises:
    """Asks for the cancel of the job `id`; `what` names the step when it is
    refused."""
    try:
        _ = rg.jobs.request_cancel(id)
    except e:
        raise Error(what + ": " + String(e))


def _illegal_to_queued(id: JobId, from_state: JobState) -> JobStoreError:
    """The refusal of a retry of the job `id` in `from_state`: the move to
    queued is not one."""
    return JobStoreError.illegal_transition(id, from_state, JobState.Queued)


# ---- a retry's refusals -----------------------------------------------------


def a_retry_is_refused_as_an_illegal_move_and_writes_nothing[
    B: Backend
](backend: B) raises:
    """A retry of a job that is queued, or running with a policy of one attempt
    (the opt-out of the default requeue, which a job with no policy has), a
    policy of none, no attempt left, or a cancel asked for, or that is
    cancelled, is refused as the move from its state to queued; a retry of a
    job that does not exist is not found, and one whose read fails is the
    store's error; every row and the commit counters read back as before each.
    A policy of two at the first attempt, and the largest count, are accepted.
    Catches a retry that takes a job its policy has no attempt left for, one
    that ignores a cancel, and a retry that writes before it refuses."""
    var name = String("a_retry_is_refused_as_an_illegal_move_and_writes_nothing")
    var rg = rig(backend)
    var queued = rg.queue("ry-queued")
    var opt_out = full_spec()
    opt_out.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=1,
            initial_backoff_ns=Optional[UInt64](),
            max_backoff_ns=Optional[UInt64](),
        )
    )
    var running = running_spec(rg, "ry-running", opt_out)
    var one = running_spec(rg, "ry-one", retrying(1))
    var zero = running_spec(rg, "ry-zero", retrying(0))
    var last = running_spec(rg, "ry-last", retrying(2))
    var not_before = StoreTime(secs(3600))
    var first = _retry(rg, last, timed_out(), not_before, "a retry at attempt 1 of 2")
    expect_eq(first.state, JobState.Queued, name, "attempt 1 of 2")
    _free(rg, last, EndReason.StartTimeout, "frees the first attempt's allocation")
    place_and_run(rg, last)
    expect_eq(
        job_of(rg, last).attempt.number(),
        UInt32(2),
        name,
        "the second attempt was not counted",
    )
    var asked = running_spec(rg, "ry-asked", retrying(3))
    _request_cancel(rg, asked, "a running job's cancel")
    var cancelled_job = rg.queue("ry-cancelled")
    _request_cancel(rg, cancelled_job, "a queued job's cancel")
    rg.tick()
    var ids = List[JobId]()
    var froms = List[JobState]()
    ids.append(queued.copy())
    froms.append(JobState.Queued)
    ids.append(running.copy())
    froms.append(JobState.Running)
    ids.append(one.copy())
    froms.append(JobState.Running)
    ids.append(zero.copy())
    froms.append(JobState.Running)
    ids.append(last.copy())
    froms.append(JobState.Running)
    ids.append(asked.copy())
    froms.append(JobState.Running)
    ids.append(cancelled_job.copy())
    froms.append(JobState.Cancelled)
    for i in range(len(ids)):
        var before = rg.snapshot()
        _expect_retry_error(
            rg,
            ids[i],
            timed_out(),
            not_before,
            _illegal_to_queued(ids[i], froms[i]),
            name,
            String(ids[i]),
        )
        expect_eq(
            rg.snapshot(), before, name, String(ids[i]) + " changed the store"
        )
    var absent = job_id("ry-absent")
    _expect_retry_error(
        rg,
        absent,
        timed_out(),
        not_before,
        JobStoreError.not_found(absent),
        name,
        "an absent job",
    )
    var retryable = running_spec(rg, "ry-retryable", retrying(3))
    var before = rg.snapshot()
    rg.store[].fail_read_after(0)
    _expect_retry_error(
        rg, retryable, timed_out(), not_before, injected(), name, "a failed read"
    )
    expect_eq(rg.snapshot(), before, name, "a failed read changed the store")
    var largest = running_spec(rg, "ry-largest", retrying(UInt32.MAX))
    var taken = _retry(
        rg,
        largest,
        timed_out(),
        not_before,
        "a policy of the largest count leaves an attempt",
    )
    check(
        taken.state == JobState.Queued and len(taken.attempt.history()) == 1,
        name,
        "the largest count",
    )


def host_memory() -> AttemptRecord:
    """The end of an attempt the kernel ended for its host's memory."""
    return AttemptRecord(
        outcome=AttemptOutcome.Failed,
        exit_code=Optional[Int32](Int32(137)),
        reason=Optional[ResultReason](ResultReason.HostMemory),
        start_failure=None,
        start_failure_detail=None,
        usage=None,
    )


def retry_and_run[
    B: Backend
](rg: Rig[B], id: JobId, end: AttemptRecord, freed: EndReason) raises:
    """Retries the running job `id` for `end`, placeable at once, then frees
    the attempt's allocation for `freed` and places and runs the next
    attempt."""
    var queued = _retry(rg, id, end, now_of(rg), "the retry is taken")
    check(
        queued.state == JobState.Queued,
        "retry_and_run",
        "the retried job is queued",
    )
    _free(rg, id, freed, "frees the attempt")
    place_and_run(rg, id)


# How many attempts of one job the kernel ends for their host's memory in
# `a_host_memory_retry_needs_no_policy_and_has_no_bound`: more than a few, so a
# bound on them shows.
comptime HOST_MEMORY_ENDS: UInt32 = 6


def a_host_memory_retry_needs_no_policy_and_has_no_bound[
    B: Backend
](backend: B) raises:
    """A retry of an attempt the kernel ended for its host's memory is taken
    whatever the job's retry policy (none here) and however many such attempts
    were run again before; it is refused as the move to queued, writing
    nothing, for a job whose cancel was asked for. Under a policy of two
    attempts, a host-memory attempt does not count: the policy's retry of
    attempt 2 is taken (its first attempt by the policy's count), and its retry
    of attempt 3 is refused (its last). Catches a host-memory end that needs a
    policy, one that ends the job after a count of them, one that ignores a
    cancel, and one that eats the policy's attempts."""
    var name = String("a_host_memory_retry_needs_no_policy_and_has_no_bound")
    var rg = rig(backend)
    var no_policy = full_spec()
    no_policy.retry = Optional[RetryPolicy]()
    var unbounded = running_spec(rg, "hm-unbounded", no_policy)
    for _ in range(Int(HOST_MEMORY_ENDS)):
        retry_and_run(rg, unbounded, host_memory(), EndReason.Exited)
    var job = job_of(rg, unbounded)
    check(
        job.attempt.number() == HOST_MEMORY_ENDS + 1
        and job.attempt.host_memory() == HOST_MEMORY_ENDS,
        name,
        "each host-memory attempt was run again",
    )
    expect_eq(
        job.attempt.policy_number(),
        UInt32(1),
        name,
        "none is the policy's",
    )
    var asked = running_spec(rg, "hm-asked", no_policy)
    _request_cancel(rg, asked, "a running job's cancel")
    rg.tick()
    var before = rg.snapshot()
    _expect_retry_error(
        rg,
        asked,
        host_memory(),
        now_of(rg),
        _illegal_to_queued(asked, JobState.Running),
        name,
        "a cancel wins",
    )
    expect_eq(rg.snapshot(), before, name, "the refusal changed the store")

    var two = running_spec(rg, "hm-two", retrying(2))
    retry_and_run(rg, two, host_memory(), EndReason.Exited)
    retry_and_run(rg, two, timed_out(), EndReason.StartTimeout)
    job = job_of(rg, two)
    check(
        job.attempt.number() == 3 and job.attempt.policy_number() == 2,
        name,
        "the host-memory attempt is not the policy's",
    )
    before = rg.snapshot()
    _expect_retry_error(
        rg,
        two,
        timed_out(),
        now_of(rg),
        _illegal_to_queued(two, JobState.Running),
        name,
        "the policy's last attempt",
    )
    expect_eq(rg.snapshot(), before, name, "the refusal changed the store")


# ---- callbacks and attempt rows of jobs that have none ----------------------


def no_job_has_an_attempt_row_or_a_callback_yet[B: Backend](backend: B) raises:
    """No job has an attempt row (its first attempt and the largest number
    alike) or a callback, and no callback is due for any instance, however many
    it asks for; a job that does not exist is not found and a failed read is
    the store's error; nothing is written. Catches an attempt row or callback
    status made up for a job that has none, a claim that hands out a callback
    no job asked for, and a read that writes."""
    var name = String("no_job_has_an_attempt_row_or_a_callback_yet")
    var rg = rig(backend)
    var queued = rg.queue("ac-queued")
    var running = rg.running("ac-running")
    rg.tick()
    var before = rg.snapshot()
    var jobs = List[JobId]()
    jobs.append(queued.copy())
    jobs.append(running.copy())
    var numbers = List[UInt32]()
    numbers.append(0)
    numbers.append(1)
    numbers.append(2)
    numbers.append(UInt32.MAX)
    for j in range(len(jobs)):
        for n in range(len(numbers)):
            _expect_no_row(
                rg,
                jobs[j],
                numbers[n],
                name,
                String(jobs[j]) + " attempt " + String(numbers[n]),
            )
        _expect_no_status(rg, jobs[j], name, String(jobs[j]))
    var now = StoreTime(UInt64.MAX)
    var limits = List[Int]()
    limits.append(0)
    limits.append(1)
    limits.append(Int.MAX)
    for i in range(len(limits)):
        var claimed: List[CallbackClaim]
        try:
            claimed = rg.jobs.claim_callbacks(
                InstanceId("server-a"), now, limits[i]
            )
        except e:
            raise Error(
                name + ": a claim of " + String(limits[i]) + " (error: " + String(e) + ")"
            )
        check(
            len(claimed) == 0,
            name,
            "a claim of " + String(limits[i]) + " handed out a callback",
        )
    expect_eq(rg.snapshot(), before, name, "a read changed the store")

    var absent = job_id("ac-absent")
    _expect_row_error(
        rg,
        absent,
        1,
        JobStoreError.not_found(absent),
        name,
        "an absent job's attempt",
    )
    _expect_status_error(
        rg,
        absent,
        JobStoreError.not_found(absent),
        name,
        "an absent job's callback",
    )
    rg.store[].fail_read_after(0)
    _expect_row_error(
        rg, running, 1, injected(), name, "a failed read of an attempt"
    )
    rg.store[].fail_read_after(0)
    _expect_status_error(
        rg, running, injected(), name, "a failed read of a callback"
    )
    expect_eq(rg.snapshot(), before, name, "a failed read changed the store")


def _answer_error[
    B: Backend
](
    rg: Rig[B], claim: CallbackClaim, answer: CallbackAnswer, now: StoreTime
) -> Optional[JobStoreError]:
    """The error `answer_callback` fails with, nothing when it succeeds."""
    try:
        rg.jobs.answer_callback(claim, answer, now)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def an_answer_to_a_claim_no_row_holds_is_stale[B: Backend](backend: B) raises:
    """An answer of each kind to a claim that no callback row holds (a
    delivery, an abandon and each class of failure) is refused as stale for its
    job, and writes nothing. Catches an answer to a claim no row holds that is
    taken, or that writes."""
    var name = String("an_answer_to_a_claim_no_row_holds_is_stale")
    var rg = rig(backend)
    var job = rg.queue("an-job")
    rg.tick()
    var key_bytes = List[UInt8]()
    for _ in range(32):
        key_bytes.append(UInt8(ord("k")))
    var key: SigningKey
    try:
        key = SigningKey.new(key_bytes^)
    except e:
        raise Error("a key: " + String(e))
    var claim = CallbackClaim(
        job=job.copy(),
        url=String("https://hooks.example/js-done/ref-1"),
        key=key^,
        webhook_id=String("bXNnX2lk"),
        held=Held(by=InstanceId("server-a"), tries=1),
    )
    var answers = List[CallbackAnswer]()
    answers.append(CallbackAnswer.Delivered())
    answers.append(CallbackAnswer.Abandoned())
    answers.append(CallbackAnswer.Failed(FailureClass.RefusedAddress))
    answers.append(CallbackAnswer.Failed(FailureClass.Failed))
    var now = StoreTime(secs(60))
    for i in range(len(answers)):
        var before = rg.snapshot()
        expect_opt_eq(
            _answer_error(rg, claim, answers[i], now),
            Optional[JobStoreError](JobStoreError.stale(job)),
            name,
            String(answers[i]),
        )
        expect_eq(
            rg.snapshot(),
            before,
            name,
            String(answers[i]) + " changed the store",
        )
