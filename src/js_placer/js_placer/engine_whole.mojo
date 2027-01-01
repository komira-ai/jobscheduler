# =============================================================================
# engine_whole.mojo: how the engine feeds its scheduler, and the scheduler
# rounds the whole-host jobs of the engine need.
#
# The port of crates/js-sched-placer/src/whole.rs (`WHOLE_TERM`,
# `take_settings`, `sync_taints`, `whole_tick`, `settle_whole`,
# `unplace_whole_where`, `whole_operations`, `pending`, `pending_on`) and of
# `Engine::feed` of engine.rs. (`leased`, which answers the grant of an operation
# as a `Granted`, is in `engine_hosts`.)
#
# The grants of whole-host jobs are numbered in their own term (`WHOLE_TERM`),
# at a round of their own before any other is placed (`whole_tick`): a round that
# places a job numbers its lease as the job table does, and a whole-host job
# granted there instead is put back (`settle_whole`). The helpers here walk the
# queue's operations (the grants put back, the grants a heartbeat lists), take the
# pool's whole-node settings into the scheduler (`take_settings`) and keep the
# tainted hosts out of the rounds (`sync_taints`).
#
# Differences from Rust:
#
#   - `feed` is here and not with the host calls of `engine_hosts`: `settle_whole`
#     runs after every feed and the rounds here feed the scheduler, and Mojo has
#     no import cycle.
#   - `unplace_whole_where` takes the workers to put back as a sorted list, where
#     Rust takes a predicate; both callers pass a membership test.
#   - `take_settings` gives the scheduler the settings in place; Rust replaces the
#     scheduler by a fresh one for the move and builds the same scheduler.
#   - `pending` answers a `Pending` where Rust answers a tuple, and reads the
#     holding of a leased or running operation: the engine never feeds a start, so
#     an operation it queues is never running.
#   - The sets of hosts are sorted lists (`js_sched.ordered`).
#   - The functions Rust makes `pub(super)` are public here: Mojo has no crate
#     privacy.
# =============================================================================

from js_sched.harness import feed as sched_feed
from js_sched.input import Event
from js_sched.ordered import set_contains, set_of
from js_sched.scheduler.core import Scheduler, with_whole_node
from js_sched.scheduler.ids import unplace_keeping_queued_at
from js_sched.scheduler.recover import Recovered, recover
from js_sched.scheduler.view import next_operation, next_seq
from js_sched.scheduler.view import state as sched_state
from js_types import HostId
from js_types.sched import Effect, FarmTime, LeaseId, OperationId, WorkerId
from js_whole import WholeNodeConfig

from .engine import Engine, TERM
from .map import worker

# The term the engine numbers the grants of the whole-host jobs it queues in.
comptime WHOLE_TERM: UInt64 = 3


struct Pending(Copyable, Movable):
    """A grant of a whole-host job the scheduler holds: its lease and the worker
    it is on."""

    var lease: LeaseId
    """The lease."""
    var worker: WorkerId
    """The worker."""

    def __init__(out self, lease: LeaseId, var worker: WorkerId):
        """The grant `lease` on `worker`."""
        self.lease = lease
        self.worker = worker^


def feed(mut engine: Engine, now: FarmTime, var event: Event) -> List[Effect]:
    """Feeds `event` at `now`, or at the last time fed if that is later. A
    whole-host job it grants a worker outside its own round is put back
    (`settle_whole`)."""
    if now > engine.now:
        engine.now = now
    var effects = sched_feed(engine.sched, engine.now, event^)
    settle_whole(engine)
    return effects^


def take_settings(mut engine: Engine, settings: WholeNodeConfig):
    """Gives the scheduler `settings`, the pool's whole-node settings, when they
    differ from the ones it has."""
    if engine.whole_settings and engine.whole_settings.value() == settings:
        return
    with_whole_node(engine.sched, settings.copy())
    engine.whole_settings = Optional[WholeNodeConfig](settings.copy())


def _difference(a: List[HostId], b: List[HostId]) -> List[HostId]:
    # The hosts of `a` that are not in `b`, in order.
    var out = List[HostId]()
    for host in a:
        if not set_contains(b, host):
            out.append(host.copy())
    return out^


def sync_taints(mut engine: Engine, tainted: List[HostId], now: FarmTime):
    """Brings the scheduler's cordons to `tainted` (sorted), the hosts a taint
    closes now: each host newly in it is cordoned, so that no round marks it or
    grants it, and each host the engine cordoned that is no longer in it is
    uncordoned. Then every grant of a whole-host job on a host of `tainted` is
    put back, keeping the job's queue time: a cordon leaves a grant made before
    it standing, and the job would wait on a host that never becomes open."""
    var cleared = _difference(engine.tainted, tainted)
    var new = _difference(tainted, engine.tainted)
    for host in new:
        _ = feed(engine, now, Event.Cordon(worker(host)))
    for host in cleared:
        _ = feed(engine, now, Event.Uncordon(worker(host)))
    engine.tainted = tainted.copy()
    var barred = List[WorkerId]()
    for host in tainted:
        barred.append(worker(host))
    unplace_whole_where(engine, set_of(barred))


def whole_tick(mut engine: Engine, now: FarmTime):
    """Runs one placement round of the queued whole-host jobs, in a term of
    their own, so that their grants are numbered in `WHOLE_TERM` and the other
    terms' sequences are left as they were. With no whole-host job queued it does
    nothing."""
    if len(engine.whole_jobs) == 0:
        return
    var operation = next_operation(engine.sched)
    var seq = next_seq(engine.sched)
    recover(engine.sched, WHOLE_TERM, operation, engine.whole_seq, List[Recovered]())
    _ = feed(engine, now, Event.Tick())
    engine.whole_seq = next_seq(engine.sched)
    recover(engine.sched, TERM, operation, seq, List[Recovered]())


def settle_whole(mut engine: Engine):
    """Puts back a grant of a whole-host job that a round outside `whole_tick`
    made: it is numbered in another term, and the job queues for its own round
    again."""
    var stray = List[LeaseId]()
    var operations = whole_operations(engine)
    for operation in operations:
        var grant = pending(engine, operation)
        if grant and grant.value().lease.term != WHOLE_TERM:
            stray.append(grant.value().lease)
    for lease in stray:
        _ = unplace_keeping_queued_at(engine.sched, lease)


def unplace_whole_where(mut engine: Engine, off: List[WorkerId]):
    """Puts back every pending grant of a whole-host job on a worker of `off` (a
    sorted set), keeping the job's place in the queue."""
    var on = List[LeaseId]()
    var operations = whole_operations(engine)
    for operation in operations:
        var grant = pending(engine, operation)
        if grant and set_contains(off, grant.value().worker):
            on.append(grant.value().lease)
    for lease in on:
        _ = unplace_keeping_queued_at(engine.sched, lease)


def whole_operations(engine: Engine) -> List[OperationId]:
    """The operation of every whole-host job the engine queues, in job order."""
    var out = List[OperationId]()
    for i in range(len(engine.whole_jobs)):
        out.append(engine.whole_jobs.value_at(i))
    return out^


def pending(engine: Engine, operation: OperationId) -> Optional[Pending]:
    """The pending grant of `operation`: its lease and worker, or nothing when it
    holds none."""
    var state = sched_state(engine.sched, operation)
    if not state:
        return Optional[Pending]()
    var holding = state.value().holding()
    if not holding:
        return Optional[Pending]()
    return Optional[Pending](Pending(holding.value().lease, holding.value().worker.copy()))


def pending_on(engine: Engine, on: WorkerId) -> List[LeaseId]:
    """The pending grants of the whole-host jobs on `on`, in job order."""
    var out = List[LeaseId]()
    var operations = whole_operations(engine)
    for operation in operations:
        var grant = pending(engine, operation)
        if grant and grant.value().worker == on:
            out.append(grant.value().lease)
    return out^

