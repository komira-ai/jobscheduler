# =============================================================================
# attempts.mojo: a job's next attempt (`retry_txn`, `retry_for_memory`,
# `retry_for_host_memory`) and the row of an attempt that ran (`attempt_row`).
#
# The port of crates/js-jobs/src/store/attempts.rs (docs/design/
# job-retry-and-completion-callback.md, sections 3.2, 3.5, 3.7 and 3.8).
#
# The retry is the one move of a live job back to queued after it was placed
# for a run, an operation of its own beside `end_job` and outside the moves a
# job's state allows: nothing else moves a job that ran back to the queue, and
# only a job whose retry policy has attempts left (`retry_txn`), or whose
# attempt the kernel ended for its host's memory (`retry_txn`, or with more
# memory `retry_for_host_memory`), or whose attempt the kernel killed at its
# own memory limit (`retry_for_memory`) can take it. The decision of whether
# an attempt retries is the caller's; the store carries it out in one commit,
# so the job never reads as ended between two attempts.
#
# Differences from the Rust code:
#   - Each public method of `JobStore` is a free function over the store's
#     `_Core` (the file's callers are `JobStore`'s forwarding methods).
#   - `Result<_, JobStoreError>` is `raises JobStoreError`; `StoreError`s are
#     turned into `JobStoreError.store` by `_io`.
#   - A `Duration` is a count of nanoseconds (`RETRY_HOST_BAR_NS`); the
#     struct-update syntax that builds the queued record is a copy with the
#     changed fields assigned.
#   - `attempt_row` reads the row's decode through the `DecodedAttemptRow`
#     struct where Rust returns a tuple, and checks the name and the number it
#     repeats exactly as Rust does.
#   - The job's read (`job_row`) answers a `Tuple[JobRecord, Version]`: the
#     record is `read[0]`, the version of its row `read[1]`.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn, Version
from js_types import HostId, JobId, QueueNote

from ..keys import (
    attempt as keys_attempt,
)
from .._ordered import OrderedMap
from ..attempt import (
    AttemptRecord,
    AttemptRow,
    RETRY_HOST_BAR_NS,
    host_memory_retry_note,
    memory_retry_note,
    requeue_policy,
    retry_barred,
    retry_note,
)
from ..codec.attempt_fields import DecodedAttemptRow, decode_attempt_row
from ..codec.error import DecodeError
from ..error import JobStoreError
from ..ids import IdSource
from ..record_rows import JobRecord
from ..result_ops import closed_for
from ..states import Exclusion, JobState, ResultReason
from ._io import commit, get_row, now
from .core import _Core
from .ending import released
from .index import put_job
from .jobs import job_row


struct _Requeue(Movable):
    """What a retry writes beside the job's move to queued."""

    # How the attempt ended.
    var end: AttemptRecord
    # When the next attempt may be placed.
    var not_before: StoreTime
    # The queue note the retry records.
    var note: QueueNote
    # The hosts the job is kept off from now on.
    var prepare_bars: OrderedMap[HostId, Exclusion]
    # The least memory the job's later attempts book.
    var retry_memory_bytes: Optional[UInt64]

    def __init__(
        out self,
        var end: AttemptRecord,
        not_before: StoreTime,
        var note: QueueNote,
        var prepare_bars: OrderedMap[HostId, Exclusion],
        retry_memory_bytes: Optional[UInt64],
    ):
        self.end = end^
        self.not_before = not_before
        self.note = note^
        self.prepare_bars = prepare_bars^
        self.retry_memory_bytes = retry_memory_bytes.copy()


def _is_live(state: JobState) -> Bool:
    """Whether a job in `state` is placed, starting or running."""
    return (
        state == JobState.Placed
        or state == JobState.Starting
        or state == JobState.Running
    )


def _retryable_host(job: JobRecord, retryable: Bool) raises JobStoreError -> HostId:
    """The host of `job`'s current attempt when `retryable` and no cancel was
    asked for (a cancel wins: the job never starts another attempt). Raises
    `IllegalTransition` from the job's state to queued otherwise, or when the
    job holds no host."""
    if job.host is not None and retryable and not job.cancel_requested:
        return job.host.value().copy()
    raise JobStoreError.illegal_transition(
        job.id.copy(), job.state, JobState.Queued
    )


def retry_txn[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, var end: AttemptRecord, not_before: StoreTime
) raises JobStoreError -> JobRecord:
    """Ends the current attempt of the job `id` as `end` says and queues its
    next attempt, placeable from `not_before`, in one commit beside `end_job`'s,
    and answers the job as queued. In that commit: the attempt goes into the
    job's history as retried, its host into the hosts that held an attempt, and
    its row is written (`attempt/<id>/<n>`); the job's host, placement and start
    times, result and refusal code are cleared; the counts a requeue before a
    run keeps start again from none, and the attempt's host is kept off the job
    until the store's clock now plus `RETRY_HOST_BAR_NS`, unless a bar it
    already has keeps it off at least as long; the job is queued again with
    `not_before` as its `AttemptTrail.retry_not_before`, keeping its priority
    and its submit time, with a `RetryScheduled` event; its allocation moves to
    releasing and its start leaves its host's dispatch queue, with a stop queued
    where the start may have reached the host for an end the server decided.

    Raises `NotFound` when there is no job `id`; `IllegalTransition` from the
    job's state to queued when the job is not placed, starting or running, a
    cancel was asked for, or no attempt is left after the current one (an
    attempt the kernel ended for its host's memory always leaves one, whatever
    the job's retry policy); `Stale` when the job or its allocation changed
    before the commit; as for any read and write."""
    var read = job_row(core, id)
    var live = _is_live(read[0].state)
    var left = False
    if end.reason is not None and end.reason.value() == ResultReason.HostMemory:
        # Run again outside the policy, however often: the kill was the host's.
        left = True
    else:
        var counted = read[0].attempt.policy_number()
        left = requeue_policy(read[0].spec).max_attempts > counted
    var host = _retryable_host(read[0], live and left)
    var at = now(core)
    var until = at.saturating_add(RETRY_HOST_BAR_NS)
    var prepare_bars = retry_barred(read[0].prepare_bars.copy(), host, until)
    var note = retry_note(
        host, end, read[0].attempt.number(), not_before.since(at)
    )
    var retry = _Requeue(
        end^,
        not_before,
        note^,
        prepare_bars^,
        read[0].retry_memory_bytes,
    )
    return _requeue(core, read[0], read[1], retry^, at)


def retry_for_memory[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    id: JobId,
    var end: AttemptRecord,
    booked: UInt64,
    at_least: UInt64,
) raises JobStoreError -> JobRecord:
    """Ends the current attempt of the job `id`, which the kernel killed at its
    own memory limit while it booked `booked` bytes, as `end` says, and queues
    its next attempt, placeable at once and booking at least `at_least` bytes
    (`JobRecord.retry_memory_bytes`). The commit is `retry_txn`'s, except that
    the retry needs no retry policy and leaves it every attempt, the attempt's
    host is not barred, and the queue note says what the attempt booked and what
    the next books.

    Raises `NotFound` when there is no job `id`; `IllegalTransition` from the
    job's state to queued when the job is not placed, starting or running, a
    cancel was asked for, `end`'s reason is not `Memory`, or `at_least` is not
    above what an earlier retry for memory asked for; `Stale` when the job or
    its allocation changed before the commit; as for any read and write."""
    var read = job_row(core, id)
    var live = _is_live(read[0].state)
    var memory = Bool(end.reason) and end.reason.value() == ResultReason.Memory
    var grows = True
    if read[0].retry_memory_bytes:
        grows = at_least > read[0].retry_memory_bytes.value()
    var host = _retryable_host(read[0], live and memory and grows)
    var at = now(core)
    var note = memory_retry_note(
        host, read[0].attempt.number(), booked, at_least
    )
    var retry = _Requeue(
        end^,
        at,
        note^,
        read[0].prepare_bars.copy(),
        Optional[UInt64](at_least),
    )
    return _requeue(core, read[0], read[1], retry^, at)


def retry_for_host_memory[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    id: JobId,
    var end: AttemptRecord,
    booked: UInt64,
    at_least: UInt64,
) raises JobStoreError -> JobRecord:
    """Ends the current attempt of the job `id`, which the kernel ended for its
    host's memory while it booked `booked` bytes, as `end` says, and queues its
    next attempt, placeable at once and booking at least `at_least` bytes
    (`JobRecord.retry_memory_bytes`, never lowered by it). The commit is
    `retry_txn`'s for such an attempt (no retry policy needed, the attempt left
    out of the policy's count, the attempt's host barred for
    `RETRY_HOST_BAR_NS`), except that the job keeps the larger least and the
    queue note says what the attempt booked and what the next books.

    Raises `NotFound` when there is no job `id`; `IllegalTransition` from the
    job's state to queued when the job is not placed, starting or running, a
    cancel was asked for, or `end`'s reason is not `HostMemory`; `Stale` when the
    job or its allocation changed before the commit; as for any read and
    write."""
    var read = job_row(core, id)
    var live = _is_live(read[0].state)
    var host_memory = (
        Bool(end.reason) and end.reason.value() == ResultReason.HostMemory
    )
    var host = _retryable_host(read[0], live and host_memory)
    var at = now(core)
    var until = at.saturating_add(RETRY_HOST_BAR_NS)
    var prepare_bars = retry_barred(read[0].prepare_bars.copy(), host, until)
    var most = at_least
    if read[0].retry_memory_bytes:
        var asked = read[0].retry_memory_bytes.value()
        if asked > most:
            most = asked
    var note = host_memory_retry_note(
        host, read[0].attempt.number(), booked, most
    )
    var retry = _Requeue(
        end^, at, note^, prepare_bars^, Optional[UInt64](most)
    )
    return _requeue(core, read[0], read[1], retry^, at)


def _requeue[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    job: JobRecord,
    version: Version,
    var retry: _Requeue,
    at: StoreTime,
) raises JobStoreError -> JobRecord:
    """The commit of a retry of `job`, read at `version`, as `retry` says at
    `at`: the job queued again with its attempt closed as retried and its
    allocation released, a stop queued where the start may have reached the host
    for an end the server decided."""
    var stop = not retry.end.told_by_host()
    var queue = job.queue.copy()
    _ = queue.apply(retry.note, at)
    var attempt = closed_for(job, retry.end.copy(), at, True).waiting(
        retry.not_before
    )
    var queued = job.copy()
    queued.state = JobState.Queued
    queued.host = Optional[HostId]()
    queued.placed_at = Optional[StoreTime]()
    queued.started_at = Optional[StoreTime]()
    queued.result = None
    queued.start_failure_detail = Optional[String]()
    queued.failed_prepares = 0
    queued.prepare_bars = retry.prepare_bars.copy()
    queued.held_refusals = List[HostId]()
    queued.capacity_refusals = List[HostId]()
    queued.input_refusals = List[HostId]()
    queued.attempt = attempt^
    queued.queue = queue^
    queued.retry_memory_bytes = retry.retry_memory_bytes.copy()
    var txn = put_job(
        Txn(), Optional[JobRecord](job.copy()), queued, Cond.version(version)
    )
    txn = released(core, txn^, job, stop, at)
    _ = commit(core, job.id, txn^)
    return queued^


def _decoded_attempt(
    key: String, value: List[UInt8], id: JobId, attempt: UInt32
) raises JobStoreError -> AttemptRow:
    """The attempt row `value` of the key `key`, which must name the job `id`
    and the number `attempt`: `UnknownRow` or `Corrupt` when it cannot be read,
    `Corrupt` with `WrongKey` when it names another job or number."""
    var decoded = Optional[DecodedAttemptRow]()
    try:
        decoded = Optional[DecodedAttemptRow](decode_attempt_row(value))
    except e:
        raise JobStoreError.row(key, e^)
    var found = decoded.take()
    if found.job != id or found.number != attempt:
        raise JobStoreError.corrupt(key, DecodeError.wrong_key())
    return found.attempt.copy()


def attempt_row[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, attempt: UInt32
) raises JobStoreError -> Optional[AttemptRow]:
    """The row of attempt `attempt` (counted from 1) of the job `id`: its host
    and when it was placed and ended. Nothing for an attempt that never ran, or
    has not ended: 0, one past the job's current attempt, the current attempt
    while it runs, and an attempt the job ended while it waited for. A row an
    earlier job of the same id left (placed before this job was submitted) is
    none of this job's, and is nothing too.

    Raises `NotFound` when there is no job `id`; `UnknownRow` or `Corrupt` when
    the job's row or the attempt's cannot be read (an attempt's row that names
    another job or number is corrupt); a store error when a row cannot be
    read."""
    var read = job_row(core, id)
    if attempt == 0 or attempt > read[0].attempt.number():
        return Optional[AttemptRow]()
    var key = keys_attempt(id, attempt)
    var row = get_row(core, key)
    if not row:
        return Optional[AttemptRow]()
    var found = _decoded_attempt(key, row.value().value, id, attempt)
    if found.placed_at >= read[0].submitted_at:
        return Optional[AttemptRow](found^)
    return Optional[AttemptRow]()
