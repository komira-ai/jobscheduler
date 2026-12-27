# =============================================================================
# held.mojo: the requeue after a start a host refused (`requeue_held`).
#
# The port of crates/js-jobs/src/store/held.rs. A host held for maintenance
# refuses every start with the code `host-held`, a host with no room for the
# job refuses it with `no-capacity`, a host still fetching the job's bundle
# refuses it with `bundle-pending`, and a host whose input provider did not
# mount a source of the job within its agent's wait refuses it
# `input-unavailable: provider-wait`; each makes nothing, so the job goes back
# to the queue and its allocation is freed at once, as after a failed
# whole-host prepare, without counting a failure. One transaction whose
# preconditions are the versions of the rows it read, so a row that changed in
# between makes it `JobStoreError.stale`.
#
# Differences from the Rust code:
#   - `JobStore.requeue_held` is the free function `requeue_held(core, ...)`
#     over the store core (CONVENTIONS.md, "The job store").
#   - `Beside` (Rust's `&dyn Fn(&AllocationRecord) -> Vec<Row>`) is the trait
#     of `store/moves.mojo`; `requeue_held` is generic over it and takes it
#     `mut`, so a counting implementation can keep its count.
#   - The pair `(JobRecord, AllocationRecord)` is a `Tuple`.
#   - `RequeuedFor` is a struct with `comptime` members (`RequeuedFor.Held`,
#     `.Capacity`, `.BundlePending`, `.Input`), as the other unit enums.
#   - Durations: none are used here.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn
from js_types import HostId, QueueNote

from .._ordered import OrderedMap, map_eq
from ..ids import IdSource, JobId
from ..error import JobStoreError
from ..record_rows import AllocationRecord, JobRecord
from ..states import AllocationStep, EndReason, Exclusion, JobState
from ._io import commit, now
from .core import _Core
from .dispatch import queue_stop
from .index import put_allocation, put_job
from .jobs import Beside, job_row, with_rows
from .whole import booked_allocation


struct RequeuedFor(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which refusal sent a job back to the queue (`HeldRequeue.refused`): the
    list of the job row that the refusing host is appended to, if any."""

    var _v: UInt8

    # The host is held for maintenance (the agent's code `host-held`): the host
    # is appended to `JobRecord.held_refusals`.
    comptime Held = RequeuedFor(_v=0)
    # The host had no room for the job (the agent's code `no-capacity`): the
    # host is appended to `JobRecord.capacity_refusals`.
    comptime Capacity = RequeuedFor(_v=1)
    # The host is fetching the job's bundle and holds it not yet (the agent's
    # code `bundle-pending`): the host is appended to no list. The fetch ends
    # on its own, held or failed, so nothing counts these requeues; the job's
    # queue deadline bounds the wait.
    comptime BundlePending = RequeuedFor(_v=2)
    # The host's input provider did not mount a source of the job within its
    # agent's wait (the agent's detail `input-unavailable: provider-wait`): the
    # host is appended to `JobRecord.input_refusals`.
    comptime Input = RequeuedFor(_v=3)

    def __init__(out self, *, _v: UInt8):
        """The value whose code is `_v`."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def name(self) -> String:
        """The name of the variant: Rust's `Debug` text."""
        if self._v == 0:
            return String("Held")
        if self._v == 1:
            return String("Capacity")
        if self._v == 2:
            return String("BundlePending")
        return String("Input")

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        writer.write(self.name())


struct HeldRequeue(Copyable, Equatable, Movable):
    """What the requeue after a start a host refused writes beside the move, as
    the caller decided it (`requeue_held`)."""

    # The refusal that sent the job back, which decides the list the refusing
    # host is added to, if any.
    var refused: RequeuedFor
    # The hosts the job is kept off from now on, each with until when: its bars
    # with the refusing host's added.
    var prepare_bars: OrderedMap[HostId, Exclusion]
    # The queue note the job's queue status takes in the same transaction, when
    # there is one.
    var queue: Optional[QueueNote]

    def __init__(
        out self,
        refused: RequeuedFor,
        var prepare_bars: OrderedMap[HostId, Exclusion],
        var queue: Optional[QueueNote],
    ):
        """A requeue for `refused` with `prepare_bars` and the queue note."""
        self.refused = refused
        self.prepare_bars = prepare_bars^
        self.queue = queue^

    def __eq__(self, other: Self) -> Bool:
        if self.refused != other.refused:
            return False
        if not map_eq(self.prepare_bars, other.prepare_bars):
            return False
        if Bool(self.queue) != Bool(other.queue):
            return False
        if self.queue is not None and self.queue.value() != other.queue.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self.__eq__(other)


def requeue_held[
    S: Store, I: IdSource, B: Beside
](
    core: _Core[S, I],
    id: JobId,
    var requeue: HeldRequeue,
    mut beside: B,
) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
    """A placed or starting job whose start the host of its allocation refused,
    as held, for capacity, while it fetches the job's bundle or for its input
    provider's wait, goes back to queued, in one transaction:

    - the job row, at its version, becomes queued with no host and no placement
      time (its submit time is kept, so it keeps its place in the queue), takes
      `requeue`'s bars and queue note, and appends the allocation's host to
      `held_refusals` for `RequeuedFor.Held`, to `capacity_refusals` for
      `.Capacity`, to `input_refusals` for `.Input`, and to none for
      `.BundlePending`; its failed-prepare count is kept as it is;
    - the allocation row, at its version, becomes freed with `EndReason.Refused`
      (the host made no container, so there is nothing for it to confirm);
    - the rows `beside` gives for the freed allocation are put, as `free_with`
      puts them;
    - the start of the allocation is deleted from the host's dispatch queue, at
      the version read, and no stop is queued: the host already answered the
      start.

    Its next placement gets a new allocation id. Returns the job and the
    allocation as written. Raises `not_found`; `unexpected_state` when the job
    is neither placed nor starting; `illegal_transition` when a cancel was asked
    for (it is then cancelled, not requeued); `no_allocation`;
    `allocation_not_booked` when the allocation is already releasing or freed
    (its first end stands); `stale` when either row changed before the commit;
    as for any read and write."""
    var job_read = job_row(core, id)
    var job = job_read[0].copy()
    var job_version = job_read[1].copy()
    if job.state != JobState.Placed and job.state != JobState.Starting:
        raise JobStoreError.unexpected_state(
            id.copy(), JobState.Placed, job.state
        )
    if job.cancel_requested:
        raise JobStoreError.illegal_transition(
            id.copy(), job.state, JobState.Queued
        )
    var allocation_read = booked_allocation(core, id)
    var allocation = allocation_read[0].copy()
    var allocation_version = allocation_read[1].copy()
    var at = now(core)
    var held_refusals = job.held_refusals.copy()
    var capacity_refusals = job.capacity_refusals.copy()
    var input_refusals = job.input_refusals.copy()
    if requeue.refused == RequeuedFor.Held:
        held_refusals.append(allocation.host.copy())
    elif requeue.refused == RequeuedFor.Capacity:
        capacity_refusals.append(allocation.host.copy())
    elif requeue.refused == RequeuedFor.Input:
        input_refusals.append(allocation.host.copy())
    var queued = job.copy()
    queued.state = JobState.Queued
    queued.host = Optional[HostId]()
    queued.placed_at = Optional[StoreTime]()
    queued.prepare_bars = requeue.prepare_bars.copy()
    queued.held_refusals = held_refusals^
    queued.capacity_refusals = capacity_refusals^
    queued.input_refusals = input_refusals^
    var notes = List[QueueNote]()
    if requeue.queue:
        notes.append(requeue.queue.value().copy())
    _ = queued.queue.apply_all(notes, at)
    var freed = allocation.copy()
    freed.step = AllocationStep.Freed
    freed.freed_at = Optional[StoreTime](at)
    freed.end_reason = Optional[EndReason](EndReason.Refused)
    var txn = put_job(
        Txn(),
        Optional[JobRecord](job.copy()),
        queued,
        Cond.version(job_version),
    )
    txn = put_allocation(
        txn^,
        Optional[AllocationRecord](allocation.copy()),
        freed,
        Cond.version(allocation_version),
    )
    txn = with_rows(txn^, beside.rows(freed.copy()))
    txn = queue_stop(
        core,
        txn^,
        job,
        Optional[AllocationRecord](allocation.copy()),
        False,
        at,
    )
    _ = commit(core, id, txn^)
    return Tuple[JobRecord, AllocationRecord](queued^, freed^)
