# =============================================================================
# whole_prepare.mojo: the prepare of a whole-host job: its failure as the
# placement engine decided it (`fail_prepare_with`), its restart after a hello
# (`restart_prepare`), and the start of a prepared job on a host no row holds
# tainted (`start_untainted`).
#
# The port of the second part of crates/js-jobs/src/store/whole.rs (design
# sections 5.4 and 6.2). Each is one transaction whose preconditions are the
# versions of the rows it read, so a row that changed in between makes it
# `JobStoreError.stale`. The placements and the reads they share are in
# `whole.mojo`.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the store's `_Core`; a
#     Rust tuple result is a `Tuple`.
#   - `FailedPrepare` is here (Rust has it in whole.rs beside `Placement`); it
#     compares through its own `__eq__` (`OrderedMap` has none).
#   - The module is split from `whole.mojo` because `start_untainted` calls
#     `transition_txn` (`jobs_moves.mojo`), which calls `placement_txn` of
#     `whole.mojo`: one module holding both would be an import cycle.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn
from js_types import HostId, JobId, QueueNote

from .._eq import _opt_eq
from .._ordered import OrderedMap, map_eq
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import binding as binding_key
from ..keys import job as job_key
from ..keys import taint as taint_key
from ..record_rows import AllocationRecord, JobRecord
from ..result import JobEnd
from ..result_ops import ended
from ..states import (
    AllocationStep,
    EndReason,
    Exclusion,
    JobState,
    StartFailure,
)
from ._io import commit, get_row, now as store_now
from .callbacks import due_callback
from .core import _Core
from .dispatch import queue_stop
from .host_rows import untainted
from .index import put_allocation, put_job
from .jobs import Beside, with_rows
from .jobs_moves import transition_txn
from .marks import without_mark
from .whole import booked_allocation, placed_job, prepare_rows


struct FailedPrepare(Copyable, Movable, Equatable):
    """How a failed whole-host prepare ends, as the placement engine decided
    it (`fail_prepare_with`)."""

    # The job's failed prepares, this one counted.
    var failed_prepares: UInt32
    # The hosts the job is kept off from now on, each with until when.
    var prepare_bars: OrderedMap[HostId, Exclusion]
    # Whether the job has used up its prepares: it ends failed to start with
    # `StartFailure.ExclusiveNotReady` instead of going back to queued.
    var terminal: Bool
    # The queue note the engine decided for a job that goes back to queued,
    # applied to its queue status in the same transaction when there is one;
    # the engine gives none for a terminal failure, whose job keeps the status
    # of its placement.
    var queue: Optional[QueueNote]

    def __init__(
        out self,
        failed_prepares: UInt32,
        var prepare_bars: OrderedMap[HostId, Exclusion],
        terminal: Bool,
        var queue: Optional[QueueNote],
    ):
        """The decision."""
        self.failed_prepares = failed_prepares
        self.prepare_bars = prepare_bars^
        self.terminal = terminal
        self.queue = queue^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.failed_prepares == other.failed_prepares
            and map_eq(self.prepare_bars, other.prepare_bars)
            and self.terminal == other.terminal
            and _opt_eq(self.queue, other.queue)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def fail_prepare_with[
    S: Store, I: IdSource, B: Beside
](
    core: _Core[S, I], id: JobId, failed: FailedPrepare, mut beside: B
) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
    """The failed prepare of a placed whole-host job, as the placement engine
    decided it (design sections 5.4 and 6.2; the one allocation freed with no
    confirmation from the host, since no container was made). In one
    transaction:

    - the job row, at its version, takes `failed`'s count and bars; when
      `failed` is not terminal it goes back to queued with no host and no
      placement time (its submit time is kept, so it keeps its place in the
      queue), and when it is terminal it ends failed to start with
      `StartFailure.ExclusiveNotReady`, as `end_job` ends a job;
    - the allocation row, at its version, becomes freed with
      `EndReason.FailedPrepare`;
    - the rows `beside` gives for the freed allocation are put, as `free_with`
      puts them;
    - the job's `mark/<id>` is deleted at the version read, or its absence is
      a precondition when there is none;
    - any start of the allocation is deleted from the host's dispatch queue,
      at the version read (a placed whole-host job is queued none, and is sent
      no stop).

    Returns the job and the allocation as written.

    Raises what `requeue_failed_prepare` raises: `unexpected_state` when the
    job is not placed; `illegal_transition` when it does not need the whole
    host or a cancel was asked for; `no_allocation`; `allocation_not_booked`;
    `stale`, also when the mark row changed (or was written) before the
    commit; as for any read and write."""
    var rows = prepare_rows(core, id)
    var now = store_now(core)
    var counted = rows[0][0].copy()
    counted.failed_prepares = failed.failed_prepares
    counted.prepare_bars = failed.prepare_bars.copy()
    var notes = List[QueueNote]()
    if failed.queue:
        notes.append(failed.queue.value().copy())
    _ = counted.queue.apply_all(notes, now)
    var after = counted.copy()
    if failed.terminal:
        var end = JobEnd.failed_to_start(StartFailure.ExclusiveNotReady)
        after = ended(counted, end, now, core.retention)
    else:
        after.state = JobState.Queued
        after.host = None
        after.placed_at = None
    var freed = rows[1][0].copy()
    freed.step = AllocationStep.Freed
    freed.freed_at = Optional[StoreTime](now)
    freed.end_reason = Optional[EndReason](EndReason.FailedPrepare)
    var txn = put_job(
        Txn(),
        Optional[JobRecord](rows[0][0].copy()),
        after,
        Cond.version(rows[0][1]),
    )
    txn = put_allocation(
        txn^,
        Optional[AllocationRecord](rows[1][0].copy()),
        freed,
        Cond.version(rows[1][1]),
    )
    txn = without_mark(core, with_rows(txn^, beside.rows(freed)), id)
    txn = queue_stop(
        core,
        txn^,
        rows[0][0],
        Optional[AllocationRecord](rows[1][0].copy()),
        True,
        now,
    )
    txn = due_callback(core, txn^, after, now)
    _ = commit(core, id, txn^)
    core.told_end(failed.terminal, after)
    return Tuple[JobRecord, AllocationRecord](after^, freed^)


def restart_prepare[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, deadline: StoreTime
) raises JobStoreError -> AllocationRecord:
    """The prepare of a placed whole-host job starts again (an agent's hello):
    in one transaction the allocation row, at its version, takes `deadline` as
    its `prepare_deadline` and nothing else changes, with the job's row, at its
    version, a precondition. Returns the allocation as written.

    Raises `not_found`; `unexpected_state` when the job is not placed;
    `not_whole_host`; `no_allocation`; `allocation_not_booked` when the
    allocation is releasing or freed; `stale` when either row changed before
    the commit; as for any read and write."""
    var job = placed_job(core, id)
    if not job[0].spec.needs.is_whole_host():
        raise JobStoreError.not_whole_host(id)
    var allocation = booked_allocation(core, id)
    var restarted = allocation[0].copy()
    restarted.prepare_deadline = Optional[StoreTime](deadline)
    var txn = put_allocation(
        Txn(),
        Optional[AllocationRecord](allocation[0].copy()),
        restarted,
        Cond.version(allocation[1]),
    )
    txn = txn^.check(job_key(id), Cond.version(job[1]))
    _ = commit(core, id, txn^)
    return restarted^


def start_untainted[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId, host: HostId) raises JobStoreError -> JobRecord:
    """Moves the placed whole-host job `id` on `host` to starting, as
    `transition` moves it (its start is queued for the host in the same
    transaction), when no row holds the host tainted: the host's `taint/<host>`
    row and the taint its binding `hosts/binding/<host>` holds are read, and
    the commit checks the first absent and the binding at the version read, so
    a taint any server stores in between makes the start `stale` rather than
    letting the job start on a tainted host (design `multi-instance.md`,
    section 3.3). Returns the job as it is after the move.

    Raises `host_tainted` when a row holds the host tainted, and nothing is
    written; `corrupt` when the binding cannot be read for its taint; otherwise
    as `transition` from placed to starting."""
    var taint_at_key = taint_key(host)
    var taint = get_row(core, taint_at_key)
    var binding = get_row(core, binding_key(host))
    var check = untainted(id, host, taint, binding)
    var moved = transition_txn(core, id, JobState.Placed, JobState.Starting)
    var txn = moved[0].copy()
    txn = txn^.check(taint_at_key^, Cond.absent())
    txn = txn^.check(check[0].copy(), check[1])
    _ = commit(core, id, txn^)
    return moved[1].copy()
