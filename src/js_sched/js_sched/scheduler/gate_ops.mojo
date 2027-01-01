# =============================================================================
# gate_ops.mojo: the scheduler's part of the backfill gate: the settings that
# hold workers and operations, and what a queued operation brings to the
# backfill check.
#
# The port of the `impl Scheduler` of crates/js-sched/src/scheduler/gate.rs
# (`with_backfill`, `reserve_outside`, `release_outside`, `place_only_on`,
# `set_cpu_judged`, `set_memory_judged`, `backfill_ask`, `overdue_margin_ms`,
# `wall_ceiling_ms`) and of `Placed::noted` of reservation_log.rs, which reads
# the servable types and the gate and so cannot sit with `Placement`.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first; the builder `with_backfill`
#   changes it in place.
# - `noted` takes the `Placed` by value and answers it with its placement
#   filled in.
# - A max wall time is `UInt64` nanoseconds.
# =============================================================================

from js_sched.backfill import Ask, Backfill
from js_sched.ordered import OrderedMap, set_contains
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.gate import Holds
from js_sched.scheduler.reservation_log import Placement
from js_sched.scheduler.servable.attempt import Attempt
from js_sched.scheduler.servable.servable import Placed
from js_types.sched import FarmTime, OperationId, WorkerId


def noted(var placed: Placed, attempt: Attempt, holds: Holds) -> Placed:
    """`placed`, with what `attempt` expected of it in a round whose holds so far
    are `holds`: a lease on a worker `attempt` saw held went there as backfill."""
    var backfilled = set_contains(attempt.reserved, placed.worker)
    var holder = Optional[OperationId]()
    if backfilled:
        holder = holds.holder(placed.worker)
    placed.placement = Placement(
        estimate=attempt.backfill.duration,
        backfilled=backfilled,
        holder=holder^,
    )
    return placed^


def with_backfill(mut s: Scheduler, backfill: Backfill):
    """Places work on a held worker as `backfill` allows: a worker held for a
    whole-machine request or an action that owns its worker, or for a blocked
    head, with or without `with_whole_node`, takes an operation after the holder
    in queue order only if the operation ends, with the margin to spare
    (`Backfill.with_margin`, a minute unless set), by the holder's start time
    there. The start time is taken by the pick that holds the worker: the end of
    the worker's tail for a whole-machine request or an owner action, the first
    instant the head's charge fits for a head. A hold made again on the same
    worker keeps the earlier start, so work placed since never moves it later.
    Work ahead of the holder in queue order is placed as before. The default
    (`Backfill.default`) places nothing on a held worker.

    The setting also times leases for the pick of a worker to drain: a lease at
    or past its end reads as ending the margin from now, and with bounds
    enforced a lease with neither an estimate nor a max wall time counts as
    ending at its start plus the ceiling (its worker's tail stays unknown for
    backfill)."""
    s.backfill.settings = backfill


def reserve_outside(mut s: Scheduler, var worker: WorkerId, start: Optional[FarmTime]):
    """Holds `worker` for a request this scheduler does not queue, expected to
    start there at `start` (empty: not known). From the next placement round no
    operation is placed on it, a probe pinned to it included, except as backfill
    that ends by `start` (`with_backfill`); and no request of this scheduler
    holds it. A second call for `worker` replaces its start. The lease server
    passes the hosts its registry has marked for whole-node requests this way,
    with each mark's tail end."""
    var ms = Optional[UInt64]()
    if start:
        ms = Optional[UInt64](start.value().as_millis())
    s.backfill.outside.insert(worker^, ms)


def release_outside(mut s: Scheduler, worker: WorkerId):
    """Ends the hold `reserve_outside` put on `worker`: from the next round it
    takes work as any worker does. A worker not held outside is left as it is."""
    _ = s.backfill.outside.remove(worker)


def place_only_on(mut s: Scheduler, operation: OperationId, var workers: List[WorkerId]):
    """Holds `operation` to `workers` (a sorted set): from the next placement
    round it is placed on none but them, and on an empty set on none at all,
    whatever else would take it. A second call replaces the set. While it waits,
    an operation held to a set holds no worker for itself, as a whole-machine
    request or an action that owns its worker otherwise does. The set is dropped
    with the operation (retired or forgotten as queued). An operation never given
    a set is placed as before.

    The lease server's registry offers each start only the hosts eligible for
    it, and passes them this way; once the start is booked it passes an empty
    set, so the operation is never placed again by the scheduler alone."""
    s.backfill.only.insert(operation, workers^)


def set_cpu_judged(
    mut s: Scheduler, operation: OperationId, var workers: OrderedMap[WorkerId, UInt64]
):
    """Leaves the CPU of `operation` on `workers` to the caller, each with the
    CPU booked there, in millicores, with the operation's lease added (the
    caller's own sum, over the lease's curve and the leases there). From the next
    placement round, on a worker named, none of the scheduler's CPU tests is made
    of the operation: not the load predicate's CPU inequality, at minute 0 or
    over the horizon, and, where admission is not by load, not the sum of booked
    CPU; the pack limit reads the CPU figure given in place of the worker's
    booked sum. Memory, the cold cap, GPUs, VM slots, the capacity bound of a
    single request and every other check stay as they are, and the caller reports
    its own CPU refusals as `RefusalKind.CpuCurve`. A worker not named is judged
    as ever. A second call replaces the map (an empty one restores the
    scheduler's tests), and the map is dropped with the operation, as
    `place_only_on`'s set is."""
    s.backfill.judged.insert(operation, workers^)


def set_memory_judged(
    mut s: Scheduler, operation: OperationId, var workers: List[WorkerId]
):
    """Leaves the memory tests of `operation` on `workers` (a sorted set) to the
    caller (the job service's memory curves, summed point by point, on the hosts
    `--memory-curve-hosts` names). From the next placement round, on a worker
    named, none of the scheduler's memory tests of an action is made: not the
    predicted-memory inequality of the load predicate (at minute 0 on the horizon
    path, or on the flat path) and not the flat memory guard. A VM keeps the
    guard. CPU, the cold cap, GPUs, VM slots and every other check stay as they
    are, and the caller reports its own memory refusals as
    `RefusalKind.MemoryCurve`. A second call replaces the set (an empty one
    restores the tests), and the set is dropped with the operation, as
    `place_only_on`'s set is."""
    s.backfill.memory_judged.insert(operation, workers^)


def backfill_ask(s: Scheduler, operation: OperationId) -> Ask:
    """What queued `operation` brings to the backfill check (`Backfill`): how
    long it counts by its max wall time and the P90 of its key's wall minutes, as
    the setting reads them, and the setting's margin."""
    var wall = s.max_walls.get(operation)
    var key = s.ops.value_ref(s.ops.index_of(operation)).request.key.copy()
    var p90 = s.admission.wall_minutes_p90(s.curves, key)
    return s.backfill.settings.ask(wall, p90)


def overdue_margin_ms(s: Scheduler) -> UInt64:
    """How long a lease at or past its end is read as still running, from now, in
    milliseconds: the setting's margin (`Backfill.with_margin`)."""
    return s.backfill.settings.margin_ms()


def wall_ceiling_ms(s: Scheduler) -> Optional[UInt64]:
    """The longest a lease runs when bounds are enforced, in milliseconds; empty
    when they are not (`Backfill.enforced`)."""
    return s.backfill.settings.ceiling_ms()
