# =============================================================================
# attempts_run_a.mojo: the first checks of the attempts of a job through its
# life, and the helpers every check of attempts_run_b.mojo and
# attempts_run_c.mojo shares.
#
# The port of the first four checks of crates/js-jobs/src/suite/attempts_run.rs
# (job_that_exits_ends_after_one_attempt,
# a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts,
# a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result and
# a_resubmit_with_another_policy_conflicts) and of the helpers of that file's
# checks that are not in the shared `common_*.mojo` files.
#
# Differences from the Rust code:
# - A check is generic over the back end (`B: Backend`), as the Rust checks are
#   over `Backend`; it raises an `Error` that starts with the check's name.
# - A Rust `Result<_, JobStoreError>` compared with `assert_eq!` is, here, the
#   `Optional[JobStoreError]` the helpers `retry_error`, `cancel_error` and
#   `submit_error` answer (None when the call did not fail).
# - A `Duration` is a `UInt64` of nanoseconds (`secs` of fixtures.mojo); the
#   fields of `RetryPolicy` that hold one end in `_ns`.
# - The `history` function Rust passes to `fail_prepare_with` and
#   `requeue_held` is the `Beside` struct `HistoryRows`.
# - Rust's `.expect(..)` is a helper that raises `Error(<what>: <error>)`.
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.attempt import (
    AttemptRecord,
    AttemptRow,
    AttemptUsage,
    FARM_REQUEUES,
)
from js_jobs.error import JobStoreError
from js_jobs.record import JobSpec
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobEnd
from js_jobs.states import (
    AttemptOutcome,
    EndReason,
    JobState,
    ResultReason,
)
from js_jobs.store.jobs import Beside, Row
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import JobId, MemorySeries, RetryPolicy

from .common_attempts import (
    job_of,
    now_of,
    place_and_run,
    retrying,
    running_spec,
    submit,
    timed_out,
)
from .common_whole import history
from .fixtures import (
    attempt_end,
    exited,
    first_ended,
    full_spec,
    host,
    job_id,
    output,
    policy,
    secs,
    share,
)
from .harness import Rig, rig
from .say import check, expect_eq, expect_opt_eq


struct HistoryRows(Beside, Copyable, Movable):
    """The `Beside` of the checks of this file: the rows `history` gives, one
    per freed allocation (Rust passes the function `history`)."""

    def __init__(out self):
        """A `Beside` that writes the history rows."""
        pass

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """The rows to write with the free of `allocation`."""
        return history(allocation)


def ended_ok[
    B: Backend
](rg: Rig[B], id: JobId, end: JobEnd, what: String) raises -> JobRecord:
    """`end_job(id, end)`, which must succeed (Rust's `.expect(what)`)."""
    try:
        return rg.jobs.end_job(id, end)
    except e:
        raise Error(what + ": " + String(e))


def freed_ok[
    B: Backend
](rg: Rig[B], id: JobId, reason: EndReason, what: String) raises:
    """`free(id, reason)`, which must succeed."""
    try:
        _ = rg.jobs.free(id, reason)
    except e:
        raise Error(what + ": " + String(e))


def moved_ok[
    B: Backend
](
    rg: Rig[B], id: JobId, expected: JobState, next: JobState, what: String
) raises -> JobRecord:
    """`transition(id, expected, next)`, which must succeed."""
    try:
        return rg.jobs.transition(id, expected, next)
    except e:
        raise Error(what + ": " + String(e))


def placed_ok[
    B: Backend
](rg: Rig[B], id: JobId, on: String, what: String) raises -> JobRecord:
    """`place(id, on, share)`, which must succeed: the job as placed."""
    try:
        var placed = rg.jobs.place(id, host(on), share())
        return placed[0].copy()
    except e:
        raise Error(what + ": " + String(e))


def retried_ok[
    B: Backend
](
    rg: Rig[B], id: JobId, end: AttemptRecord, not_before: StoreTime, what: String
) raises -> JobRecord:
    """`retry_txn(id, end, not_before)`, which must succeed."""
    try:
        return rg.jobs.retry_txn(id, end.copy(), not_before)
    except e:
        raise Error(what + ": " + String(e))


def retry_error[
    B: Backend
](
    rg: Rig[B], id: JobId, end: AttemptRecord, not_before: StoreTime
) -> Optional[JobStoreError]:
    """The error `retry_txn(id, end, not_before)` answers, None when it
    succeeds."""
    try:
        _ = rg.jobs.retry_txn(id, end.copy(), not_before)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def cancel_error[B: Backend](rg: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error `request_cancel(id)` answers, None when it succeeds."""
    try:
        _ = rg.jobs.request_cancel(id)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def submit_ok[
    B: Backend
](rg: Rig[B], id: JobId, spec: JobSpec, what: String) raises -> Bool:
    """`submit(id, spec)`, which must succeed: whether it recorded the job."""
    try:
        return submit(rg, id, spec)
    except e:
        raise Error(what + ": " + String(e))


def submit_error[
    B: Backend
](rg: Rig[B], id: JobId, spec: JobSpec) -> Optional[JobStoreError]:
    """The error `submit(id, spec)` answers, None when it succeeds."""
    try:
        _ = submit(rg, id, spec)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def keys_under[
    B: Backend
](rg: Rig[B], prefix: String) raises -> List[String]:
    """The keys of the rows under `prefix`, in order."""
    try:
        var found = rg.store[].scan_prefix(prefix)
        var out = List[String]()
        for i in range(len(found)):
            out.append(found[i].key.copy())
        return out^
    except e:
        raise Error("scans: " + String(e))


def usages_of(job: JobRecord) -> List[Optional[AttemptUsage]]:
    """The usage each attempt in the job's history ended with."""
    var out = List[Optional[AttemptUsage]]()
    var attempts = job.attempt.history()
    for i in range(len(attempts)):
        out.append(attempts[i].end.usage.copy())
    return out^


def _usages_are(
    got: List[Optional[AttemptUsage]], want: List[Optional[AttemptUsage]]
) -> Bool:
    """Whether the two lists hold equal usages in order."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if not _opt_eq(got[i], want[i]):
            return False
    return True


def job_that_exits_ends_after_one_attempt[B: Backend](backend: B) raises:
    """A job with no retry policy that is placed, runs and exits has one
    attempt: its exit is its own end, which no requeue follows, so it ends as a
    job always has (its state and result), its attempt number is 1, its history
    is the one attempt with its host and times, and its attempt row holds that
    host and those times, with no row for a second attempt; a retry of it once
    ended is refused. Catches an exit that is retried, an end that does not
    append the attempt it ended, and an attempt row not written with the
    end."""
    var name = String("job_that_exits_ends_after_one_attempt")
    var rg = rig(backend)
    var spec = full_spec()
    spec.retry = Optional[RetryPolicy]()
    var id = running_spec(rg, "np-job", spec)
    var before = job_of(rg, id)
    var ended = ended_ok(rg, id, exited(0), "the exit ends")
    check(ended.ended_at is not None, name, "an ended job has an end time")
    var at = ended.ended_at.value()
    expect_eq(ended.state, JobState.Succeeded, name, "the state")
    var result_ok = False
    if ended.result is not None:
        ref result = ended.result.value()
        result_ok = (
            _opt_eq(result.exit_code, Optional[Int32](0))
            and result.reason == ResultReason.Exit
        )
    check(result_ok, name, "the result")
    expect_eq(ended.attempt.number(), UInt32(1), name, "the attempt number")
    var end = attempt_end(
        AttemptOutcome.Succeeded,
        Optional[Int32](0),
        Optional[ResultReason](ResultReason.Exit),
        None,
    )
    check(
        ended.attempt == first_ended(before, at, end, False),
        name,
        "the history is not the one attempt",
    )
    check(job_of(rg, id) == ended, name, "the stored job")
    check(before.placed_at is not None, name, "a placed job")
    var row: Optional[AttemptRow]
    try:
        row = rg.jobs.attempt_row(id, 1)
    except e:
        raise Error(name + ": the first attempt's row: " + String(e))
    var want = AttemptRow(
        host=host("host-a"), placed_at=before.placed_at.value(), ended_at=at
    )
    check(
        row is not None and row.value() == want,
        name,
        "the first attempt's row",
    )
    var second: Optional[AttemptRow]
    try:
        second = rg.jobs.attempt_row(id, 2)
    except e:
        raise Error(name + ": a second attempt's row: " + String(e))
    check(second is None, name, "a second attempt's row")
    var refused = retry_error(rg, id, timed_out(), at)
    check(
        refused is not None
        and refused.value().is_illegal_transition()
        and refused.value().from_state == JobState.Succeeded,
        name,
        "a retry of an ended job",
    )


def a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts[
    B: Backend
](backend: B) raises:
    """A job with no retry policy is requeued as the same job on a farm fault,
    at once, until it has run four attempts (`1 + FARM_REQUEUES`): its first
    three retries are taken, each leaving the job queued with its id and its
    original submit time, its attempt number one higher and the policy's count
    the same, its next placement not before the time given (no wait); the retry
    of its fourth attempt is refused as the move to queued, writing nothing. A
    job whose policy is one attempt (the opt-out) is refused at its first.
    Catches a default that requeues a job without bound or not at all, one that
    waits, one that makes a new job of the requeue, and an opt-out the default
    overrides."""
    var name = String(
        "a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts"
    )
    var rg = rig(backend)
    var spec = full_spec()
    spec.retry = Optional[RetryPolicy]()
    var id = running_spec(rg, "np-requeue", spec)
    var submitted = job_of(rg, id).submitted_at
    for index in range(1, Int(FARM_REQUEUES) + 1):
        var taken = UInt32(index)
        var not_before = now_of(rg)
        var queued = retried_ok(
            rg,
            id,
            timed_out(),
            not_before,
            "a farm fault requeues a job without a policy",
        )
        check(queued.state == JobState.Queued, name, "requeue " + String(taken))
        check(queued.id == id, name, "requeue " + String(taken) + ": the same job")
        check(
            queued.submitted_at == submitted,
            name,
            "requeue " + String(taken) + ": its place",
        )
        check(
            _opt_eq(
                queued.attempt.retry_not_before(),
                Optional[StoreTime](not_before),
            ),
            name,
            "requeue " + String(taken) + ": at once",
        )
        freed_ok(rg, id, EndReason.StartTimeout, "frees the attempt")
        place_and_run(rg, id)
        expect_eq(
            job_of(rg, id).attempt.number(),
            taken + 1,
            name,
            "requeue " + String(taken) + ": the attempt number",
        )
    var before = rg.snapshot()
    var fourth = retry_error(rg, id, timed_out(), now_of(rg))
    expect_opt_eq(
        fourth,
        Optional[JobStoreError](
            JobStoreError.illegal_transition(
                id.copy(), JobState.Running, JobState.Queued
            )
        ),
        name,
        "the fourth attempt's requeue",
    )
    check(rg.snapshot() == before, name, "the refusal wrote")

    var opt_out = full_spec()
    opt_out.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=1,
            initial_backoff_ns=Optional[UInt64](),
            max_backoff_ns=Optional[UInt64](),
        )
    )
    var one = running_spec(rg, "np-opt-out", opt_out)
    var refused = retry_error(rg, one, timed_out(), now_of(rg))
    check(
        refused is not None and refused.value().is_illegal_transition(),
        name,
        "a policy of one attempt",
    )


def a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result[
    B: Backend
](backend: B) raises:
    """An attempt retried with what its host reported it used keeps it in the
    job's history, as stored, through the next attempt and the job's end; the
    attempt that ends the job keeps no usage of its own, which the job's result
    holds. Catches a retry that drops the usage on the way to the row, a later
    write of the job that loses it, and an end that stores the result's usage
    twice."""
    var name = String(
        "a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result"
    )
    var rg = rig(backend)
    var id = running_spec(rg, "ku-job", retrying(3))
    var points = List[UInt32]()
    points.append(512)
    points.append(3072)
    points.append(6144)
    var made = MemorySeries.new(1, points^, 3_000_000, False)
    check(made is not None, name, "a well-formed series")
    var used = AttemptUsage(
        peak_memory_bytes=Optional[UInt64](UInt64(6) << 30),
        peak_swap_bytes=Optional[UInt64](UInt64(1) << 30),
        memory_series=Optional[MemorySeries](made.value().copy()),
    )
    var killed = attempt_end(
        AttemptOutcome.Failed,
        Optional[Int32](137),
        Optional[ResultReason](ResultReason.HostMemory),
        None,
    )
    killed.usage = Optional[AttemptUsage](used.copy())
    _ = retried_ok(
        rg,
        id,
        killed,
        now_of(rg),
        "a running job with attempts left is retried",
    )
    var first = List[Optional[AttemptUsage]]()
    first.append(Optional[AttemptUsage](used.copy()))
    check(
        _usages_are(usages_of(job_of(rg, id)), first),
        name,
        "the retried attempt",
    )
    freed_ok(rg, id, EndReason.StartTimeout, "frees the allocation")
    rg.tick()
    place_and_run(rg, id)
    var ended = ended_ok(rg, id, exited(0), "the exit ends")
    var both = List[Optional[AttemptUsage]]()
    both.append(Optional[AttemptUsage](used.copy()))
    both.append(Optional[AttemptUsage]())
    check(
        _usages_are(usages_of(ended), both),
        name,
        "the history once the job ended",
    )
    check(job_of(rg, id) == ended, name, "the stored job")
    check(ended.result is not None, name, "an exit has a result")
    var peak = Optional[UInt64]()
    if ended.result.value().usage is not None:
        peak = Optional[UInt64](
            ended.result.value().usage.value().peak_memory_bytes
        )
    check(
        _opt_eq(peak, Optional[UInt64](UInt64(64) << 20)),
        name,
        "the result's usage",
    )
    check(
        _opt_eq(
            AttemptRecord.of_end(exited(0)).usage, AttemptUsage.of(output())
        ),
        name,
        "the end's own record",
    )


def a_resubmit_with_another_policy_conflicts[B: Backend](backend: B) raises:
    """A job submitted again under its id with the same retry policy is the
    same job (not created); another attempt count, another first or longest
    wait, an absent wait, no policy where there was one and a policy where
    there was none are an id conflict that writes nothing, also once the job
    ended and its files are digests. The callback half of the comparison
    belongs to the callback task and is not checked here. Catches a spec
    comparison that leaves the policy out, or reads it as a priority is
    read."""
    var name = String("a_resubmit_with_another_policy_conflicts")
    var rg = rig(backend)
    var id = job_id("rs-job")
    check(submit_ok(rg, id, full_spec(), name + ": first"), name, "first")
    var whats = List[String]()
    var retries = List[Optional[RetryPolicy]]()
    whats.append("a larger count")
    retries.append(Optional[RetryPolicy](policy(4)))
    whats.append("a smaller count")
    retries.append(Optional[RetryPolicy](policy(2)))
    var first_wait = policy(3)
    first_wait.initial_backoff_ns = Optional[UInt64](secs(6))
    whats.append("another first wait")
    retries.append(Optional[RetryPolicy](first_wait))
    var longest = policy(3)
    longest.max_backoff_ns = Optional[UInt64](secs(61))
    whats.append("another longest wait")
    retries.append(Optional[RetryPolicy](longest))
    var no_first = policy(3)
    no_first.initial_backoff_ns = Optional[UInt64]()
    whats.append("an absent first wait")
    retries.append(Optional[RetryPolicy](no_first))
    var no_longest = policy(3)
    no_longest.max_backoff_ns = Optional[UInt64]()
    whats.append("an absent longest wait")
    retries.append(Optional[RetryPolicy](no_longest))
    whats.append("no policy")
    retries.append(Optional[RetryPolicy]())
    for i in range(len(whats)):
        var before = rg.snapshot()
        var other = full_spec()
        other.retry = retries[i].copy()
        expect_opt_eq(
            submit_error(rg, id, other),
            Optional[JobStoreError](JobStoreError.job_id_conflict(id.copy())),
            name,
            whats[i],
        )
        check(rg.snapshot() == before, name, whats[i] + " wrote")
    check(
        not submit_ok(rg, id, full_spec(), name + ": the same policy"),
        name,
        "the same policy",
    )

    var bare = job_id("rs-none")
    var none = full_spec()
    none.retry = Optional[RetryPolicy]()
    check(submit_ok(rg, bare, none, name + ": none"), name, "none")
    check(
        not submit_ok(rg, bare, none, name + ": the same absence of a policy"),
        name,
        "the same absence of a policy",
    )
    expect_opt_eq(
        submit_error(rg, bare, full_spec()),
        Optional[JobStoreError](JobStoreError.job_id_conflict(bare.copy())),
        name,
        "a policy where there was none",
    )

    var done = running_spec(rg, "rs-ended", full_spec())
    _ = ended_ok(rg, done, exited(0), "the exit ends")
    check(
        job_of(rg, done).spec.files.is_digests(),
        name,
        "the ended job keeps its files' contents",
    )
    check(
        not submit_ok(rg, done, full_spec(), name + ": the same policy after the end"),
        name,
        "the same policy after the end",
    )
    var after_whats = List[String]()
    var after_retries = List[Optional[RetryPolicy]]()
    after_whats.append("another count")
    after_retries.append(Optional[RetryPolicy](policy(4)))
    after_whats.append("no policy")
    after_retries.append(Optional[RetryPolicy]())
    for i in range(len(after_whats)):
        var spec = full_spec()
        spec.retry = after_retries[i].copy()
        expect_opt_eq(
            submit_error(rg, done, spec),
            Optional[JobStoreError](JobStoreError.job_id_conflict(done.copy())),
            name,
            after_whats[i] + " after the end",
        )
