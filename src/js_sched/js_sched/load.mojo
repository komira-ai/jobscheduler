# =============================================================================
# load.mojo: the slot constants of the load score, `Charge`, a charge or a load
# at one slot, the previous ranking (`Load`, `least_loaded`) and `Choice`, how
# the score came to its worker.
#
# The part of crates/js-sched/src/load.rs that admission reads, and that the
# score builds on: the horizon and its slots, the bounds of the score's
# settings that `LoadConfig` keeps its values within, `Charge`, the previous
# ranking kept for a lease that bypasses scoring, and `Choice`. The score itself
# (`ScoreConfig`, `ScoreKey`, the fit and its tie-breaks) is in `score`, and
# the scorer (`Scorer`, `SlotLoad`) in `scorer`; `Choice` is here so that
# admission can count a choice without importing the score, which reads
# `LoadConfig`.
#
# Departures from Rust, of form only: Rust's `Choice<'a>` borrows its worker;
# here it holds a copy. `least_loaded` takes `LoadedWorker`s where Rust takes
# `(&WorkerId, Load)` pairs. `Share`, private in Rust, is `_Share`.
# =============================================================================

from js_types.sched import Resources, WorkerId

# `H`: the minutes ahead the score looks, as the predicate does.
comptime HORIZON: Int = 30

# The slots the predicate charges: minutes `0..=HORIZON`, then the `H+` slot.
comptime SLOTS: Int = HORIZON + 2

# The index of the `H+` slot: every lease charged its remaining maximum from
# `HORIZON` on.
comptime H_PLUS: Int = HORIZON + 1

# The largest `--placement-score-balance`.
comptime MAX_BALANCE: UInt32 = 4

# The largest `--placement-pack-limit`, in thousandths of a worker's capacity:
# 1.0x.
comptime MAX_PACK_LIMIT_PERMILLE: UInt32 = 1000

# The default `--placement-pack-limit`, in thousandths of a worker's capacity:
# 0.5x.
comptime DEFAULT_PACK_LIMIT_PERMILLE: UInt32 = 500


@fieldwise_init
struct Charge(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A charge or a load at one slot: CPU in millicores, memory in bytes."""

    # Millicores.
    var cpu_millis: UInt64
    # Bytes.
    var memory_bytes: UInt64

    @staticmethod
    def default() -> Self:
        """No CPU and no memory."""
        return Self(cpu_millis=0, memory_bytes=0)

    def __eq__(self, other: Self) -> Bool:
        return self.cpu_millis == other.cpu_millis and self.memory_bytes == other.memory_bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct _Share(ImplicitlyCopyable, Copyable, Movable):
    """`booked / capacity`, compared exactly: placement is replayed by the
    simulator and must give the same choice every time, which a float need
    not."""

    var booked: UInt64
    # Above 0.
    var capacity: UInt64

    @staticmethod
    def of(booked: UInt64, capacity: UInt64) -> Self:
        """A resource the worker has none of is one it cannot be short of: its
        share is 0 whatever is booked, and nothing divides by zero."""
        if capacity == 0:
            return Self(booked=0, capacity=1)
        return Self(booked=booked, capacity=capacity)

    def cmp(self, other: Self) -> Int:
        """-1, 0 or 1 as `self` is below, equal to or above `other`.

        `a / b` against `c / d`, with `b` and `d` above 0, is `a * d` against
        `c * b`; a product of two `UInt64`s fits a `UInt128`."""
        var left = UInt128(self.booked) * UInt128(other.capacity)
        var right = UInt128(other.booked) * UInt128(self.capacity)
        if left < right:
            return -1
        if left > right:
            return 1
        return 0

    def max(self, other: Self) -> Self:
        """The larger of the two shares; `other` when they are equal, as Rust's
        `Ord::max` returns its argument on a tie."""
        if self.cmp(other) > 0:
            return self
        return other


@fieldwise_init
struct Load(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable):
    """A worker's load; the smaller is the less loaded. This is the previous
    ranking: placement by load chooses by the score (`Scorer`) and keeps this
    only for a lease that bypasses scoring (`least_loaded`).

    The load is the largest of its CPU share, its memory share and its lease
    share (its leases of its lease cap, if it reports one) of what is booked,
    then how many leases it holds. Under admission by load the figures are what
    the load predicate charges the worker before a new lease (measured plus
    predicted cost) instead of what is booked, as exact fractions all the
    same.

    Both shares count because the node's limits differ in what happens at the
    end: a node out of cores runs its actions slowly, a node out of memory kills
    them. A share is not capped at 1: admission books no memory, so a worker can
    hold leases whose memory is more than it has, and the worker with more of it
    booked is still the one to avoid. (A cap would make every such worker a
    tie, exactly when the farm is busy.)"""

    var _share: _Share
    var _leases: Int

    @staticmethod
    def new(booked: Resources, capacity: Resources, leases: Int) -> Self:
        """The load of a worker of `capacity` that has `booked` booked in
        `leases` leases."""
        var cpu = _Share.of(booked.cpu_millis, capacity.cpu_millis)
        var memory = _Share.of(booked.memory_bytes, capacity.memory_bytes)
        # A node with no lease cap (or a cap of 0) has no lease share to be
        # short of.
        var cap = UInt64(0)
        if capacity.leases:
            cap = capacity.leases.value()
        var lease_cap = _Share.of(UInt64(leases), cap)
        return Self(_share=cpu.max(memory).max(lease_cap), _leases=leases)

    def _cmp(self, other: Self) -> Int:
        """-1, 0 or 1: the share first, then the lease count."""
        var c = self._share.cmp(other._share)
        if c != 0:
            return c
        if self._leases < other._leases:
            return -1
        if self._leases > other._leases:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0


@fieldwise_init
struct LoadedWorker(Copyable, Movable):
    """A worker the predicate admitted, with its load by the previous ranking."""

    var worker: WorkerId
    var load: Load


def least_loaded(admitted: List[LoadedWorker]) -> Optional[WorkerId]:
    """The least loaded of `admitted` by the previous ranking, the first of
    equals; empty for none. Kept for a lease that bypasses scoring."""
    if len(admitted) == 0:
        return Optional[WorkerId]()
    var best = 0
    for i in range(1, len(admitted)):
        if admitted[i].load < admitted[best].load:
            best = i
    return Optional[WorkerId](admitted[best].worker.copy())


@fieldwise_init
struct Choice(Copyable, Movable, Equatable):
    """How `Scorer.choose_among` came to its worker."""

    # The worker chosen.
    var worker: WorkerId
    # Whether it was scored: false for the only candidate.
    var scored: Bool
    # Key 1: the chosen worker is predicted above 100% of its capacity (plus
    # the tolerance) at some slot: no candidate fitted inside it.
    var slack_used: Bool
    # Key 3: the chosen worker is distrusted.
    var distrusted: Bool
    # Key 4: the chosen worker is concentrated.
    var concentrated: Bool
    # The best two candidates were equal in keys 1 to 5 and the pack limit,
    # and a tie-break decided.
    var tie_break: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.worker == other.worker
            and self.scored == other.scored
            and self.slack_used == other.slack_used
            and self.distrusted == other.distrusted
            and self.concentrated == other.concentrated
            and self.tie_break == other.tie_break
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
