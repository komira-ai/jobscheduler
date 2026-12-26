# =============================================================================
# memory_retry.mojo: the checks of a retry for memory (`JobStore.retry_for_
# memory`) and of a retry for the host's memory with more memory
# (`JobStore.retry_for_host_memory`).
#
# The port of crates/js-jobs/src/suite/memory_retry.rs: the four checks
# `a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking`,
# `a_retry_for_memory_is_refused_unless_its_booking_grows`,
# `a_retry_for_memory_leaves_the_policy_its_whole_budget` and
# `a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_
# least`, the helper `a_host_memory_retry_with_more_memory_is_refused_unless_
# its_end_is_one` that the last one runs on its rig, and
# `run_memory_retry_checks`, which `run_job_store_suite` calls.
#
# Differences from the Rust code:
# - A failed assertion raises an `Error` whose text starts with the check's
#   name; an assertion that Rust writes with the check's name alone gets the
#   words of what it compares after it. The messages that Rust writes with a
#   `Debug` form (`{end:?}`, `{queue:?}`) name the job and the sizes (or the
#   number of messages) instead.
# - Rust's `assert_eq!` of a tuple is one `check` of the fields.
# - `a_host_memory_retry_with_more_memory_is_refused_unless_its_end_is_one`
#   is generic over the back end, as the rig is; it is not a check of its own.
# - `job_of`, `allocation_of` and `now_of` are the ones of common_attempts.mojo;
#   `place_and_run` is this file's own, as in Rust (no tick between the moves).
# =============================================================================

from js_jobs.attempt import AttemptRecord, RETRY_HOST_BAR_NS
from js_jobs.error import JobStoreError
from js_jobs.record import JobSpec
from js_jobs.record_rows import JobRecord
from js_jobs.result import JobEnd, Output
from js_jobs.states import (
    AllocationStep,
    AttemptOutcome,
    EndReason,
    Exclusion,
    JobState,
    ResultReason,
    StartFailure,
)
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import JobId, QueueCode, RetryPolicy

from .common_attempts import allocation_of, job_of, now_of
from .fixtures import full_spec, host, policy, secs, share
from .harness import Rig, rig as make_rig
from .say import check, expect_eq, expect_opt_eq


def killed() -> AttemptRecord:
    """The end of an attempt the kernel killed at its own memory limit, as the
    job service ends it."""
    return AttemptRecord.of_end(
        JobEnd.memory(Optional[Int32](137), Output())
    )


def host_killed() -> AttemptRecord:
    """The end of an attempt the kernel ended for its host's memory, as the
    job service ends it."""
    return AttemptRecord.of_end(
        JobEnd.host_memory(Optional[Int32](137), Output())
    )


def timed_out() -> AttemptRecord:
    """The end of an attempt that failed to start for a cause of its host."""
    return AttemptRecord.of_end(
        JobEnd.failed_to_start(StartFailure.StartTimeout)
    )


def spec_with(retry: Optional[RetryPolicy]) -> JobSpec:
    """The full spec with the retry policy `retry`."""
    var spec = full_spec()
    spec.retry = retry.copy()
    return spec^


def place_and_run[B: Backend](rig: Rig[B], id: JobId) raises:
    """Places the queued job `id` on `host-a` and moves it to running."""
    try:
        _ = rig.jobs.place(id, host("host-a"), share())
    except e:
        raise Error("a queued job is placed: " + String(e))
    try:
        _ = rig.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        raise Error("placed to starting: " + String(e))
    try:
        _ = rig.jobs.transition(id, JobState.Starting, JobState.Running)
    except e:
        raise Error("starting to running: " + String(e))
    rig.tick()


def running[
    B: Backend
](rig: Rig[B], text: String, spec: JobSpec) raises -> JobId:
    """Records the job `text` with `spec`, places it and moves it to
    running."""
    var id = rig.queue_spec(text, spec)
    place_and_run(rig, id)
    return id^


def _free[
    B: Backend
](rig: Rig[B], id: JobId, reason: EndReason, what: String) raises:
    """Frees the allocation of `id`; raises `<what>: <error>` when it
    cannot."""
    try:
        _ = rig.jobs.free(id, reason)
    except e:
        raise Error(what + ": " + String(e))


def _retry_for_memory[
    B: Backend
](
    rig: Rig[B],
    id: JobId,
    end: AttemptRecord,
    booked: UInt64,
    at_least: UInt64,
    what: String,
) raises -> JobRecord:
    """`retry_for_memory`; raises `<what>: <error>` when it is refused."""
    try:
        return rig.jobs.retry_for_memory(id, end.copy(), booked, at_least)
    except e:
        raise Error(what + ": " + String(e))


def _retry_for_memory_err[
    B: Backend
](
    rig: Rig[B],
    id: JobId,
    end: AttemptRecord,
    booked: UInt64,
    at_least: UInt64,
) -> Optional[JobStoreError]:
    """The error `retry_for_memory` raised; none when it did not."""
    try:
        _ = rig.jobs.retry_for_memory(id, end.copy(), booked, at_least)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _retry_for_host_memory[
    B: Backend
](
    rig: Rig[B],
    id: JobId,
    end: AttemptRecord,
    booked: UInt64,
    at_least: UInt64,
    what: String,
) raises -> JobRecord:
    """`retry_for_host_memory`; raises `<what>: <error>` when it is
    refused."""
    try:
        return rig.jobs.retry_for_host_memory(
            id, end.copy(), booked, at_least
        )
    except e:
        raise Error(what + ": " + String(e))


def _retry_for_host_memory_err[
    B: Backend
](
    rig: Rig[B],
    id: JobId,
    end: AttemptRecord,
    booked: UInt64,
    at_least: UInt64,
) -> Optional[JobStoreError]:
    """The error `retry_for_host_memory` raised; none when it did not."""
    try:
        _ = rig.jobs.retry_for_host_memory(id, end.copy(), booked, at_least)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def _check_last_attempt(
    queued: JobRecord, name: String, reason: ResultReason
) raises:
    """Checks that the last attempt of `queued` is attempt 1, retried, a
    failure, and ended for `reason`."""
    var history = queued.attempt.history()
    if len(history) == 0:
        raise Error(name + ": the attempt is kept")
    var attempt = history[len(history) - 1].copy()
    check(
        attempt.number == 1
        and attempt.retried
        and attempt.end.outcome == AttemptOutcome.Failed,
        name,
        "the attempt is not number 1, retried and failed",
    )
    expect_opt_eq(
        attempt.end.reason,
        Optional[ResultReason](reason),
        name,
        "the attempt's reason",
    )


def a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking[
    B: Backend
](backend: B) raises:
    """A retry for memory of a running job with no retry policy queues its next
    attempt at once: the attempt in its history as a failed, retried kill for
    memory, the least memory its later attempts book kept on the job and read
    back, its queue status waiting for the retry with a detail naming both
    bookings in MiB, its host not barred, its allocation releasing with no stop
    queued (the host reported the end), and the policy's count of the attempt
    that follows still 1."""
    var name = String(
        "a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking"
    )
    var rig = make_rig(backend)
    var id = running(rig, "mr-taken", spec_with(Optional[RetryPolicy]()))
    var now = now_of(rig)
    var queued = _retry_for_memory(
        rig,
        id,
        killed(),
        UInt64(1) << 30,
        UInt64(3) << 30,
        "a kill for memory is run again with no policy",
    )
    check(
        job_of(rig, id) == queued, name, "what it answered is stored"
    )
    expect_eq(queued.state, JobState.Queued, name, "the state is queued")
    expect_opt_eq(
        queued.retry_memory_bytes,
        Optional[UInt64](UInt64(3) << 30),
        name,
        "the least memory kept",
    )
    check(queued.result is None, name, "the job has a result")
    check(queued.prepare_bars.is_empty(), name, "its host was barred")
    expect_opt_eq(
        queued.attempt.retry_not_before(),
        Optional[StoreTime](now),
        name,
        "at once",
    )
    _check_last_attempt(queued, name, ResultReason.Memory)
    expect_eq(
        queued.queue.code(),
        QueueCode.WaitingForRetry,
        name,
        "the queue code",
    )
    expect_eq(
        queued.queue.detail(),
        (
            "attempt 1 on host host-a ended: the kernel killed it at its own"
            " memory limit, booked 1024 MiB; attempt 2 books at least 3072 MiB"
            " and may be placed now"
        ),
        name,
        "the queue detail",
    )
    var allocation = allocation_of(rig, id)
    expect_eq(
        allocation.step,
        AllocationStep.Releasing,
        name,
        "the allocation's step",
    )
    var stops = 0
    try:
        stops = len(rig.jobs.dispatch_queue(host("host-a")))
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        stops == 0,
        name,
        "a stop was queued for an end its host reported: "
        + String(stops)
        + " messages",
    )
    _free(rig, id, EndReason.Memory, "frees the attempt's allocation")
    place_and_run(rig, id)
    var placed = job_of(rig, id)
    check(
        placed.attempt.number() == 2 and placed.attempt.policy_number() == 1,
        name,
        "the policy counted the retry for memory",
    )
    expect_opt_eq(
        placed.retry_memory_bytes,
        Optional[UInt64](UInt64(3) << 30),
        name,
        "kept",
    )


def a_retry_for_memory_is_refused_unless_its_booking_grows[
    B: Backend
](backend: B) raises:
    """A retry for memory is refused as the move from the job's state to
    queued, writing nothing, for a job that is queued, one with a cancel asked
    for, an end that is not a kill for memory, and a booking no larger than an
    earlier retry for memory asked for; a booking larger than that is taken."""
    var name = String("a_retry_for_memory_is_refused_unless_its_booking_grows")
    var rig = make_rig(backend)
    var queued = rig.queue("mr-queued")
    var asked = running(rig, "mr-asked", spec_with(Optional[RetryPolicy]()))
    try:
        _ = rig.jobs.request_cancel(asked)
    except e:
        raise Error("a running job's cancel: " + String(e))
    var other = running(rig, "mr-other", spec_with(Optional[RetryPolicy]()))
    var again = running(rig, "mr-again", spec_with(Optional[RetryPolicy]()))
    _ = _retry_for_memory(
        rig,
        again,
        killed(),
        UInt64(1) << 30,
        UInt64(2) << 30,
        "the first retry for memory",
    )
    _free(rig, again, EndReason.Memory, "frees")
    place_and_run(rig, again)
    rig.tick()
    var ids = List[JobId]()
    var ends = List[AttemptRecord]()
    var at_leasts = List[UInt64]()
    var froms = List[JobState]()
    ids.append(queued.copy())
    ends.append(killed())
    at_leasts.append(UInt64(2) << 30)
    froms.append(JobState.Queued)
    ids.append(asked.copy())
    ends.append(killed())
    at_leasts.append(UInt64(2) << 30)
    froms.append(JobState.Running)
    ids.append(other.copy())
    ends.append(timed_out())
    at_leasts.append(UInt64(2) << 30)
    froms.append(JobState.Running)
    ids.append(again.copy())
    ends.append(killed())
    at_leasts.append(UInt64(2) << 30)
    froms.append(JobState.Running)
    ids.append(again.copy())
    ends.append(killed())
    at_leasts.append(UInt64(1) << 30)
    froms.append(JobState.Running)
    for i in range(len(ids)):
        var before = rig.snapshot()
        expect_opt_eq(
            _retry_for_memory_err(
                rig, ids[i], ends[i], UInt64(2) << 30, at_leasts[i]
            ),
            Optional[JobStoreError](
                JobStoreError.illegal_transition(
                    ids[i], froms[i], JobState.Queued
                )
            ),
            name,
            ids[i].as_str() + " asked " + String(at_leasts[i]),
        )
        expect_eq(
            rig.snapshot(), before, name, ids[i].as_str() + " changed the store"
        )
    var grown = _retry_for_memory(
        rig,
        again,
        killed(),
        UInt64(2) << 30,
        UInt64(4) << 30,
        "a booking larger than the last asked for",
    )
    expect_opt_eq(
        grown.retry_memory_bytes,
        Optional[UInt64](UInt64(4) << 30),
        name,
        "the least memory kept",
    )
    expect_eq(
        len(grown.attempt.history()), 2, name, "the attempts kept"
    )


def a_retry_for_memory_leaves_the_policy_its_whole_budget[
    B: Backend
](backend: B) raises:
    """A job whose retry policy allows two attempts keeps both after a retry
    for memory: a start that timed out on the attempt after it is retried under
    the policy, and one on the attempt after that is not, the policy's two
    attempts spent."""
    var name = String("a_retry_for_memory_leaves_the_policy_its_whole_budget")
    var rig = make_rig(backend)
    var id = running(
        rig, "mr-budget", spec_with(Optional[RetryPolicy](policy(2)))
    )
    _ = _retry_for_memory(
        rig,
        id,
        killed(),
        UInt64(1) << 30,
        UInt64(2) << 30,
        "a kill for memory",
    )
    _free(rig, id, EndReason.Memory, "frees")
    place_and_run(rig, id)
    var not_before = StoreTime(ns=secs(1))
    try:
        _ = rig.jobs.retry_txn(id, timed_out(), not_before)
    except e:
        raise Error(
            "the policy's first attempt leaves its second: " + String(e)
        )
    _free(rig, id, EndReason.StartTimeout, "frees")
    place_and_run(rig, id)
    var job = job_of(rig, id)
    check(
        job.attempt.number() == 3 and job.attempt.policy_number() == 2,
        name,
        "the attempt numbers are not 3 and 2",
    )
    var refused = Optional[JobStoreError]()
    try:
        _ = rig.jobs.retry_txn(id, timed_out(), not_before)
    except e:
        refused = Optional[JobStoreError](e.copy())
    expect_opt_eq(
        refused,
        Optional[JobStoreError](
            JobStoreError.illegal_transition(
                id, JobState.Running, JobState.Queued
            )
        ),
        name,
        "the policy's attempts are spent",
    )


def a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least[
    B: Backend
](backend: B) raises:
    """A retry for its host's memory with more memory of a running job with no
    retry policy queues its next attempt at once: the attempt in its history as
    a failed, retried kill for host memory, the least memory its later attempts
    book kept on the job, its host barred for the retry's bar, its queue status
    waiting for the retry with a detail naming both bookings in MiB, and the
    policy's count of the attempt that follows still 1. A second such retry
    asking for less than the first keeps the first's least."""
    var name = String(
        "a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least"
    )
    var rig = make_rig(backend)
    var id = running(rig, "hmr-taken", spec_with(Optional[RetryPolicy]()))
    var now = now_of(rig)
    var queued = _retry_for_host_memory(
        rig,
        id,
        host_killed(),
        UInt64(1) << 30,
        UInt64(3) << 30,
        "a kill for host memory is run again with no policy",
    )
    check(
        job_of(rig, id) == queued, name, "what it answered is stored"
    )
    expect_eq(queued.state, JobState.Queued, name, "the state is queued")
    expect_opt_eq(
        queued.retry_memory_bytes,
        Optional[UInt64](UInt64(3) << 30),
        name,
        "the least memory kept",
    )
    expect_opt_eq(
        queued.prepare_bars.get(host("host-a")),
        Optional[Exclusion](
            Exclusion.until(now.saturating_add(RETRY_HOST_BAR_NS))
        ),
        name,
        "its host is barred",
    )
    expect_opt_eq(
        queued.attempt.retry_not_before(),
        Optional[StoreTime](now),
        name,
        "at once",
    )
    _check_last_attempt(queued, name, ResultReason.HostMemory)
    expect_eq(
        queued.queue.code(),
        QueueCode.WaitingForRetry,
        name,
        "the queue code",
    )
    expect_eq(
        queued.queue.detail(),
        (
            "attempt 1 on host host-a ended: the kernel ended it for its"
            " host's memory, booked 1024 MiB; attempt 2 books at least 3072"
            " MiB and may be placed now"
        ),
        name,
        "the queue detail",
    )
    _free(rig, id, EndReason.Memory, "frees the attempt's allocation")
    place_and_run(rig, id)
    var placed = job_of(rig, id)
    check(
        placed.attempt.number() == 2 and placed.attempt.policy_number() == 1,
        name,
        "the policy counted the retry for host memory",
    )
    var again = _retry_for_host_memory(
        rig,
        id,
        host_killed(),
        UInt64(3) << 30,
        UInt64(2) << 30,
        "a second kill for host memory",
    )
    expect_opt_eq(
        again.retry_memory_bytes,
        Optional[UInt64](UInt64(3) << 30),
        name,
        "the least is never lowered",
    )
    expect_eq(
        again.queue.detail(),
        (
            "attempt 2 on host host-a ended: the kernel ended it for its"
            " host's memory, booked 3072 MiB; attempt 3 books at least 3072"
            " MiB and may be placed now"
        ),
        name,
        "the second queue detail",
    )
    a_host_memory_retry_with_more_memory_is_refused_unless_its_end_is_one(rig)


def a_host_memory_retry_with_more_memory_is_refused_unless_its_end_is_one[
    B: Backend
](rig: Rig[B]) raises:
    """A retry for its host's memory with more memory is refused as the move
    from the job's state to queued, writing nothing, for a job that is queued,
    one with a cancel asked for, and an end that is not a kill for host memory
    (a kill at its own limit, a start that timed out). Run by
    `a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least`
    on its own rig."""
    var name = String(
        "a_host_memory_retry_with_more_memory_is_refused_unless_its_end_is_one"
    )
    var queued = rig.queue("hmr-queued")
    var asked = running(rig, "hmr-asked", spec_with(Optional[RetryPolicy]()))
    try:
        _ = rig.jobs.request_cancel(asked)
    except e:
        raise Error("a running job's cancel: " + String(e))
    var other = running(rig, "hmr-other", spec_with(Optional[RetryPolicy]()))
    rig.tick()
    var ids = List[JobId]()
    var ends = List[AttemptRecord]()
    var froms = List[JobState]()
    ids.append(queued.copy())
    ends.append(host_killed())
    froms.append(JobState.Queued)
    ids.append(asked.copy())
    ends.append(host_killed())
    froms.append(JobState.Running)
    ids.append(other.copy())
    ends.append(killed())
    froms.append(JobState.Running)
    ids.append(other.copy())
    ends.append(timed_out())
    froms.append(JobState.Running)
    for i in range(len(ids)):
        var before = rig.snapshot()
        expect_opt_eq(
            _retry_for_host_memory_err(
                rig, ids[i], ends[i], UInt64(1) << 30, UInt64(2) << 30
            ),
            Optional[JobStoreError](
                JobStoreError.illegal_transition(
                    ids[i], froms[i], JobState.Queued
                )
            ),
            name,
            ids[i].as_str(),
        )
        expect_eq(
            rig.snapshot(), before, name, ids[i].as_str() + " changed the store"
        )


def run_memory_retry_checks[B: Backend](backend: B) raises:
    """Runs every check of this module against `backend`, one after another,
    as `run_job_store_suite` runs the suite's."""
    a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least(
        backend
    )
    a_retry_for_memory_is_refused_unless_its_booking_grows(backend)
    a_retry_for_memory_leaves_the_policy_its_whole_budget(backend)
    a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking(
        backend
    )
