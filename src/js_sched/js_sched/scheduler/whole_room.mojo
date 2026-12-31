# =============================================================================
# whole_room.mojo: reads of the whole-node state by worker and by operation: which
# worker an operation marks or holds, which operation holds a worker whole, and
# whether a worker can take a whole-machine lease now.
#
# The port of crates/js-sched/src/scheduler/whole/room.rs: `Room`,
# `whole_marked_worker`, `whole_holder` and `whole_room`.
#
# As `whole_state` does, they read what the last placement round recorded (the
# marks) and what the scheduler holds (leases, bars, workers), with the code
# placement uses; the bars and whether a worker is live are read at the
# scheduler's time now. They change nothing.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first; `Room.barred_for` is a sorted
#   list.
# =============================================================================

from js_sched.input import serves
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.servable.servable import Servable
from js_types.sched import LeaseKind, OperationId, WorkerId


struct Room(Copyable, Movable, Equatable):
    """What a worker offers whole-machine requests now (`whole_room`)."""

    # Whether a whole-machine lease could be placed on it by the facts placement
    # reads: it is registered, heard from within the lease grace, serving and not
    # cordoned, it serves whole-machine leases, and it holds no lease. Caps, marks,
    # bars and holds are not read here, so `quiet` alone is not leave to place:
    # `marked_for` and `barred_for` say who may take it, and a hold set with
    # `reserve_outside` keeps every request of this scheduler off it but as
    # backfill.
    var quiet: Bool
    # The operations it is barred to now (`whole_barred`), as a sorted set.
    var barred_for: List[OperationId]
    # The whole-machine operation whose mark is on it, as of the last placement
    # round (`whole_mark`): that operation waits for the worker to empty and is
    # granted it when it does; work after it in queue order may use the worker
    # meanwhile only as backfill.
    var marked_for: Optional[OperationId]

    def __init__(out self):
        """The default room: not quiet, barred to none, marked for none."""
        self.quiet = False
        self.barred_for = List[OperationId]()
        self.marked_for = Optional[OperationId]()

    def __eq__(self, other: Self) -> Bool:
        if (
            self.quiet != other.quiet
            or self.marked_for != other.marked_for
            or len(self.barred_for) != len(other.barred_for)
        ):
            return False
        for i in range(len(self.barred_for)):
            if self.barred_for[i] != other.barred_for[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def whole_marked_worker(s: Scheduler, operation: OperationId) -> Optional[WorkerId]:
    """The worker whole-machine `operation` marks (as of the last placement round,
    `whole_mark`) or holds under its lease, leased or running. Empty for one that
    does neither, and for an operation that is not a whole-machine request or that
    the scheduler does not hold."""
    var marked = s.drain.marks.get(operation)
    if marked:
        return Optional[WorkerId](marked.value().worker.copy())
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[WorkerId]()
    ref op = s.ops.value_ref(at)
    if op.request.kind != LeaseKind.WholeMachine:
        return Optional[WorkerId]()
    var holding = op.state.holding()
    if holding:
        return Optional[WorkerId](holding.value().worker.copy())
    return Optional[WorkerId]()


def whole_holder(s: Scheduler, worker: WorkerId) -> Optional[OperationId]:
    """The whole-machine operation whose lease, leased or running, holds `worker`;
    empty when none does (an action that owns its worker is not one)."""
    for i in range(len(s.held)):
        var id = s.held.value_ref(i).operation
        ref op = s.ops.value_ref(s.ops.index_of(id))
        var holding = op.state.holding()
        var on = Bool(holding) and holding.value().worker == worker
        if on and op.request.kind == LeaseKind.WholeMachine:
            return Optional[OperationId](id)
    return Optional[OperationId]()


def whole_room(s: Scheduler, worker: WorkerId) -> Room:
    """Whether `worker` can take a whole-machine lease now (`Room.quiet`), the
    operations barred from it and the operation that marks it. A worker that has
    not registered is not quiet."""
    var room = Room()
    var servable = Servable(s.workers, s.cordons, s.now)
    var at = s.workers.index_of(worker)
    room.quiet = (
        servable.is_live(worker)
        and at >= 0
        and s.workers.value_ref(at).leases == 0
        and serves(s.workers.value_ref(at).caps, LeaseKind.WholeMachine)
    )
    room.barred_for = s.drain.barred_operations(worker, s.now)
    for i in range(len(s.drain.marks)):
        if s.drain.marks.value_ref(i).worker == worker:
            room.marked_for = Optional[OperationId](s.drain.marks.key_at(i))
            break
    return room^
