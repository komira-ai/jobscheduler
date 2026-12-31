# =============================================================================
# memory.mojo: the scheduler's memory floors and kills: the floors learned from
# kills, the key floors, the raise of a queued operation to its floor, and the
# rerun after a memory kill.
#
# The port of the `impl Scheduler` of crates/js-sched/src/scheduler/memory.rs
# (lines 411-832) that is not a builder: `memory_floor`, `take_floor_change`,
# `restore_floors`, `restore_key_floors`, `raise_floor`, `raise_key_floor`,
# `set_size_key`, `floor_key`, `lower_key_floor`, `key_floor`, `key_floor_row`,
# `key_floor_bound`, `key_floor_bound_of`, `raise_to_key_floor`,
# `apply_key_floors`, `reclamp_key_floor`, `undo_key_raise`, `memory_runs`,
# `memory_pressure`, `memory_state`, `rerun_after_memory_kill` and
# `memory_cap`. The builders (`with_memory_floors`, `set_memory_ladder`,
# `with_memory_climb`, `set_memory_climb`) are in `core.mojo`, and `floored` is
# in `queueing.mojo`, which `submit` calls and which this module's reruns call
# (`requeue`).
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first; the records are taken by
#   value.
# - A Rust index of `ops` that panics on an absent operation (`self.ops[&id]`)
#   answers the neutral value here (`False`, or nothing changed): every caller
#   passes an operation it holds.
# - `memory_runs` answers an owned list, empty `Optional` once the scheduler no
#   longer holds the operation; `memory_state` answers a copy.
# =============================================================================

from js_sched.input import Request, serves
from js_sched.requeue import RequeueReason
from js_sched.scheduler.core import KeyApplied, Scheduler
from js_sched.scheduler.fault import farm_fault
from js_sched.scheduler.memory_state import (
    Floor,
    FloorChange,
    FloorRow,
    KeyFloor,
    MemoryState,
    OpKills,
)
from js_sched.scheduler.queueing import requeue
from js_sched.scheduler.worker import Worker
from js_sizing import floor_ceiling, kill_floor
from js_types.sched import (
    FarmFault,
    Failure,
    LeaseKind,
    MemoryKill,
    MemoryRun,
    OperationId,
    ResultRecord,
    WorkKey,
    WorkerId,
)


def memory_floor(s: Scheduler, key: WorkKey) -> Optional[UInt64]:
    """The memory floor of `key`, in bytes: the largest booking a run of it was
    raised to after it passed its own memory limit. A new submission of `key`
    books at least this much memory."""
    return s.memory.floors.get(key)


def take_floor_change(mut s: Scheduler, operation: OperationId) -> FloorChange:
    """The floor change `operation`'s newest requeue made, to write down for a
    successor: the floors of its action and of its size key as they stand, and
    every floor forgotten since the last call (the caller owns those now). Empty
    for an operation the scheduler no longer holds."""
    var change = FloorChange()
    var at = s.ops.index_of(operation)
    if at >= 0:
        var key = s.ops.value_ref(at).request.key.copy()
        var stamped = s.memory.floors.stamped(key)
        if stamped:
            change.raised = Optional[Floor](
                Floor(key=key^, ask=stamped.value().ask, stamp=stamped.value().stamp)
            )
    var size_key = floor_key(s, operation)
    if size_key:
        var stamped = s.memory.key_floors.stamped(size_key.value())
        if stamped:
            change.key_raised = Optional[KeyFloor](
                KeyFloor(
                    key=size_key.value(),
                    ask=stamped.value().ask,
                    stamp=stamped.value().stamp,
                )
            )
    change.evicted = s.memory.floors.take_evicted()
    change.key_evicted = s.memory.key_floors.take_evicted()
    return change^


def restore_floors(mut s: Scheduler, var floors: List[Floor]):
    """Takes up the floors a predecessor wrote down, in an empty scheduler:
    before `recover`. Past the bound, the ones raised longest ago are forgotten
    (and reported by `take_floor_change`)."""
    var rows = List[FloorRow[WorkKey]]()
    for floor in floors:
        rows.append(FloorRow[WorkKey](floor.key.copy(), floor.ask, floor.stamp))
    s.memory.floors.restore(rows^)


def restore_key_floors(mut s: Scheduler, var floors: List[KeyFloor]):
    """`restore_floors` for the key floors."""
    var rows = List[FloorRow[UInt64]]()
    for floor in floors:
        rows.append(FloorRow[UInt64](floor.key, floor.ask, floor.stamp))
    s.memory.key_floors.restore(rows^)


def raise_floor(mut s: Scheduler, floor: Floor) -> Bool:
    """Raises the memory floor of `floor.key` to `floor.ask` if that is more than
    the floor this scheduler holds, or holds none: the raise another scheduler of
    the same state store made and wrote down. A floor never falls, so a stored
    floor at or below the one held changes nothing. The raise is the newest in
    this scheduler's order, as the scheduler's own is; the stamp the store keeps
    is the other scheduler's. Answers whether the floor rose."""
    var held = s.memory.floors.get(floor.key)
    var rises = (not held) or held.value() < floor.ask
    if rises:
        s.memory.floors.raise_to(floor.key, floor.ask)
    return rises


def raise_key_floor(mut s: Scheduler, floor: KeyFloor) -> Bool:
    """`raise_floor` for the key floors."""
    var held = s.memory.key_floors.get(floor.key)
    var rises = (not held) or held.value() < floor.ask
    if rises:
        s.memory.key_floors.raise_to(floor.key, floor.ask)
    return rises


def set_size_key(mut s: Scheduler, operation: OperationId, size_key: UInt64):
    """Names the key `operation`'s kill-driven memory floor is kept under, which
    the caller derives (from the instance, the platform class, the instrument and
    the action's shape) and keeps in its own rows: no scheduler input and no log
    record carries it. Set it for an operation the scheduler is about to allocate
    (its `next_operation`, when the caller knows the submit will not join a twin)
    before the submit is fed, so the first placement round sees it, and again for
    one taken up after a restart. A recovered lease keeps the request the store
    holds: the floor raises queued operations only. Dropped with the operation."""
    s.size_keys.insert(operation, size_key)


def floor_key(s: Scheduler, operation: OperationId) -> Optional[UInt64]:
    """The key of the floor `operation` is subject to: its size key, for a plain
    `action` without GPUs. Other kinds book a share of the worker or all of it,
    not a size learned from earlier runs."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[UInt64]()
    ref request = s.ops.value_ref(at).request
    var size_key = s.size_keys.get(operation)
    if (
        size_key
        and request.kind == LeaseKind.Action
        and request.resources.gpus == 0
        and not request.owns_worker()
        and not request.pin
    ):
        return size_key
    return Optional[UInt64]()


def lower_key_floor(mut s: Scheduler, size_key: UInt64, ask: UInt64) -> Optional[KeyFloor]:
    """Lowers the key floor of `size_key` to `ask` bytes, or forgets it for 0,
    once the caller has decided it is no longer needed (a floor never falls on its
    own). Never raises. Operations already raised keep what they were given.
    Answers the floor as it stands, for the caller to write down (an `ask` of 0:
    the row to delete), or nothing if there was no floor above `ask`."""
    var stamp = s.memory.key_floors.lower(size_key, ask)
    if not stamp:
        return Optional[KeyFloor]()
    return Optional[KeyFloor](KeyFloor(key=size_key, ask=ask, stamp=stamp.value()))


def key_floor(s: Scheduler, size_key: UInt64) -> Optional[UInt64]:
    """The key floor of `size_key`, in bytes: the memory a queued operation with
    it books at least at a placement round, within `key_floor_bound`."""
    return s.memory.key_floors.get(size_key)


def key_floor_row(s: Scheduler, size_key: UInt64) -> Optional[KeyFloor]:
    """The key floor of `size_key` as the state store keeps it (with its stamp),
    if the scheduler holds one."""
    var stamped = s.memory.key_floors.stamped(size_key)
    if not stamped:
        return Optional[KeyFloor]()
    return Optional[KeyFloor](
        KeyFloor(key=size_key, ask=stamped.value().ask, stamp=stamped.value().stamp)
    )


def _could_run(s: Scheduler, worker: Worker, request: Request) -> Bool:
    # A live node that serves the request's kind, satisfies its platform and
    # holds its CPU, GPU and disk request.
    return (
        worker.alive(s.now)
        and serves(worker.caps, request.kind)
        and request.needs.matches(worker.caps)
        and worker.capacity.cpu_millis >= request.resources.cpu_millis
        and worker.capacity.gpus >= request.resources.gpus
        and worker.capacity.disk_bytes >= request.resources.disk_bytes
    )


def key_floor_bound(s: Scheduler, request: Request) -> UInt64:
    """The bound a key floor of `request` stays strictly below, in bytes: the
    memory of the largest live node (cordoned or not) that serves its lease kind,
    satisfies its platform and holds its CPU, GPU and disk request. A booking at
    or above a node's memory owns the node, so a key floor never reaches it. 0
    when no live node could run the request: it then has no key floor."""
    var best = UInt64(0)
    for i in range(len(s.workers)):
        ref worker = s.workers.value_ref(i)
        if _could_run(s, worker, request) and worker.capacity.memory_bytes > best:
            best = worker.capacity.memory_bytes
    return best


def key_floor_bound_of(s: Scheduler, operation: OperationId) -> UInt64:
    """`key_floor_bound` for the request of `operation`; 0 for one the scheduler
    does not hold."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return 0
    return key_floor_bound(s, s.ops.value_ref(at).request)


def raise_to_key_floor(mut s: Scheduler, id: OperationId, bound: Optional[UInt64]):
    """Raises the queued or leased `operation`'s memory to its key's floor, kept
    under `bound` (the live bound of `key_floor_bound` when empty;
    `js_sizing.floor_ceiling`), and remembers what it booked before so
    `reclamp_key_floor` can undo it. Writes the operation's request: the lease
    books it, and a successor recomputes the same booking."""
    var at = s.ops.index_of(id)
    if at < 0:
        return
    var size_key = floor_key(s, id)
    if not size_key:
        return
    var floor = s.memory.key_floors.get(size_key.value())
    if not floor:
        return
    var ask = floor.value()
    var applied = s.ops.value_ref(at).key_applied
    if applied and applied.value().undone:
        return
    var held = s.ops.value_ref(at).request.resources.memory_bytes
    if ask <= held:
        return
    var limit: UInt64
    if bound:
        limit = bound.value()
    else:
        limit = key_floor_bound(s, s.ops.value_ref(at).request)
    var to = min(ask, floor_ceiling(limit))
    if to <= held:
        return
    var base = held
    if applied:
        base = applied.value().base
    s.ops.value_mut(at).key_applied = Optional[KeyApplied](
        KeyApplied(base=base, applied=to, undone=False)
    )
    s.ops.value_mut(at).request.resources.memory_bytes = to


def apply_key_floors(mut s: Scheduler):
    """A placement round's key floor raise for every queued operation, within the
    live bound of each (`key_floor_bound`). Nothing to do while no key floor is
    held."""
    if s.memory.key_floors.asks.is_empty():
        return
    var queued = List[OperationId]()
    for key in s.queue:
        queued.append(key.id)
    for id in queued:
        raise_to_key_floor(s, id, Optional[UInt64]())


def reclamp_key_floor(mut s: Scheduler, id: OperationId) -> Bool:
    """A queued operation whose memory a key floor raised and that no live worker
    is large enough for (the node that made the floor possible left): lowers it to
    the largest size a live node could give, not below what it booked before the
    floor, and answers whether it changed. Anything else that raised its memory
    since (a kill's rung) is left alone."""
    var at = s.ops.index_of(id)
    if at < 0:
        return False
    var current = s.ops.value_ref(at).key_applied
    if not current:
        return False
    var applied = current.value()
    if applied.applied != s.ops.value_ref(at).request.resources.memory_bytes:
        return False
    var live = floor_ceiling(key_floor_bound(s, s.ops.value_ref(at).request))
    var to = max(min(applied.applied, live), applied.base)
    # Whether it was lowered. A raise is lowered here only when no live worker is
    # large enough for it, so `to` is below it; were it not, the write below
    # changes nothing and the caller is told so.
    var lowered = to < applied.applied
    s.ops.value_mut(at).request.resources.memory_bytes = to
    if to > applied.base:
        s.ops.value_mut(at).key_applied = Optional[KeyApplied](
            KeyApplied(base=applied.base, applied=to, undone=False)
        )
    else:
        s.ops.value_mut(at).key_applied = Optional[KeyApplied]()
    return lowered


def undo_key_raise(mut s: Scheduler, id: OperationId):
    """Takes back the raise a key floor made to a queued operation that only a
    worker it would own whole could take: it books what it asked for, and is not
    raised again."""
    var at = s.ops.index_of(id)
    if at < 0 or not s.ops.value_ref(at).key_applied:
        return
    var raised = s.ops.value_ref(at).key_applied.value()
    s.ops.value_mut(at).request.resources.memory_bytes = raised.base
    s.ops.value_mut(at).key_applied = Optional[KeyApplied](
        KeyApplied(base=raised.base, applied=raised.base, undone=True)
    )


def memory_runs(s: Scheduler, operation: OperationId) -> Optional[List[MemoryRun]]:
    """The runs of `operation` killed for memory, oldest first; empty once the
    scheduler no longer holds it."""
    if not s.ops.contains(operation):
        return Optional[List[MemoryRun]]()
    return Optional[List[MemoryRun]](s.memory.runs(operation))


def memory_pressure(s: Scheduler, worker: WorkerId) -> UInt64:
    """How many leases `worker` has killed under memory pressure, below the
    action's own limit, since it first registered."""
    var count = s.memory.pressure.get(worker)
    if count:
        return count.value()
    return 0


def memory_state(s: Scheduler) -> MemoryState:
    """Everything this scheduler keeps about memory kills, as one value to
    compare."""
    return s.memory.copy()


def _push_run(mut s: Scheduler, id: OperationId, var run: MemoryRun):
    var at = s.memory.ops.index_of(id)
    if at < 0:
        s.memory.ops.insert(id, OpKills())
        at = s.memory.ops.index_of(id)
    s.memory.ops.value_mut(at).runs.append(run^)


def rerun_after_memory_kill(
    mut s: Scheduler, record: ResultRecord, failure: Failure
) -> Bool:
    """A committed memory kill (`failure` is `Failure.OutOfMemory` or
    `Failure.NodeMemoryPressure`) of `record`'s operation, whose newest committed
    grant is the record's lease. Answers whether the operation runs again; when it
    does not, the caller finishes it with `failure`.

    It runs again, with no new memory run recorded, when it no longer holds the
    killed lease (the lease was given up, and the operation waits to be granted
    again at its booking). Otherwise the run is recorded and the kill decides, as
    the module says."""
    var id = record.operation
    var at = s.ops.index_of(id)
    if at < 0:
        return True
    var holding = s.ops.value_ref(at).state.holding()
    if not holding or not (holding.value().lease == record.lease):
        return True
    var lease = holding.value().lease
    var worker = holding.value().worker.copy()
    # A leased operation's lease is always held: no branch on it.
    var booked = s.ops.value_ref(at).request.resources.memory_bytes
    var held_at = s.held.index_of(lease)
    if held_at >= 0:
        booked = s.held.value_ref(held_at).booked.memory_bytes
    if failure.is_out_of_memory():
        var request = s.ops.value_ref(at).request.copy()
        var cap = memory_cap(s, request, worker, booked)
        var raised = Optional[UInt64]()
        if s.climb:
            raised = s.ladder.raised(booked, cap)
        _push_run(
            s,
            id,
            MemoryRun(worker=worker.copy(), booked=booked, kill=MemoryKill.OwnLimit(cap)),
        )
        if not raised:
            return False
        var rung = raised.value()
        var size_key = floor_key(s, id)
        var bound = UInt64(0)
        if size_key:
            bound = key_floor_bound(s, request)
        s.ops.value_mut(at).request.resources.memory_bytes = rung
        s.ops.value_mut(at).key_applied = Optional[KeyApplied]()
        s.memory.floors.raise_to(request.key, rung)
        if size_key:
            var current = UInt64(0)
            var held_floor = s.memory.key_floors.get(size_key.value())
            if held_floor:
                current = held_floor.value()
            var kill = kill_floor(current, booked, Optional[UInt64](rung), bound)
            if kill.raised:
                s.memory.key_floors.raise_to(size_key.value(), kill.floor)
        requeue(s, id, RequeueReason.OutOfMemory(booked=booked, raised=rung))
        return True
    var pressure = s.memory.pressure.get(worker)
    var count = UInt64(0)
    if pressure:
        count = pressure.value()
    s.memory.pressure.insert(worker.copy(), count + 1)
    _push_run(
        s,
        id,
        MemoryRun(worker=worker.copy(), booked=booked, kill=MemoryKill.NodePressure()),
    )
    return farm_fault(
        s, id, worker^, FarmFault.NodeMemoryPressure(), RequeueReason.NodeMemoryPressure
    )


def memory_cap(s: Scheduler, request: Request, ran_on: WorkerId, booked: UInt64) -> UInt64:
    """The memory of the largest node that could run `request`, in bytes: one that
    is live (cordoned or not), serves its lease kind, satisfies its platform and
    holds its CPU, GPU and disk request, and always `ran_on`, the node its killed
    run used. A node that is gone does not count; `booked` when none is
    registered. A probe (`Request.pin`) runs on one node only, so its cap is
    `ran_on`'s memory."""
    # A request that owns its worker booked all of one: no node has more.
    if request.owns_worker():
        return booked
    var best = Optional[UInt64]()
    for i in range(len(s.workers)):
        ref worker = s.workers.value_ref(i)
        var counts = s.workers.key_at(i) == ran_on or (
            not request.pin and _could_run(s, worker, request)
        )
        if counts and ((not best) or worker.capacity.memory_bytes > best.value()):
            best = Optional[UInt64](worker.capacity.memory_bytes)
    if best:
        return best.value()
    return booked
