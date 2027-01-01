# =============================================================================
# whole_order.mojo: the order a whole-machine request drains workers in, and the
# end of each lease that order and the backfill read.
#
# The port of the parts of crates/js-sched/src/scheduler/whole.rs that read the
# leases' ends (lines 371-515: `drain_order`, `ranked_end`, `end_times`,
# `overdue_floor`, `lease_ends`) and of `end_bounded` of host_end.rs. (`cap_wall`,
# `host_end_ms` and `lease_host_end` of host_end.rs are in `view.mojo`.)
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first. The Rust slice
#   `&[(OperationId, Placed)]` is a `List[PlacedOp]`.
# - `end_times` answers an `EndTimes` and `ranked_end` a `RankedEnd` for the
#   tuples `(u64, Option<u64>)` and `((u64, Option<u64>), bool)`.
# - `lease_ends` answers a `List[LeaseEnd]` (the list `start_time` reads) for the
#   `BTreeMap<LeaseId, Option<u64>>`.
# =============================================================================

from js_sched.admission.head import LeaseEnd
from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.gate_ops import overdue_margin_ms, wall_ceiling_ms
from js_sched.scheduler.servable.servable import Placed
from js_sched.scheduler.view import host_end_ms, lease_host_end
from js_sched.whole.drain import WholeMark
from js_types.sched import FarmTime, LeaseId, OperationId, WorkerId
from js_whole.cost import DrainCost, HostLoad, drain_cost, tail

# A millisecond, in nanoseconds.
comptime _NS_PER_MS: UInt64 = 1_000_000
# A minute, in milliseconds.
comptime _MS_PER_MINUTE: UInt64 = 60_000


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    var sum = a + b
    if sum < a:
        return UInt64.MAX
    return sum


struct PlacedOp(Copyable, Movable):
    """An operation placed this round, with where."""

    var operation: OperationId
    var placed: Placed

    def __init__(out self, operation: OperationId, var placed: Placed):
        """A placed operation."""
        self.operation = operation
        self.placed = placed^


@fieldwise_init
struct EndTimes(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The end bound of a lease (start plus max wall time, `UInt64.MAX` for a lease
    with none) and its estimated end (empty when unknown), in farm milliseconds."""

    var bound: UInt64
    var estimate: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return self.bound == other.bound and self.estimate == other.estimate

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct RankedEnd(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The end times of a lease as the drain order counts them, and whether its end
    is unknown."""

    var end: EndTimes
    var unknown: Bool

    def __eq__(self, other: Self) -> Bool:
        return self.end == other.end and self.unknown == other.unknown

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _push_end(mut ends: OrderedMap[WorkerId, List[EndTimes]], worker: WorkerId, end: EndTimes):
    var at = ends.index_of(worker)
    if at < 0:
        ends.insert(worker.copy(), List[EndTimes]())
        at = ends.index_of(worker)
    ends.value_mut(at).append(end)


def drain_order(s: Scheduler, placed: List[PlacedOp]) -> List[DrainCost]:
    """The registered workers by drain cost, cheapest first: by the least tail,
    whether or not whole-node settings are on; among workers that cost the same,
    the one of the earlier machine provider (`set_provider_rank`), then the first
    by name. `placed` are this round's placements, not yet held. With bounds
    enforced (`with_backfill`) a lease whose end is not known counts as ending at
    its start plus the ceiling (`ranked_end`), and its worker's `tail_end` stays
    empty, so nothing backfills there."""
    # Every held lease belongs to an operation that holds it. Each entry is the end
    # bound of a lease and its estimated end.
    var ends = OrderedMap[WorkerId, List[EndTimes]]()
    var unknown = List[String]()
    var ceiling = wall_ceiling_ms(s)
    for i in range(len(s.held)):
        var operation = s.held.value_ref(i).operation
        var begun = s.held.value_ref(i).granted_at
        if s.held.value_ref(i).started_at:
            begun = s.held.value_ref(i).started_at.value()
        var ranked = ranked_end(
            s, operation, begun.as_millis(), lease_host_end(s, operation), ceiling
        )
        var holding = s.ops.value_ref(s.ops.index_of(operation)).state.holding()
        if holding:
            var worker = holding.value().worker.copy()
            _push_end(ends, worker, ranked.end)
            if ranked.unknown:
                _ = set_insert(unknown, worker.as_str())
    for entry in placed:
        var ranked = ranked_end(
            s,
            entry.operation,
            s.now.as_millis(),
            host_end_ms(s, entry.placed.worker),
            ceiling,
        )
        _push_end(ends, entry.placed.worker, ranked.end)
        if ranked.unknown:
            _ = set_insert(unknown, entry.placed.worker.as_str())
    var loads = List[HostLoad]()
    for i in range(len(s.workers)):
        var name = s.workers.key_at(i)
        var own = ends.remove(name)
        var end_bounds = List[UInt64]()
        var est_ends = List[Optional[UInt64]]()
        if own:
            for end in own.value():
                end_bounds.append(end.bound)
                est_ends.append(end.estimate)
        ref w = s.workers.value_ref(i)
        loads.append(
            HostLoad(
                id=name.as_str(),
                leases=UInt64(w.leases),
                end_bounds=end_bounds^,
                est_ends=est_ends^,
                provider_rank=w.provider_order(),
            )
        )
    var order = drain_cost(loads, s.now.as_millis())
    for i in range(len(order)):
        if set_contains(unknown, order[i].id):
            order[i].tail_end = Optional[UInt64]()
    return order^


def ranked_end(
    s: Scheduler,
    operation: OperationId,
    start: UInt64,
    host_end: UInt64,
    ceiling: Optional[UInt64],
) -> RankedEnd:
    """The end times of a lease of `operation` started at `start` (`end_times`) as
    the drain order counts them, and whether its end is unknown (neither an
    estimate nor a bound of its own or its host's). Given `ceiling`, the longest
    any lease runs, an unknown end counts as a bound at `start` plus `ceiling`, read
    as any bound is (a margin from now once it has passed); without, it stays
    unknown."""
    var end = end_times(s, operation, start, host_end)
    var unknown = end.bound == UInt64.MAX and not end.estimate
    if unknown and ceiling:
        return RankedEnd(
            overdue_floor(s, _sat_add(start, ceiling.value()), Optional[UInt64]()), True
        )
    return RankedEnd(end, unknown)


def end_times(s: Scheduler, operation: OperationId, start: UInt64, host_end: UInt64) -> EndTimes:
    """The end bound (start plus max wall time, the latest time there is for a
    lease with none) and the estimated end (start plus the P90 of the wall minutes
    of its key, raw; unknown when the key has none) of a lease of `operation`
    started at `start`. A lease whose end is now or already past is read as ending
    the margin from now (`overdue_floor`)."""
    var bound = UInt64.MAX
    var wall = s.max_walls.get(operation)
    if wall:
        bound = _sat_add(start, wall.value() // _NS_PER_MS)
    bound = min(bound, host_end)
    var key = s.ops.value_ref(s.ops.index_of(operation)).request.key.copy()
    var minutes = s.admission.wall_minutes_p90(s.curves, key)
    var estimate = Optional[UInt64]()
    if minutes:
        estimate = Optional[UInt64](_sat_add(start, UInt64(minutes.value()) * _MS_PER_MINUTE))
    return overdue_floor(s, bound, estimate)


def overdue_floor(s: Scheduler, bound: UInt64, estimate: Optional[UInt64]) -> EndTimes:
    """`bound` and `estimate` of a lease as the scheduler reads them. A lease whose
    end (the estimate cut to the bound, else the bound) is now or already past still
    holds its worker until something ends it, so it is read as ending the margin
    from now (`with_backfill`, a minute unless set): the bound is that time and the
    estimate is dropped. It never reads as ending now, so a worker whose leases are
    late never looks cheaper to drain than one whose leases end within the margin. A
    lease that ends after now keeps its own times, however soon."""
    var now = s.now.as_millis()
    var end = bound
    if estimate:
        end = min(estimate.value(), bound)
    if end <= now:
        return EndTimes(_sat_add(now, overdue_margin_ms(s)), Optional[UInt64]())
    return EndTimes(bound, estimate)


def _end_of(times: EndTimes) -> Optional[UInt64]:
    var bounds = List[UInt64]()
    bounds.append(times.bound)
    var estimates = List[Optional[UInt64]]()
    estimates.append(times.estimate)
    return tail(
        HostLoad(
            id=String(), leases=1, end_bounds=bounds^, est_ends=estimates^, provider_rank=0
        )
    )


def lease_ends(s: Scheduler, placed: List[PlacedOp]) -> List[LeaseEnd]:
    """The end of each lease held or placed this round, as farm milliseconds: its
    estimate cut to its bound, else its bound, and the margin from now for a lease
    at or past that end (`overdue_floor`); empty for a lease with neither. A lease
    placed this round starts now and is numbered `next_seq` plus its index in
    `placed`."""
    var out = List[LeaseEnd]()
    for i in range(len(s.held)):
        var operation = s.held.value_ref(i).operation
        var begun = s.held.value_ref(i).granted_at
        if s.held.value_ref(i).started_at:
            begun = s.held.value_ref(i).started_at.value()
        var times = end_times(s, operation, begun.as_millis(), lease_host_end(s, operation))
        out.append(LeaseEnd(lease=s.held.key_at(i), end=_end_of(times)))
    var now = s.now.as_millis()
    for i in range(len(placed)):
        var lease = LeaseId.new(s.term, _sat_add(s.next_seq, UInt64(i)))
        var times = end_times(s, placed[i].operation, now, host_end_ms(s, placed[i].placed.worker))
        out.append(LeaseEnd(lease=lease, end=_end_of(times)))
    return out^


def end_bounded(s: Scheduler, var mark: WholeMark) -> WholeMark:
    """`mark` with its deadline no later than the host end of its worker: the hold
    is given up by the time the worker is gone."""
    var end = host_end_ms(s, mark.worker)
    mark.deadline = FarmTime.from_millis(min(mark.deadline.as_millis(), end))
    return mark^
