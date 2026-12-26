# =============================================================================
# whole.mojo: the placements of a job on a host, as a whole-host job and the
# claimed placement need them, and the reads a placement, a requeue and a
# restart share.
#
# The port of the first part of crates/js-jobs/src/store/whole.rs: a placement
# that writes its prepare deadline and its own wall limit and drops the job's
# mark in the same commit (`place_with`), the placement decided on the rows the
# transaction locked (`place_claimed`), the transaction of a placement
# (`placement_txn`, `build_placement`, `decide_placement`), and the reads and
# refusals that a placement, a requeue and a restart share (`prepare_rows`,
# `placed_job`, `booked_allocation`), so the operations of the other topic
# modules and the ones of `whole_prepare.mojo` refuse the same way. Each is one
# transaction whose preconditions are the versions of the rows it read, so a
# row that changed in between makes it `JobStoreError.stale`. The failed
# prepare, the restart of a prepare and the start of a prepared job are in
# `whole_prepare.mojo`.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the store's `_Core`.
#     `Placement.prepare_timeout` is `prepare_timeout_ns` (nanoseconds).
#   - Rust tuples are `Tuple`s, as in `jobs.mojo`: a job with its allocation is
#     a `Tuple[JobRecord, AllocationRecord]`, a transaction with what it writes
#     a `Tuple[Txn, JobRecord, AllocationRecord]`, a record with the version it
#     was read at a `Tuple[Record, Version]`.
#   - `place_claimed` is decided by `_PlaceDecider`, a `CheckedDecider` (Rust
#     passes a closure to `claim_decide`); the decision's failure is kept by
#     the `Decided` adapter and re-raised after the store call, in the order
#     Rust's `match` gives: a failure of the store, then a committed claim,
#     then the decision's failure, then a conflict.
#   - `decide_placement` is generic over the view it reads through (Rust's
#     `&mut dyn TxnRead`), and over the `_Core` (Rust's `&self`).
#   - `Placement` compares through its own `__eq__` (`JobStartSpec` has none,
#     so `start` compares through `job_start_spec_eq`).
#   - `FailedPrepare` is in `whole_prepare.mojo`, with its only user.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn, TxnRead, Version
from js_types import HostId, JobId, Prediction, QueueNote
from js_wire import JobStartSpec

from .._eq import _list_eq, _opt_eq
from .._ordered import OrderedSet
from .._wire_eq import job_start_spec_eq
from ..codec.core import Carried
from ..error import JobStoreError
from ..ids import AllocationId, IdSource
from ..keys import allocation as allocation_key
from ..keys import cordon as cordon_key
from ..keys import hostbook as hostbook_key
from ..keys import hostmark as hostmark_key
from ..keys import job as job_key
from ..keys import mark as mark_key
from ..record import Booked, Capacity
from ..record_rows import AllocationRecord, JobRecord
from ..states import AllocationStep, JobState, SizedFrom
from ..wake import Wake, wakes_of
from ._io import (
    CheckedDecider,
    Decided,
    claim_decide,
    commit,
    now as store_now,
    refuse_moved,
    tell,
    view_get,
)
from .core import _Core
from .dispatch import with_start
from .host_rows import refuse_host
from .index import put_allocation, put_job
from .jobs import (
    allocation_at,
    allocation_row,
    booking_of,
    fresh_allocation_id,
    job_at,
    job_row,
    live_in,
    live_rows_in,
    read_allocation,
)
from .marks import without_mark
from .taints import with_taint


struct Placement(Copyable, Movable, Equatable):
    """What a placement writes beside its booking (`place_with`)."""

    # For a whole-host placement: how long (in nanoseconds) the agent has to
    # report the host ready; the allocation's `prepare_deadline` is the
    # placement's time plus this. Empty: no deadline.
    var prepare_timeout_ns: Optional[UInt64]
    # The placement's wall limit when it is shorter than the job's own
    # (`AllocationRecord.wall_limit_secs`).
    var wall_limit_secs: Optional[UInt64]
    # Which history sized the job's booking (`AllocationRecord.sized_from`);
    # empty for a job that named both its CPU and its memory, and for a
    # whole-host placement.
    var sized_from: Optional[SizedFrom]
    # What placement predicted of the job and its host
    # (`AllocationRecord.prediction`); empty when the placer predicted nothing.
    var prediction: Optional[Prediction]
    # The queue notes the engine decided for the job, applied in order to its
    # queue status in the same transaction (`docs/design/queue-status.md`):
    # what pass 2 told it since the last pass, then its placement.
    var queue: List[QueueNote]
    # The start the host's agent is sent for this placement, kept in the start
    # message the placement queues for the host (`DispatchMessage.start`); its
    # job id, allocation id and placement time are set to the placement's own.
    # Empty: the message carries no body. A whole-host placement queues no
    # start (its job starts once its host is ready), so this is not kept for
    # one.
    var start: Optional[JobStartSpec]
    # The live allocations of the host that the placement was decided on: what
    # the caller's picture of the host held when it judged the host's room, its
    # own placements since included. With a value, `place_claimed` refuses the
    # placement as `host_moved` when its transaction finds a live allocation
    # of the host that this does not name, so two servers that each judge a
    # host's room from their own picture (an update's overlap) never both book
    # the same room, on any axis the caller judged, those the store holds to no
    # capacity (a host's CPU booked by curve) among them. An allocation freed
    # since the picture was read only leaves more room. Empty: no such check.
    # Only `place_claimed` reads it.
    var seen: Optional[OrderedSet[AllocationId]]

    def __init__(out self):
        """The default placement: nothing written beside the booking."""
        self.prepare_timeout_ns = None
        self.wall_limit_secs = None
        self.sized_from = None
        self.prediction = None
        self.queue = List[QueueNote]()
        self.start = None
        self.seen = None

    def __eq__(self, other: Self) -> Bool:
        if not _opt_eq(self.prepare_timeout_ns, other.prepare_timeout_ns):
            return False
        if not _opt_eq(self.wall_limit_secs, other.wall_limit_secs):
            return False
        if not _opt_eq(self.sized_from, other.sized_from):
            return False
        if not _opt_eq(self.prediction, other.prediction):
            return False
        if not _list_eq(self.queue, other.queue):
            return False
        if not _opt_eq(self.seen, other.seen):
            return False
        if Bool(self.start) != Bool(other.start):
            return False
        if self.start:
            return job_start_spec_eq(self.start.value(), other.start.value())
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# -- placements ------------------------------------------------------------------


def place_with[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    id: JobId,
    var host: HostId,
    booked: Booked,
    var placement: Placement,
) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
    """`place`, with what `placement` says written beside the booking and the
    job's mark dropped in the same transaction. The allocation row gets a
    `prepare_deadline` of the store's time now plus
    `Placement.prepare_timeout_ns` (the time that is also the job's
    `placed_at`), and the placement's `wall_limit_secs`. The job's `mark/<id>`
    is deleted at the version read, or its absence is a precondition when there
    is none, so a mark written in between makes the placement stale rather than
    leaving a mark on a placed job.

    Raises what `place` raises; `stale` also when the mark row changed (or was
    written) before the commit."""
    var built = placement_txn(core, id, host^, booked, placement^)
    var txn = without_mark(core, built[0].copy(), id)
    _ = commit(core, id, txn^)
    return Tuple[JobRecord, AllocationRecord](
        built[1].copy(), built[2].copy()
    )


struct _PlaceDecider[S: Store, I: IdSource](CheckedDecider):
    """The decision of `place_claimed`: the transaction that places the job,
    decided on what the claim's view shows, with the job and allocation it
    writes and its wakes kept for after the call."""

    var core: _Core[Self.S, Self.I]
    var id: JobId
    var host: HostId
    var booked: Booked
    var placement: Placement
    var capacity: Optional[Capacity]
    var now: StoreTime
    # The job and allocation the decision writes, once it decided.
    var placed: Optional[Tuple[JobRecord, AllocationRecord]]
    # The wakes of the transaction the decision made.
    var wakes: OrderedSet[Wake]

    def __init__(
        out self,
        core: _Core[Self.S, Self.I],
        id: JobId,
        host: HostId,
        booked: Booked,
        placement: Placement,
        capacity: Optional[Capacity],
        now: StoreTime,
    ):
        self.core = core.copy()
        self.id = id.copy()
        self.host = host.copy()
        self.booked = booked
        self.placement = placement.copy()
        self.capacity = capacity.copy()
        self.now = now
        self.placed = None
        self.wakes = OrderedSet[Wake]()

    def decide[
        R: TxnRead
    ](mut self, mut view: R) raises JobStoreError -> Optional[Txn]:
        var decided = decide_placement(
            self.core,
            view,
            self.id,
            self.host,
            self.booked,
            self.placement,
            self.capacity,
            self.now,
        )
        var txn = self.core.guard_txn(decided[0].copy())
        self.wakes = wakes_of(txn)
        self.placed = Optional[Tuple[JobRecord, AllocationRecord]](
            Tuple[JobRecord, AllocationRecord](
                decided[1].copy(), decided[2].copy()
            )
        )
        return Optional[Txn](txn^)


def place_claimed[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    id: JobId,
    host: HostId,
    booked: Booked,
    placement: Placement,
    capacity: Optional[Capacity],
) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
    """`place_with` decided on the rows the placement's own transaction has
    locked, which is how a server places a queued job when other servers place
    too.

    The job's row is claimed first (`FOR UPDATE SKIP LOCKED` on Postgres): a
    job another transaction holds is `stale` at once and is left to it,
    without waiting. Then, in the same transaction, the job, its earlier
    allocation, its mark and the host's live allocations are read as they
    stand, so the decision is made on what the commit finds and not on a
    picture read earlier:

    - the job must still be queued (a placement by another server made it
      `unexpected_state`);
    - with `capacity`, the host's live allocations plus this booking must fit
      it, else `host_full` and nothing is written (the conditional update that
      reserves the capacity: the booking and the check are one transaction);
    - the host must not be cordoned: a live `cordon/<host>` row is
      `host_cordoned` and nothing is written (the commit checks the row absent
      too);
    - the host must not be tainted: a live `taint/<host>` row, or a text
      `taint_reason` in the host's binding row (`hosts/binding/<host>`), is
      `host_tainted`;
    - the host must not be marked to scale down: a `hostmark/<host>` row is
      `host_marked`;
    - none of the job's host ports may be held by a live allocation on the
      host, else `port_taken`;
    - with `Placement.seen`, every live allocation of the host must be one it
      names, else `host_moved` and nothing is written: the caller judged the
      host's room on a picture that a placement made since (by another server)
      has left behind;
    - the host's reservation row (`hostbook/<host>`) is written at the version
      the transaction read, so a reader that works from a picture of the host
      sees it moved.

    Returns the job and the allocation as written.

    Raises what `place_with` raises; `stale` also when the job's row is held by
    another transaction or its commit's preconditions failed; `host_moved`;
    `host_full`; `host_cordoned`; `host_tainted`; `host_marked`; `port_taken`.
    On a guarded view the commit also checks the node row, and a row that
    moved is `node_moved`."""
    var claim = List[String]()
    claim.append(job_key(id))
    # The store's time is read before the transaction opens: a call on the
    # store from inside the decision would need a second connection while the
    # decision holds one.
    var now = store_now(core)
    var decided = Decided[_PlaceDecider[S, I]](
        _PlaceDecider[S, I](core, id, host, booked, placement, capacity, now)
    )
    var outcome = claim_decide(core, claim, decided)
    tell(core, outcome.is_committed(), decided.inner.wakes)
    if outcome.is_committed() and decided.inner.placed:
        return decided.inner.placed.value().copy()
    if decided.failed:
        raise decided.failed.value().copy()
    if outcome.is_conflict():
        _ = refuse_moved(core, outcome.conflict_value())
    raise JobStoreError.stale(id)


def decide_placement[
    S: Store, I: IdSource, R: TxnRead
](
    core: _Core[S, I],
    mut read: R,
    id: JobId,
    host: HostId,
    booked: Booked,
    placement: Placement,
    capacity: Optional[Capacity],
    now: StoreTime,
) raises JobStoreError -> Tuple[Txn, JobRecord, AllocationRecord]:
    """The transaction `place_claimed` commits, decided on what `read` shows,
    with `now` the store's time it stamps the placement with, and the job and
    allocation it writes. It reads only through `read`."""
    var job_at_key = job_key(id)
    var row = view_get(read, job_at_key)
    if not row:
        raise JobStoreError.not_found(id)
    var job = job_at(core, job_at_key, row.value().value)
    var earlier_key = allocation_key(id)
    var earlier_row = view_get(read, earlier_key)
    var earlier = Optional[Tuple[AllocationRecord, Version]]()
    if earlier_row:
        earlier = Optional[Tuple[AllocationRecord, Version]](
            Tuple[AllocationRecord, Version](
                allocation_at(earlier_key, earlier_row.value().value),
                earlier_row.value().version.copy(),
            )
        )
    # The host's reservation row is read first, so the host's allocations are
    # summed after any placement ahead of this one on the host has committed,
    # and not before (on Postgres the decision runs while the store holds its
    # commit head, which no placement shares).
    var book_key = hostbook_key(host)
    var book_row = view_get(read, book_key)
    var book_cond = Cond.absent()
    if book_row:
        book_cond = Cond.version(book_row.value().version)
    # The host's live allocations are read once, for the capacity and the
    # picture both, and only when one of them is to be checked.
    var live = List[AllocationRecord]()
    if capacity is not None or placement.seen is not None:
        live = live_in(host, live_rows_in(read, host))
    if capacity:
        var booking = booking_of(host, live)
        if not capacity.value().has_room(booking, booked):
            raise JobStoreError.host_full(id, host)
    if view_get(read, cordon_key(host)):
        raise JobStoreError.host_cordoned(id, host)
    var ports = OrderedSet[UInt16]()
    for i in range(len(job.spec.ports)):
        _ = ports.insert(job.spec.ports[i].host)
    var binding = refuse_host(read, id, host, ports)
    # Judged last, so a host that a named row closes answers that row's
    # refusal.
    if placement.seen:
        for i in range(len(live)):
            if not placement.seen.value().contains(live[i].allocation_id):
                raise JobStoreError.host_moved(id, host)
    var built = build_placement(
        core,
        id,
        Tuple[JobRecord, Version](job^, row.value().version.copy()),
        earlier^,
        host.copy(),
        booked,
        placement.copy(),
        now,
    )
    var mark_at = mark_key(id)
    var txn = built[0].copy()
    var mark_row = view_get(read, mark_at)
    if mark_row:
        txn = txn^.delete(mark_at^, Cond.version(mark_row.value().version))
    else:
        txn = txn^.check(mark_at^, Cond.absent())
    txn = txn^.put(book_key^, String(built[2].allocation_id), book_cond)
    txn = txn^.check(binding[0].copy(), binding[1])
    return Tuple[Txn, JobRecord, AllocationRecord](
        txn^, built[1].copy(), built[2].copy()
    )


def placement_txn[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    id: JobId,
    var host: HostId,
    booked: Booked,
    var placement: Placement,
) raises JobStoreError -> Tuple[Txn, JobRecord, AllocationRecord]:
    """The transaction that places the queued job `id` on `host` as `place`
    describes, with `placement` written beside the booking, and the job and
    allocation it writes. For the store."""
    var job = job_row(core, id)
    var earlier = read_allocation(core, id)
    var now = store_now(core)
    return build_placement(
        core, id, job^, earlier^, host^, booked, placement^, now
    )


def build_placement[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    id: JobId,
    var job: Tuple[JobRecord, Version],
    var earlier: Optional[Tuple[AllocationRecord, Version]],
    var host: HostId,
    booked: Booked,
    var placement: Placement,
    now: StoreTime,
) raises JobStoreError -> Tuple[Txn, JobRecord, AllocationRecord]:
    """The transaction that places the queued job `id`, read at `job`, on a
    host as `place` describes, given its `earlier` allocation as read and the
    store's time `now`, and the job and allocation it writes. It makes no call
    on the store (but for minting the allocation's id)."""
    if job[0].state != JobState.Queued:
        raise JobStoreError.unexpected_state(id, JobState.Queued, job[0].state)
    var allocation_cond = Cond.absent()
    var earlier_id = Optional[AllocationId]()
    var before = Optional[AllocationRecord]()
    if earlier:
        ref held = earlier.value()
        if held[0].step != AllocationStep.Freed:
            raise JobStoreError.allocation_held(id, held[0].step)
        allocation_cond = Cond.version(held[1])
        earlier_id = Optional[AllocationId](held[0].allocation_id)
        before = Optional[AllocationRecord](held[0].copy())
    var allocation_id = fresh_allocation_id(core, earlier_id)
    var host_ports = OrderedSet[UInt16]()
    for i in range(len(job[0].spec.ports)):
        _ = host_ports.insert(job[0].spec.ports[i].host)
    var deadline = Optional[StoreTime]()
    if placement.prepare_timeout_ns:
        deadline = Optional[StoreTime](
            now.saturating_add(placement.prepare_timeout_ns.value())
        )
    var allocation = AllocationRecord(
        job=id.copy(),
        allocation_id=allocation_id,
        host=host.copy(),
        booked=booked,
        host_ports=host_ports.keys(),
        step=AllocationStep.Booked,
        created_at=now,
        freed_at=None,
        end_reason=None,
        prepare_deadline=deadline^,
        wall_limit_secs=placement.wall_limit_secs,
        sized_from=placement.sized_from,
        prediction=placement.prediction.copy(),
        carried=Carried(),
    )
    var placed = job[0].copy()
    placed.state = JobState.Placed
    placed.host = Optional[HostId](host^)
    placed.placed_at = Optional[StoreTime](now)
    placed.attempt = job[0].attempt.copy().placed()
    _ = placed.queue.apply_all(placement.queue, now)
    var txn = put_job(
        Txn(),
        Optional[JobRecord](job[0].copy()),
        placed,
        Cond.version(job[1]),
    )
    txn = put_allocation(txn^, before, allocation, allocation_cond)
    txn = with_taint(txn^, placed, allocation.host)
    txn = with_start(txn^, allocation, placement.start.copy(), now)
    # A host with a cordon in force, or marked to scale down, is placed on by
    # no one: the commit conflicts.
    txn = txn^.check(cordon_key(allocation.host), Cond.absent())
    txn = txn^.check(hostmark_key(allocation.host), Cond.absent())
    return Tuple[Txn, JobRecord, AllocationRecord](
        txn^, placed^, allocation^
    )


# -- shared reads and refusals ----------------------------------------------------------


def prepare_rows[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Tuple[
    Tuple[JobRecord, Version], Tuple[AllocationRecord, Version]
]:
    """The job `id` and its allocation, each at the version read, for the
    failed prepare of a placed whole-host job: the job is placed, needs the
    whole host and has no cancel asked for (it is then cancelled, not
    requeued), and the allocation is booked (a releasing or freed one already
    ended, and its first end stands). For the store."""
    var job = placed_job(core, id)
    if not (job[0].spec.needs.is_whole_host() and not job[0].cancel_requested):
        raise JobStoreError.illegal_transition(
            id, job[0].state, JobState.Queued
        )
    var allocation = booked_allocation(core, id)
    return Tuple[Tuple[JobRecord, Version], Tuple[AllocationRecord, Version]](
        job^, allocation^
    )


def placed_job[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Tuple[
    JobRecord, Version
]:
    """The job `id` at the version read, when it is placed. For the store."""
    var job = job_row(core, id)
    if job[0].state != JobState.Placed:
        raise JobStoreError.unexpected_state(id, JobState.Placed, job[0].state)
    return job^


def booked_allocation[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Tuple[
    AllocationRecord, Version
]:
    """The allocation of the job `id` at the version read, when it is booked.
    For the store."""
    var allocation = allocation_row(core, id)
    if allocation[0].step != AllocationStep.Booked:
        raise JobStoreError.allocation_not_booked(id, allocation[0].step)
    return allocation^
