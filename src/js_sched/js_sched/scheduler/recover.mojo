# =============================================================================
# recover.mojo: taking up again the operations a state store holds: a scheduler
# rebuilt after its process ended, or taken over by another.
#
# The port of crates/js-sched/src/scheduler/recover.rs: `OTHER_PROCESS`,
# `Recovered`, `Fate`, `RecoveredLease`, `fate`, `recover`, `take_in`,
# `skip_to`, `take_up`, `hold_recovered_leases`, `adopt` and `book`.
#
# A recovered operation is queued at the scheduler's time now, and its
# whole-node state (the marks and the bars) starts empty: `Recovered` carries
# none of it. A caller that keeps that state outside the scheduler puts it back
# with `restore_whole`, the operation's original queue time included, so that a
# restart neither moves a mark nor resets the operation's age in the queue. It
# calls it under the same lock as `recover` (or `take_in`) and before the next
# placement round, which would otherwise mark from the reset state.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first. `Fate.avoid` is a sorted
#   list; `hold_recovered_leases` takes `wait_ns` nanoseconds.
# - `adopt` takes the registering `Worker` by `mut`; `book` answers what it
#   booked.
# =============================================================================

from js_sched.admission.profile import Profile
from js_sched.admission.state import Admission
from js_sched.fence import LEASE_GRACE_NS
from js_sched.input import Request
from js_sched.ordered import set_insert
from js_sched.scheduler.core import (
    Held,
    Operation,
    QueueKey,
    Scheduler,
    StartSent,
)
from js_sched.scheduler.reservation_log import Placement
from js_sched.scheduler.worker import Worker
from js_sched.state import OpState
from js_types.sched import (
    FarmRun,
    FarmTime,
    LeaseId,
    LeaseKind,
    MemoryRun,
    OperationId,
    Resources,
    WaiterId,
    WorkerId,
)
from js_types.sched.usage import LeaseCost

# The daemon process number a recovered lease is booked under when the process
# that ran it is not known to be the one that registers: no registered process
# has it.
comptime OTHER_PROCESS: UInt64 = UInt64.MAX


struct Fate(Copyable, Movable, Equatable):
    """What an operation's faults changed in the scheduler, which a scheduler
    that takes the operation over must hold too: the memory it books now (raised
    by a kill), its runs killed for memory, and the budgets its other faults
    spent (farm runs, the nodes placement avoids, leases given up as not
    started)."""

    # The memory booking the next run takes, in bytes: `Request.resources`'s
    # `memory_bytes` after the raise. The request in the store is the submitted
    # one.
    var booked_bytes: UInt64
    # The operation's runs killed for memory, oldest first.
    var memory_runs: List[MemoryRun]
    # The operation's runs that ended as the farm's fault, oldest first
    # (`FARM_RERUNS` bounds them).
    var farm_runs: List[FarmRun]
    # The workers placement skips for the operation while another could run it,
    # as a sorted set.
    var avoid: List[WorkerId]
    # How many of its leases were given up as not started (`NOT_STARTED_RERUNS`
    # bounds them).
    var not_started: UInt32

    def __init__(out self):
        """The default fate: nothing changed."""
        self.booked_bytes = 0
        self.memory_runs = List[MemoryRun]()
        self.farm_runs = List[FarmRun]()
        self.avoid = List[WorkerId]()
        self.not_started = 0

    def is_empty(self) -> Bool:
        """Whether the operation's faults changed nothing, so there is nothing to
        write down."""
        return (
            len(self.memory_runs) == 0
            and len(self.farm_runs) == 0
            and len(self.avoid) == 0
            and self.not_started == 0
        )

    def __eq__(self, other: Self) -> Bool:
        if (
            self.booked_bytes != other.booked_bytes
            or self.not_started != other.not_started
            or len(self.memory_runs) != len(other.memory_runs)
            or len(self.farm_runs) != len(other.farm_runs)
            or len(self.avoid) != len(other.avoid)
        ):
            return False
        for i in range(len(self.memory_runs)):
            if self.memory_runs[i] != other.memory_runs[i]:
                return False
        for i in range(len(self.farm_runs)):
            if self.farm_runs[i] != other.farm_runs[i]:
                return False
        for i in range(len(self.avoid)):
            if self.avoid[i] != other.avoid[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RecoveredLease(Copyable, Movable, Equatable):
    """A committed lease of a `Recovered` operation."""

    # The lease.
    var lease: LeaseId
    # The worker it was granted to.
    var worker: WorkerId
    # What admission charged it when it was granted, as its grant record
    # (`LeaseGrant.cost`) held it: the scheduler charges the lease that and never
    # asks the estimator again. Empty for a row written before costs were kept:
    # it is charged its request's cores and no memory.
    var cost: Optional[LeaseCost]

    def __init__(
        out self, lease: LeaseId, var worker: WorkerId, var cost: Optional[LeaseCost]
    ):
        """A recovered lease."""
        self.lease = lease
        self.worker = worker^
        self.cost = cost^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.worker == other.worker
            and self.cost == other.cost
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Recovered(Copyable, Movable, Equatable):
    """An unfinished operation as the state store holds it."""

    # The operation's id, as it was granted.
    var operation: OperationId
    # What it runs.
    var request: Request
    # The one caller the scheduler holds it for: the callers it had are gone with
    # the process that held them, and a client that asks for the action again
    # joins it.
    var waiter: WaiterId
    # The committed lease it holds, if one was granted and not given up.
    var lease: Optional[RecoveredLease]
    # How many of its leases were lost before (counted by `with_loss_requeues`),
    # as the store holds it.
    var losses: UInt32
    # What the operation's faults changed (kills for memory, farm runs,
    # not-started give-ups), as the store holds it; empty for an operation that
    # has none (or a store written before the row existed).
    var fate: Optional[Fate]

    def __init__(
        out self,
        operation: OperationId,
        var request: Request,
        waiter: WaiterId,
        var lease: Optional[RecoveredLease],
        losses: UInt32,
        var fate: Optional[Fate],
    ):
        """A recovered operation with every field given."""
        self.operation = operation
        self.request = request^
        self.waiter = waiter
        self.lease = lease^
        self.losses = losses
        self.fate = fate^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.operation == other.operation
            and self.request == other.request
            and self.waiter == other.waiter
            and self.lease == other.lease
            and self.losses == other.losses
            and self.fate == other.fate
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def fate(s: Scheduler, operation: OperationId) -> Optional[Fate]:
    """What the faults of `operation` changed, to write down for a successor;
    empty when they changed nothing, or the scheduler no longer holds it."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[Fate]()
    ref op = s.ops.value_ref(at)
    var out = Fate()
    out.booked_bytes = op.request.resources.memory_bytes
    out.memory_runs = s.memory.runs(operation)
    out.farm_runs = op.farm_runs.copy()
    out.avoid = op.avoid.copy()
    out.not_started = op.not_started
    if out.is_empty():
        return Optional[Fate]()
    return Optional[Fate](out^)


def recover(
    mut s: Scheduler,
    term: UInt64,
    next_operation: OperationId,
    next_seq: UInt64,
    var operations: List[Recovered],
):
    """Takes `operations` up in an empty scheduler, which grants leases under
    `term` from `next_seq` and operation ids from `next_operation` on (both past
    every id the store ever named or reserved, finished operations' included, so
    no id names two). Leases are placed without limit until `use_seq_block` sets
    one.

    An operation with no lease is queued. One with a lease holds it on its
    worker, which has not registered with this scheduler yet: for `LEASE_GRACE`
    the lease is neither given up for silence nor counted against the worker, and
    when the worker registers it is booked there as a lease whose `Start` went to
    an earlier session of the same daemon process. The worker's first heartbeat
    then decides: a lease it lists is kept (the run is re-bound), one it leaves
    out goes back to the queue at once, charged to no budget. A worker that does
    not register in the grace has its leases given up as a silent worker's are."""
    s.term = term
    s.next_op = next_operation.value
    s.next_seq = next_seq
    for recovered in operations:
        take_up(s, recovered.copy())


def take_in(mut s: Scheduler, var recovered: Recovered) -> Bool:
    """Takes up one operation a running scheduler does not hold, as `recover`
    does at start: the store holds it (another writer queued it, or this one
    queued it and never learned the write landed), and a request for the same
    action joins it. The ids handed out from now on are past its id.

    An operation this scheduler already holds is left as it is, and `False` is
    answered: the store's rows of an operation are removed when its finish is
    written, which can be later than the scheduler finishing it, so a row that
    outlives the scheduler's own copy is no news. Taking it up again would put a
    finished operation back in the queue (a second run) over the answer held for
    it."""
    skip_to(s, OperationId(value=recovered.operation.value + 1))
    if s.ops.contains(recovered.operation):
        return False
    take_up(s, recovered^)
    return True


def skip_to(mut s: Scheduler, next: OperationId):
    """Hands out ids from `next` on, if that is past the next one: the store's
    counter is ahead of this scheduler's (it holds an operation this scheduler
    never saw)."""
    s.next_op = max(s.next_op, next.value)


def take_up(mut s: Scheduler, var recovered: Recovered):
    """Takes up `recovered`, whatever the scheduler holds (`recover` and `take_in`
    check first)."""
    var until = s.now.saturating_add(LEASE_GRACE_NS)
    var id = recovered.operation
    var request = recovered.request.copy()
    var fate = Fate()
    if recovered.fate:
        fate = recovered.fate.value().copy()
    if fate.booked_bytes > 0:
        # A booking never falls: the store's request may carry a larger one than
        # the row (a floor applied at submit).
        request.resources.memory_bytes = max(
            request.resources.memory_bytes, fate.booked_bytes
        )
    s.memory.restore(id, fate.memory_runs.copy())
    if request.joinable():
        s.in_flight.insert(request.key.copy(), id)
    var committed_lease = Optional[LeaseId]()
    var state: OpState
    if recovered.lease:
        var recovered_lease = recovered.lease.value().copy()
        var lease = recovered_lease.lease
        var worker = recovered_lease.worker.copy()
        committed_lease = Optional[LeaseId](lease)
        # A session no worker has: the heartbeat reconcile takes the lease for one
        # that went to an earlier session of the process.
        var process = UInt64(0)
        var known = s.workers.index_of(worker)
        if known >= 0:
            process = s.workers.value_ref(known).process
        var cost: LeaseCost
        if recovered_lease.cost:
            cost = recovered_lease.cost.value()
        else:
            cost = Admission.booked_cost(request)
        var held = Held(
            id,
            request.resources.copy(),
            Admission.with_key_hash(cost, request),
            Optional[String](),
            s.now,
            Placement.default(),
        )
        held.start_sent = Optional[StartSent](
            StartSent(at=s.now, session=UInt64.MAX, process=process)
        )
        # A worker that registered already is not adopted again: the lease is
        # booked on it now, or its end would release a booking it never made.
        if known >= 0:
            held.booked = book(s.workers.value_mut(known), request, lease, held.cost)
        else:
            if not s.awaited.contains(worker):
                s.awaited.insert(worker.copy(), until)
        s.held.insert(lease, held^)
        state = OpState.Leased(lease, worker^, committed=True)
    else:
        _ = set_insert(s.queue, QueueKey(request.qos.copy(), id))
        state = OpState.Queued()
    var waiters = List[WaiterId]()
    waiters.append(recovered.waiter)
    var op = Operation(request^, waiters^, s.now)
    op.state = state^
    op.committed_lease = committed_lease
    op.farm_runs = fate.farm_runs.copy()
    op.avoid = fate.avoid.copy()
    op.not_started = fate.not_started
    op.losses = recovered.losses
    s.ops.insert(id, op^)


def hold_recovered_leases(
    mut s: Scheduler, now: FarmTime, worker: WorkerId, wait_ns: UInt64
):
    """Keeps the recovered leases of `worker` for `wait_ns` nanoseconds from `now`
    (after it registers, if it has not), whatever its first heartbeat lists: they
    went to a daemon process that may be another than the one that registers, and
    that process may still run them until it fences. A lease the heartbeat leaves
    out is then given up as one lost to another process
    (`RequeueReason.Replaced`) once `wait_ns` has passed, and not at once.

    Does nothing for a worker that has not registered and no recovered lease
    waits for, and is not remembered for one that gets a lease later."""
    var from_time = now
    if s.now > now:
        from_time = s.now
    var until = from_time.saturating_add(wait_ns)
    var known = s.workers.index_of(worker)
    if known >= 0:
        if until > s.workers.value_ref(known).handover_ends:
            s.workers.value_mut(known).handover_ends = until
        for i in range(len(s.held)):
            var at = s.ops.index_of(s.held.value_ref(i).operation)
            var holding = s.ops.value_ref(at).state.holding()
            if holding and holding.value().worker == worker:
                if s.held.value_ref(i).start_sent:
                    var sent = s.held.value_ref(i).start_sent.value()
                    s.held.value_mut(i).start_sent = Optional[StartSent](
                        StartSent(at=sent.at, session=sent.session, process=OTHER_PROCESS)
                    )
    elif s.awaited.contains(worker):
        s.other_process.insert(worker.copy(), until)


def adopt(mut s: Scheduler, id: WorkerId, mut worker: Worker):
    """Books the recovered leases of `id`, which is registering as `worker`, on
    it."""
    if not s.awaited.remove(id):
        return
    var other_process = s.other_process.remove(id)
    if other_process:
        worker.handover_ends = other_process.value()
    # A recovered lease books the request the store holds. A key floor is not
    # raised onto it: the store does not say what the lease was granted at, and a
    # floor set after the grant (by a sibling's kill) would book more than the
    # lease runs under, so its own kill would step the ladder past a rung and
    # count as a new event.
    for i in range(len(s.held)):
        var at = s.ops.index_of(s.held.value_ref(i).operation)
        var holding = s.ops.value_ref(at).state.holding()
        if not holding or not (holding.value().worker == id):
            continue
        if other_process and s.held.value_ref(i).start_sent:
            var sent = s.held.value_ref(i).start_sent.value()
            s.held.value_mut(i).start_sent = Optional[StartSent](
                StartSent(at=sent.at, session=sent.session, process=OTHER_PROCESS)
            )
        var lease = s.held.key_at(i)
        var cost = s.held.value_ref(i).cost
        var booked = book(worker, s.ops.value_ref(at).request, lease, cost)
        s.held.value_mut(i).booked = booked^


def book(mut worker: Worker, request: Request, lease: LeaseId, cost: LeaseCost) -> Resources:
    """Books the lease of `request`, which the state store holds, on `worker`:
    answers what it booked."""
    var booked = worker.booking(request)
    if request.kind == LeaseKind.WholeMachine:
        worker.whole = True
    else:
        if worker.exclusive(request):
            worker.whole = True
        var charged = worker.charged_whole(request, cost)
        worker.load_state.insert(
            lease, charged, request.kind == LeaseKind.Vm, Optional[Profile]()
        )
    worker.booked = worker.booked.saturating_add(booked)
    worker.leases += 1
    return booked^
