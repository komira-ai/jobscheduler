# =============================================================================
# jobs_moves.mojo: the moves of a job and its allocation: `place`,
# `transition`, `requeue_failed_prepare`, `request_cancel`, `mark_releasing`,
# `free` and `free_with`.
#
# The port of the writing half of crates/js-jobs/src/store.rs (those methods and
# `transition_txn`). Every one reads the rows it needs, decides, and commits
# with the versions it read as preconditions.
#
# Differences from the Rust code:
#   - Each method is a free function over the `_Core`; a Rust tuple result is a
#     `Tuple`.
#   - `free_with` takes a `Beside` (a trait) where Rust takes a closure.
#   - Op order, reads and the number of commits are as in Rust: `place` is
#     `placement_txn` (store/whole.mojo) then `commit`; `request_cancel` tells
#     the end of a queued cancel, then always asks every server to look at the
#     queue.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn
from js_types import HostId, JobId

from .._ordered import OrderedSet
from ..error import JobStoreError
from ..ids import IdSource
from ..record import Booked
from ..record_rows import AllocationRecord, JobRecord
from ..result import JobEnd, Output
from ..states import AllocationStep, EndReason, JobState, may_move
from ..wake import Wake
from ._io import commit, now as store_now, tell
from .core import _Core
from .dispatch import start_on_move, stop_on_cancel
from .ending import end_txn
from .index import put_allocation, put_job
from .jobs import (
    Beside,
    NoRows,
    allocation_row,
    job_row,
    with_rows,
)
from .marks import without_mark
from .whole import Placement, placement_txn, prepare_rows


def place[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, var host: HostId, booked: Booked
) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
    """Places a queued job (design section 5.3, step 5): in one transaction the
    job becomes placed on `host`, and its allocation is written as booked with
    a newly minted allocation id, holding the host ports the job declares
    (sorted, each once). The job must still be queued at the version read, and
    its allocation row must still be absent, or freed (a requeued job's earlier
    allocation, which the new one overwrites), at the version read. The new
    allocation id differs from the freed row's: a source that repeats it is
    drawn again, at most `MINT_TRIES` times. The job's mark, if it has one, is
    left as it is: `place_with` places a job and drops its mark in the same
    transaction. For a job that runs on the host itself the same transaction
    also puts `taint/<host>`, which must be absent, so a host a host job
    already tainted makes the placement stale. The transaction also checks
    `cordon/<host>` absent, so a host a cordon is in force on makes the
    placement stale.

    Raises `NotFound`; `UnexpectedState` when the job is not queued;
    `AllocationHeld` when its allocation is not freed; `IdSpaceExhausted` when
    every allocation id drawn was the freed row's; `Stale` when either row
    changed before the commit; as for any read and write."""
    var built = placement_txn(core, id, host^, booked, Placement())
    _ = commit(core, id, built[0].copy())
    return Tuple[JobRecord, AllocationRecord](
        built[1].copy(), built[2].copy()
    )


def transition_txn[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, expected: JobState, next: JobState
) raises JobStoreError -> Tuple[Txn, JobRecord]:
    """The transaction of `transition` and the job as it writes it, not
    committed. For the store."""
    var row = job_row(core, id)
    ref job = row[0]
    if not (job.state == expected):
        raise JobStoreError.unexpected_state(id.copy(), expected, job.state)
    if not (may_move(job.state, next) and not next.is_ended()):
        raise JobStoreError.illegal_transition(id.copy(), job.state, next)
    var at = store_now(core)
    var moved = job.copy()
    moved.state = next
    if next == JobState.Running:
        moved.started_at = Optional[StoreTime](at)
    var txn = put_job(
        Txn(),
        Optional[JobRecord](job.copy()),
        moved.copy(),
        Cond.version(row[1].copy()),
    )
    txn = start_on_move(core, txn^, job, next, at)
    return Tuple[Txn, JobRecord](txn^, moved^)


def transition[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, expected: JobState, next: JobState
) raises JobStoreError -> JobRecord:
    """Moves a job from `expected` to `next` where `next` has not ended:
    placed to starting, which for a whole-host job queues its start for its
    host in the same transaction, and starting to running, which sets
    `started_at`. A job ends only through `end_job`, which writes its result
    and retention end with the end.

    Raises `NotFound`; `UnexpectedState` when the job is not in `expected`;
    `IllegalTransition` for a move the design does not name (out of an end, or
    to queued or placed, which only `requeue_failed_prepare`, `requeue_held`
    and `place` do) and for a move to an end, which only `end_job` makes;
    `Stale`; as for any read and write."""
    var built = transition_txn(core, id, expected, next)
    _ = commit(core, id, built[0].copy())
    return built[1].copy()


def requeue_failed_prepare[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Tuple[
    JobRecord, AllocationRecord
]:
    """The requeue after a failed prepare (design section 5.4): a placed
    whole-host job goes back to queued, with no host, and its allocation is
    freed with `EndReason.FailedPrepare` in the same transaction (no container
    was made, so there is nothing for the host to confirm). Its next placement
    gets a new allocation id. The job's failed-prepare count and bars are kept
    as they are, and its mark is not touched: `fail_prepare_with` is the
    requeue that counts the failure, bars the host and drops the mark, and can
    end the job instead.

    Raises `UnexpectedState` when the job is not placed; `IllegalTransition`
    when it does not need the whole host or a cancel was asked for (it is
    then cancelled, not requeued); `NoAllocation`; `AllocationNotBooked` when
    the allocation is already releasing or freed (its first end stands);
    `Stale`; as for any read and write."""
    var rows = prepare_rows(core, id)
    ref job = rows[0][0]
    ref allocation = rows[1][0]
    var at = store_now(core)
    var queued = job.copy()
    queued.state = JobState.Queued
    queued.host = None
    queued.placed_at = None
    var freed = allocation.copy()
    freed.step = AllocationStep.Freed
    freed.freed_at = Optional[StoreTime](at)
    freed.end_reason = Optional[EndReason](EndReason.FailedPrepare)
    var txn = put_job(
        Txn(),
        Optional[JobRecord](job.copy()),
        queued.copy(),
        Cond.version(rows[0][1].copy()),
    )
    txn = put_allocation(
        txn^,
        Optional[AllocationRecord](allocation.copy()),
        freed.copy(),
        Cond.version(rows[1][1].copy()),
    )
    _ = commit(core, id, txn^)
    return Tuple[JobRecord, AllocationRecord](queued^, freed^)


def request_cancel[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> JobRecord:
    """The client's cancel (design section 5.3): a queued job is cancelled at
    once (it has no allocation to release), ended as `end_job` ends it, with a
    result of reason cancelled and no exit code or output, and its retention
    end, and its mark, if it has one, deleted in the same transaction (at the
    version read, or its absence a precondition when there is none, so a mark
    written in between makes the cancel stale); a placed, starting or running
    job gets the cancel intent, with a stop for its host queued if its start
    may have reached it (else its start deleted), and ends when the host
    reports it stopped; an ended job, or one whose cancel was already asked
    for, is returned as it is, unwritten. A cancel that wrote wakes the queue
    of every server (`Wake.queue`) once it committed.

    Raises `NotFound`; `Stale`; as for any read and write."""
    var row = job_row(core, id)
    ref job = row[0]
    if job.state.is_ended() or job.cancel_requested:
        return job.copy()
    var at = store_now(core)
    var asked = job.copy()
    asked.cancel_requested = True
    asked.cancel_requested_at = Optional[StoreTime](at)
    var queued = asked.state == JobState.Queued
    var txn: Txn
    var next: JobRecord
    if queued:
        var cancelled = JobEnd.cancelled(Optional[Int32](), Output())
        var ended = end_txn(core, asked^, row[1].copy(), cancelled^, at)
        txn = without_mark(core, ended.txn.copy(), id)
        next = ended.ended.copy()
    else:
        var put = put_job(
            Txn(),
            Optional[JobRecord](job.copy()),
            asked.copy(),
            Cond.version(row[1].copy()),
        )
        txn = stop_on_cancel(core, put^, job, at)
        next = asked^
    _ = commit(core, id, txn^)
    core.told_end(queued, next)
    var wakes = OrderedSet[Wake]()
    _ = wakes.insert(Wake.queue())
    tell(core, True, wakes)
    return next^


def mark_releasing[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> AllocationRecord:
    """Moves the allocation of a job that ended, or whose cancel was asked
    for, from booked to releasing (design section 6.2). An allocation already
    releasing or freed is returned as it is, unwritten.

    Raises `NotFound`, `NoAllocation`; `NotReleasable` when the job has
    neither ended nor been asked to cancel; `Stale`; as for any read and
    write."""
    var job_read = job_row(core, id)
    var allocation_read = allocation_row(core, id)
    ref job = job_read[0]
    ref allocation = allocation_read[0]
    if not (job.state.is_ended() or job.cancel_requested):
        raise JobStoreError.not_releasable(id.copy())
    if not (allocation.step == AllocationStep.Booked):
        return allocation.copy()
    var releasing = allocation.copy()
    releasing.step = AllocationStep.Releasing
    var txn = put_allocation(
        Txn(),
        Optional[AllocationRecord](allocation.copy()),
        releasing.copy(),
        Cond.version(allocation_read[1].copy()),
    )
    _ = commit(core, id, txn^)
    return releasing^


def free_with[
    S: Store, I: IdSource, B: Beside
](
    core: _Core[S, I], id: JobId, reason: EndReason, mut beside: B
) raises JobStoreError -> AllocationRecord:
    """`free`, with the rows `beside` gives for the freed allocation written
    in the same transaction, each as key and value whatever the key holds: the
    free and those rows commit together or not at all. An allocation already
    freed is returned as it is, and `beside` is not called: nothing is
    written.

    Raises as `free`."""
    var read = allocation_row(core, id)
    ref allocation = read[0]
    if allocation.step == AllocationStep.Freed:
        return allocation.copy()
    var freed = allocation.copy()
    freed.step = AllocationStep.Freed
    freed.freed_at = Optional[StoreTime](store_now(core))
    freed.end_reason = Optional[EndReason](reason)
    var txn = put_allocation(
        Txn(),
        Optional[AllocationRecord](allocation.copy()),
        freed.copy(),
        Cond.version(read[1].copy()),
    )
    _ = commit(core, id, with_rows(txn^, beside.rows(freed)))
    return freed^


def free[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, reason: EndReason
) raises JobStoreError -> AllocationRecord:
    """Frees a job's allocation (design section 6.2): booked or releasing
    becomes freed, with the time and `reason`. The row books nothing and is
    kept until `tick` deletes it, the store's allocation retention after the
    free. An allocation already freed is returned as it is, unwritten: the
    first reason stands.

    Raises `NoAllocation`; `Stale`; as for any read and write."""
    var none = NoRows()
    return free_with(core, id, reason, none)
