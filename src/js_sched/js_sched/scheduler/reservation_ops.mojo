# =============================================================================
# reservation_ops.mojo: the scheduler's part of keeping the reservation records
# (`reservation`).
#
# The port of the `impl Scheduler` of crates/js-sched/src/scheduler/
# reservation_log.rs: `recording_reservations`, `take_reservations`,
# `reservation_ended` and `record_release`. The log itself is in
# `reservation_log.mojo`.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first; `recording_reservations`
#   changes the scheduler in place.
# - `reservation_ended` takes the `ReservationEnd` itself where Rust takes a
#   closure that makes it, so a caller builds it whether or not the scheduler
#   records.
# - The estimate of a `LeaseRelease` is in nanoseconds: the placement's
#   milliseconds times 1,000,000, saturating (Rust `Duration::from_millis`).
# =============================================================================

from js_sched.reservation import (
    LeaseRelease,
    ReservationEnd,
    ReservationEvent,
    ReservationRecord,
)
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.reservation_log import Log, core_millis
from js_types.sched import OperationId

comptime _NS_PER_MS: UInt64 = 1_000_000


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if a > UInt64.MAX - b:
        return UInt64.MAX
    return a + b


def recording_reservations(mut s: Scheduler):
    """Keeps a `ReservationEvent` for each large request that leaves the queue
    and each lease that ends, until `take_reservations` takes them. Off by
    default, so a caller that never takes them does not collect them without
    end."""
    s.backfill.log = Optional[Log](Log())


def take_reservations(mut s: Scheduler) -> List[ReservationEvent]:
    """What happened to reservations and leases since the last call, oldest
    first; always empty unless built with `recording_reservations`."""
    if not s.backfill.log:
        return List[ReservationEvent]()
    var out = s.backfill.log.value().events.copy()
    s.backfill.log.value().events = List[ReservationEvent]()
    return out^


def reservation_ended(
    mut s: Scheduler, operation: OperationId, var end: ReservationEnd
):
    """`operation` left the queue as `end` says: emits its record if it is a
    tracked large request, counting the backfill still running on its worker up
    to now. That backfill is no longer counted to it: a later reservation of the
    same request (its lease given up, the request blocked again) counts only the
    backfill placed around that one."""
    if not s.backfill.log:
        return
    var at = s.backfill.log.value().open.index_of(operation)
    if at < 0:
        return
    var open = s.backfill.log.value().open.remove_at(at).value.copy()
    var now = s.now
    var running = UInt64(0)
    for i in range(len(s.held)):
        ref held = s.held.value_mut(i)
        if held.placement.holder and held.placement.holder.value() == operation:
            held.placement.holder = Optional[OperationId]()
            var used = core_millis(held.booked.cpu_millis, held.granted_at, now)
            running = _sat_add(running, used)
    var backfilled = _sat_add(open.backfilled, running)
    s.backfill.log.value().events.append(
        ReservationEvent.Ended(
            ReservationRecord(
                operation=operation,
                blocked_at=open.blocked_at,
                reserved_at=open.reserved_at,
                estimated_start=open.estimated_start,
                last_estimate=open.last_estimate,
                moves=open.moves,
                backfilled_core_seconds=backfilled // 1_000_000,
                ended_at=now,
                end=end^,
            )
        )
    )


def record_release(mut s: Scheduler, operation: OperationId):
    """The lease `operation` holds is about to end: records its release, and
    adds its backfill to the request whose worker it was placed on, if that one
    still waits."""
    if not s.backfill.log:
        return
    var now = s.now
    var holding = s.ops.value_ref(s.ops.index_of(operation)).state.holding()
    if not holding:
        return
    var lease = holding.value().lease.copy()
    var at = s.held.index_of(lease)
    if at < 0:
        return
    ref held = s.held.value_ref(at)
    var placement = held.placement
    if placement.holder:
        var open_at = s.backfill.log.value().open.index_of(placement.holder.value())
        if open_at >= 0:
            var used = core_millis(held.booked.cpu_millis, held.granted_at, now)
            ref entry = s.backfill.log.value().open.value_mut(open_at)
            entry.backfilled = _sat_add(entry.backfilled, used)
    var estimate = Optional[UInt64]()
    if placement.estimate:
        var ms = placement.estimate.value()
        if ms > UInt64.MAX // _NS_PER_MS:
            estimate = Optional[UInt64](UInt64.MAX)
        else:
            estimate = Optional[UInt64](ms * _NS_PER_MS)
    s.backfill.log.value().events.append(
        ReservationEvent.Released(
            LeaseRelease(
                lease=lease,
                operation=operation,
                worker=holding.value().worker.copy(),
                granted_at=held.granted_at,
                released_at=now,
                estimate=estimate,
                backfilled=placement.backfilled,
            )
        )
    )
