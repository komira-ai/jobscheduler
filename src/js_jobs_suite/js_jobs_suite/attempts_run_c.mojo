# =============================================================================
# attempts_run_c.mojo: the checks of how a cancel and a second retry meet a
# retry.
#
# The port of the last three checks of
# crates/js-jobs/src/suite/attempts_run.rs
# (cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt,
# a_cancel_and_a_retry_on_one_version_make_one_change and
# two_retry_decisions_on_one_version_make_one_attempt). The helpers are those
# of attempts_run_a.mojo.
#
# Differences from the Rust code:
# - A check is generic over the back end (`B: Backend`) and raises an `Error`
#   that starts with the check's name.
# - The closures Rust arms with `before_next` (a second writer's cancel or
#   retry) are the hooks `Hook.request_cancel` and `Hook.retry_txn`
#   (hooks.mojo), which open their own second writer when they run.
# - A time is a `StoreTime` of nanoseconds; Rust's `assert_eq!` of a `Result` is
#   the `Optional[JobStoreError]` of a helper.
# =============================================================================

from js_jobs import keys
from js_jobs._eq import _opt_eq
from js_jobs._ordered import OrderedMap, map_eq
from js_jobs.attempt import AttemptRow, RETRY_HOST_BAR_NS
from js_jobs.callback import CallbackStatus
from js_jobs.error import JobStoreError
from js_jobs.record_rows import JobRecord
from js_jobs.states import AllocationStep, AttemptOutcome, Exclusion, JobState, ResultReason
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId

from .attempts_run_a import (
    cancel_error,
    keys_under,
    retried_ok,
    retry_error,
)
from .common_attempts import (
    allocation_of,
    job_of,
    now_of,
    running_spec,
    timed_out,
)
from .common_whole import later, queue_of
from .fixtures import attempt_end, first_ended, full_spec, host
from .harness import Rig, rig
from .hooks import Hook
from .say import check, expect_eq, expect_opt_eq


def _cancel_ok[
    B: Backend
](rg: Rig[B], id: JobId, what: String) raises -> JobRecord:
    """`request_cancel(id)`, which must succeed."""
    try:
        return rg.jobs.request_cancel(id)
    except e:
        raise Error(what + ": " + String(e))


def _no_callback[B: Backend](rg: Rig[B], id: JobId, name: String, what: String) raises:
    """Raises `"<name>: <what>"` unless the job `id` has no callback status."""
    var status: Optional[CallbackStatus]
    try:
        status = rg.jobs.callback_status(id)
    except e:
        raise Error(name + ": " + what + ": " + String(e))
    check(status is None, name, what)


def cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt[
    B: Backend
](backend: B) raises:
    """A cancel of a retried job, which waits queued for its next attempt, ends
    it cancelled at once in one commit, with a result and a retention end; no
    attempt is counted for it: its number is the one that ended, its history
    keeps only the attempt that ran, and no row is written for the next number.
    The callback half belongs to the callback task, so only that none is
    reported is checked. Catches a cancel in backoff that counts or records an
    attempt that never ran, or that waits for a host that holds nothing."""
    var name = String(
        "cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt"
    )
    var rg = rig(backend)
    var id = running_spec(rg, "cb-job", full_spec())
    var queued = retried_ok(rg, id, timed_out(), later(rg, 30), "the retry")
    rg.tick()
    var retried_at = queued.attempt.history()[0].ended_at
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(
        host("host-a"),
        Exclusion.until(retried_at.saturating_add(RETRY_HOST_BAR_NS)),
    )
    check(
        map_eq(queued.prepare_bars, bars),
        name,
        "a host with no bar is barred from the retry for the retry's bar",
    )
    var now = now_of(rg)
    var commits = rg.store[].commit_stats().txns
    var ended = _cancel_ok(rg, id, "the cancel")
    expect_eq(
        rg.store[].commit_stats().txns,
        commits + 1,
        name,
        "the cancel took other than one commit",
    )
    expect_eq(ended.state, JobState.Cancelled, name, "the state")
    check(
        _opt_eq(ended.ended_at, Optional[StoreTime](now)), name, "the end time"
    )
    check(
        ended.result is not None
        and ended.result.value().reason == ResultReason.Cancelled,
        name,
        "the result",
    )
    check(
        _opt_eq(
            ended.retention_ends,
            Optional[StoreTime](
                now.saturating_add(rg.jobs.retention().window_ns())
            ),
        ),
        name,
        "the retention end",
    )
    check(
        ended.attempt == queued.attempt,
        name,
        "an attempt was counted or recorded",
    )
    expect_eq(ended.attempt.number(), UInt32(1), name, "the number")
    expect_eq(len(ended.attempt.history()), 1, name, "the history")
    check(job_of(rg, id) == ended, name, "the stored job")
    check(
        rg.raw(keys.attempt(id, 2)) is None,
        name,
        "a row for an attempt that never ran",
    )
    var next_row: Optional[AttemptRow]
    try:
        next_row = rg.jobs.attempt_row(id, 2)
    except e:
        raise Error(name + ": the next attempt's row: " + String(e))
    check(next_row is None, name, "the next attempt's row")
    var ran_row: Optional[AttemptRow]
    try:
        ran_row = rg.jobs.attempt_row(id, 1)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(ran_row is not None, name, "the attempt that ran lost its row")
    check(len(queue_of(rg)) == 0, name, "the job is still queued")
    expect_eq(
        len(keys_under(rg, String(keys.DUE))),
        1,
        name,
        "the job is not due for the sweep",
    )
    _no_callback(rg, id, name, "callback")


def a_cancel_and_a_retry_on_one_version_make_one_change[
    B: Backend
](backend: B) raises:
    """A cancel and a retry decided on one version of a running job make one
    change. The retry that loses to a cancel is stale: the job keeps its cancel
    intent, is not queued and has no attempt in its history. The cancel that
    loses to a retry is stale, the job stays retried and queued without an
    intent, and the cancel asked again meets a queued job and ends it cancelled
    at once, its history still the one attempt. Catches a retry that overrides
    a cancel, a cancel lost behind a retry, and either write made on a row that
    moved."""
    var name = String("a_cancel_and_a_retry_on_one_version_make_one_change")
    var rg = rig(backend)

    var id = running_spec(rg, "cr-cancel-first", full_spec())
    rg.store[].before_next(Hook.request_cancel(id))
    expect_opt_eq(
        retry_error(rg, id, timed_out(), later(rg, 30)),
        Optional[JobStoreError](JobStoreError.stale(id.copy())),
        name,
        "a retry over a cancel",
    )
    var job = job_of(rg, id)
    check(
        job.state == JobState.Running
        and job.cancel_requested
        and len(job.attempt.history()) == 0,
        name,
        "the cancel's intent or the retry's write",
    )
    check(len(queue_of(rg)) == 0, name, "the job was queued")
    check(
        allocation_of(rg, id).step == AllocationStep.Booked,
        name,
        "the allocation was released",
    )
    var no_row: Optional[AttemptRow]
    try:
        no_row = rg.jobs.attempt_row(id, 1)
    except e:
        raise Error(name + ": the retry wrote a row: " + String(e))
    check(no_row is None, name, "the retry wrote a row")

    id = running_spec(rg, "cr-retry-first", full_spec())
    var not_before = later(rg, 30)
    rg.store[].before_next(Hook.retry_txn(id, timed_out(), not_before))
    expect_opt_eq(
        cancel_error(rg, id),
        Optional[JobStoreError](JobStoreError.stale(id.copy())),
        name,
        "a cancel over a retry",
    )
    job = job_of(rg, id)
    check(
        job.state == JobState.Queued
        and not job.cancel_requested
        and len(job.attempt.history()) == 1
        and _opt_eq(
            job.attempt.retry_not_before(), Optional[StoreTime](not_before)
        ),
        name,
        "the retry or the lost cancel",
    )
    var ended = _cancel_ok(rg, id, "the cancel again")
    expect_eq(ended.state, JobState.Cancelled, name, "the second cancel")
    check(
        ended.attempt == job.attempt,
        name,
        "the cancel of a queued job changed the attempts",
    )
    check(job_of(rg, id) == ended, name, "the stored job")
    check(len(queue_of(rg)) == 0, name, "the cancelled job is queued")


def two_retry_decisions_on_one_version_make_one_attempt[
    B: Backend
](backend: B) raises:
    """Two retries decided on one version of a running job make one attempt:
    the one that commits first stands, the other is stale, and the job has one
    entry in its history (the winner's), one attempt row, and the winner's time
    for its next placement. Catches a retry that writes over the winner's, one
    that appends its attempt twice, and a row written for a retry that lost."""
    var name = String("two_retry_decisions_on_one_version_make_one_attempt")
    var rg = rig(backend)
    var id = running_spec(rg, "tr-job", full_spec())
    var before = job_of(rg, id)
    var now = now_of(rg)
    var winner_end = attempt_end(AttemptOutcome.HostLost, None, None, None)
    var winner_at = later(rg, 10)
    rg.store[].before_next(Hook.retry_txn(id, winner_end, winner_at))
    expect_opt_eq(
        retry_error(rg, id, timed_out(), later(rg, 20)),
        Optional[JobStoreError](JobStoreError.stale(id.copy())),
        name,
        "the second retry",
    )
    var job = job_of(rg, id)
    check(
        job.attempt
        == first_ended(before, now, winner_end, True).waiting(winner_at),
        name,
        "the attempt the job keeps",
    )
    var rows = keys_under(rg, String("attempt/"))
    var one = List[String]()
    one.append(keys.attempt(id, 1))
    check(rows == one, name, "the attempt rows")
    var literal = List[String]()
    literal.append(String("attempt/tr-job/0000000001"))
    check(rows == literal, name, "the attempt row's key")
