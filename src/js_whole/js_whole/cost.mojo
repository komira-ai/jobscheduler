# =============================================================================
# cost.mojo: the drain cost order (design section 3) and the tail a reserved
# host drains to.
#
# The port of `js_whole::cost` (crates/js-whole/src/cost.rs). `drain_cost`
# orders hosts by the tail of their leases; `tail` is that end; `fits_in_tail`
# says whether backfilled work ends before it. Pure: the time is an argument.
#
# Differences from the Rust code: a Rust `usize` is a `UInt64`; an
# `Option<u64>` is an `Optional[UInt64]`; the sort of `drain_cost` is a written
# insertion sort, which is stable as Rust's `sort_by` is, on the key
# `(tail is unknown, wait_ms, leases, provider_rank, id)`.
# =============================================================================

# The default margin `fits_in_tail` keeps between backfilled work and the end
# of the tail: one minute. It is the default of the scheduler's backfill
# setting, whose margin an operator may set.
comptime DEFAULT_BACKFILL_MARGIN_MS: UInt64 = 60_000

# The bound of a lease with no max wall.
comptime _NO_BOUND: UInt64 = UInt64.MAX


@fieldwise_init
struct HostLoad(Copyable, Movable, Equatable):
    """What the scheduler's table shows on one host, as facts for
    `drain_cost`."""

    # The host id.
    var id: String
    # Leases on the host.
    var leases: UInt64
    # The end bound of each lease and each placed run: its start plus its max
    # wall time, as an absolute time on the scheduler's clock.
    var end_bounds: List[UInt64]
    # The estimated end of each lease and each placed run, in the same order
    # as `end_bounds` and on the same clock; an absent value, or an entry past
    # the end of this list, is a lease with no estimate. An empty list is the
    # case of no estimates at all.
    var est_ends: List[Optional[UInt64]]
    # The position of the host's machine provider in the order its platform
    # lists them, 0 first; one value for every host of one provider, and for
    # every host of none. It orders only hosts whose drain cost is otherwise
    # equal, before the host id.
    var provider_rank: UInt32

    def __eq__(self, other: Self) -> Bool:
        if (
            self.id != other.id
            or self.leases != other.leases
            or self.provider_rank != other.provider_rank
        ):
            return False
        if len(self.end_bounds) != len(other.end_bounds):
            return False
        for i in range(len(self.end_bounds)):
            if self.end_bounds[i] != other.end_bounds[i]:
                return False
        if len(self.est_ends) != len(other.est_ends):
            return False
        for i in range(len(self.est_ends)):
            if self.est_ends[i] != other.est_ends[i]:
                return False
        return True


@fieldwise_init
struct DrainCost(Copyable, Movable, Equatable):
    """A host with its drain cost, in the order a reservation should try it."""

    # The host id.
    var id: String
    # The latest end bound minus now, saturating at zero; zero for a host with
    # none.
    var wait_ms: UInt64
    # Leases on the host.
    var leases: UInt64
    # The host's tail as an absolute time (`tail`); absent when a lease on it
    # has no estimate and no max-wall bound.
    var tail_end: Optional[UInt64]
    # The position of the host's machine provider
    # (`HostLoad.provider_rank`).
    var provider_rank: UInt32

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.wait_ms == other.wait_ms
            and self.leases == other.leases
            and self.tail_end == other.tail_end
            and self.provider_rank == other.provider_rank
        )


def _lease_end(bound: UInt64, estimate: Optional[UInt64]) -> Optional[UInt64]:
    """The end of one lease: its estimate cut to its max-wall bound when it
    has one, else the bound, else unknown. `UInt64.MAX` is the bound of a
    lease with no max wall."""
    var unbounded = bound == _NO_BOUND
    if estimate:
        var est = estimate.value()
        if unbounded or est <= bound:
            return Optional[UInt64](est)
        return Optional[UInt64](bound)
    if unbounded:
        return Optional[UInt64]()
    return Optional[UInt64](bound)


def tail(load: HostLoad) -> Optional[UInt64]:
    """The tail of `load`: the latest end of its leases as an absolute time,
    each end being the lease's estimate cut to its max-wall bound
    (`HostLoad.est_ends`), or the bound when the lease has no estimate. A host
    with no lease has tail zero. Absent when some lease has neither an
    estimate nor a bound.

    A caller that reserves a host takes the tail once, when it sets the mark,
    and keeps that value: work admitted later cannot extend it."""
    var latest = UInt64(0)
    for i in range(len(load.end_bounds)):
        var estimate = Optional[UInt64]()
        if i < len(load.est_ends):
            estimate = load.est_ends[i]
        var end = _lease_end(load.end_bounds[i], estimate)
        if not end:
            return Optional[UInt64]()
        if end.value() > latest:
            latest = end.value()
    return Optional[UInt64](latest)


def _before(a: DrainCost, b: DrainCost) -> Bool:
    """Whether `a` sorts strictly before `b`: an unknown tail last, then the
    smaller wait, the fewer leases, the earlier provider, the lower id."""
    var a_unknown = not a.tail_end
    var b_unknown = not b.tail_end
    if a_unknown != b_unknown:
        return b_unknown
    if a.wait_ms != b.wait_ms:
        return a.wait_ms < b.wait_ms
    if a.leases != b.leases:
        return a.leases < b.leases
    if a.provider_rank != b.provider_rank:
        return a.provider_rank < b.provider_rank
    return a.id < b.id


def drain_cost(hosts: List[HostLoad], now: UInt64) -> List[DrainCost]:
    """The hosts ordered by drain cost, smallest first: the host's tail (see
    `tail`) minus `now`, then the fewest leases, then the lowest host id. A
    host with an unknown tail (a lease with neither an estimate nor a max-wall
    bound) ranks after every host with a known one; among those the order is
    the fewest leases, then the lowest host id. (A caller that knows the
    longest a lease may run counts such a lease as bound there before it calls
    this.) With no estimates given, a lease's end is its max-wall bound, so the
    order is that of the latest end bound.

    Hosts of different machine providers that cost the same to drain are told
    apart by the earlier provider (`HostLoad.provider_rank`) before the host
    id; the provider never outranks a smaller tail or fewer leases."""
    var out = List[DrainCost]()
    for i in range(len(hosts)):
        var tail_end = tail(hosts[i])
        var until = _NO_BOUND
        if tail_end:
            until = tail_end.value()
        var wait = UInt64(0)
        if until > now:
            wait = until - now
        var cost = DrainCost(
            id=hosts[i].id,
            wait_ms=wait,
            leases=hosts[i].leases,
            tail_end=tail_end,
            provider_rank=hosts[i].provider_rank,
        )
        # Insert after every entry that is not after it: a stable sort.
        var pos = len(out)
        while pos > 0 and _before(cost, out[pos - 1]):
            pos -= 1
        out.insert(pos, cost^)
    return out^


def fits_in_tail(
    now: UInt64,
    estimated_duration: Optional[UInt64],
    tail_end: Optional[UInt64],
    margin: UInt64,
) -> Bool:
    """Whether work estimated to take `estimated_duration` may start at `now`
    on a reserved host whose tail ends at `tail_end`: it must end, with
    `margin` to spare, no later than the tail. Work with no estimate never
    fits, and nothing fits a host whose tail is unknown, nor work whose end
    with the margin is past the end of time (the sum overflows): the check
    fails closed."""
    if not estimated_duration or not tail_end:
        return False
    var duration = estimated_duration.value()
    if now > UInt64.MAX - duration:
        return False
    var end = now + duration
    if end > UInt64.MAX - margin:
        return False
    return end + margin <= tail_end.value()
