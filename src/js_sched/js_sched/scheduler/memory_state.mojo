# =============================================================================
# memory_state.mojo: the memory state of a scheduler: its floors with the
# order they were raised in, each held operation's memory runs, and each
# node's busy-node kills.
#
# The port of the part of crates/js-sched/src/scheduler/memory.rs that reads no
# scheduler: `MEMORY_FLOORS`, `MemoryState` (with `new`, `runs`,
# `runs_by_operation`, `restore`, `forget` and its equality), `OpKills`,
# `Floors` (`new`, `get`, `stamped`, `raise`, `lower`, `evict`, `restore` and
# its equality), `Floor`, `KeyFloor` and `FloorChange`. The `impl Scheduler`
# of memory.rs (the setters, `take_floor_change`, the key floors' reads and
# raises, `rerun_after_memory_kill`, `memory_cap`) is not here: it comes with
# the scheduler and reads these fields.
#
# `Floors` keeps, for each key, its floor and the stamp it was raised under, and
# the keys by stamp, so that the one raised longest ago is forgotten first once
# there are more than `bound`. The keys it forgot are listed in `evicted` until
# the caller takes them; that list is bookkeeping for the state store's write
# and takes no part in equality, nor does `order`, which is `asks` read the
# other way round.
#
# Differences from the Rust code:
# - Rust keeps its fields private to the module and gives `Scheduler`'s methods
#   `pub(super)` access; Mojo has no such scope, so the fields and methods are
#   plain and documented, and the scheduler reads them directly.
# - `Floors.raise` is `Floors.raise_to` (`raise` is a keyword).
# - `Floors.restore` takes a `List[FloorRow[K]]` for the iterator of
#   `(key, ask, stamp)`; `Floors.take_evicted` is `mem::take` of `evicted`.
# - `MemoryState.new(bound)` and `Default` are `MemoryState(bound)` and
#   `MemoryState()` (the bound defaults to `MEMORY_FLOORS`); `bound` is an
#   `Int`. `runs` answers a copy of the list, `runs_by_operation` an
#   `OrderedMap`.
# - The maps are `OrderedMap`s, equal when they hold the same keys with equal
#   values (`map_eq`). `OpKills` is a struct with `runs` alone, built empty
#   by `OpKills()`, as `or_default` does.
# - `Floors.evict` takes the oldest key with `Optional.take`, which aborts on
#   an empty `order` where Rust's `expect` panics: every floor is in `order`.
# - The next stamp is a `UInt64` that wraps past its maximum, where Rust's
#   `+= 1` would panic in a debug build; `restore` saturates as Rust does.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_types.sched import MemoryRun, OperationId, WorkKey, WorkerId

# The most memory floors a scheduler keeps; the default of a new scheduler.
comptime MEMORY_FLOORS: Int = 65_536


def map_eq[
    K: Comparable & Copyable & Movable & Deinitable,
    V: Equatable & Copyable & Movable & Deinitable,
](a: OrderedMap[K, V], b: OrderedMap[K, V]) -> Bool:
    """Whether two maps hold the same keys, each with an equal value."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a.key_at(i) != b.key_at(i):
            return False
        if a.value_ref(i) != b.value_ref(i):
            return False
    return True


struct OpKills(Copyable, Movable, Equatable):
    """One operation's memory kills."""

    # Its runs killed for memory, oldest first.
    var runs: List[MemoryRun]

    def __init__(out self):
        """No kills."""
        self.runs = List[MemoryRun]()

    def __init__(out self, *, var runs: List[MemoryRun]):
        """The kills `runs`."""
        self.runs = runs^

    def __eq__(self, other: Self) -> Bool:
        return self.runs == other.runs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Stamped(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A floor's ask and the stamp of its latest raise."""

    # The least memory a request books, in bytes.
    var ask: UInt64
    # When it was raised, among the floors of one `Floors`.
    var stamp: UInt64

    def __init__(out self, ask: UInt64, stamp: UInt64):
        """The ask `ask` raised under `stamp`."""
        self.ask = ask
        self.stamp = stamp

    def __eq__(self, other: Self) -> Bool:
        return self.ask == other.ask and self.stamp == other.stamp

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct FloorRow[K: Comparable & Copyable & Movable & Deinitable](
    Copyable, Movable
):
    """One row to take back into `Floors.restore`: a key, its ask and its
    stamp."""

    # The key.
    var key: Self.K
    # The least memory it books, in bytes.
    var ask: UInt64
    # When it was raised, among the floors.
    var stamp: UInt64

    def __init__(out self, var key: Self.K, ask: UInt64, stamp: UInt64):
        """The row of `key`, `ask` and `stamp`."""
        self.key = key^
        self.ask = ask
        self.stamp = stamp


struct Floors[K: Comparable & Copyable & Movable & Deinitable](
    Copyable, Movable, Equatable
):
    """The memory floors by key, each with the order it was raised in, and the
    keys in that order, so the oldest is forgotten first once there are too
    many.

    `evicted` holds the keys forgotten since the caller last took them
    (`take_evicted`), for the state store to forget too. It is bookkeeping for
    that write and takes no part in equality."""

    # Each key's floor and the stamp it was raised under.
    var asks: OrderedMap[Self.K, Stamped]
    # Each stamp's key.
    var order: OrderedMap[UInt64, Self.K]
    # The stamp the next raise takes.
    var next: UInt64
    # The most floors kept.
    var bound: Int
    # The keys forgotten since the caller last took them.
    var evicted: List[Self.K]

    def __init__(out self, bound: Int):
        """No floors, keeping at most `bound`."""
        self.asks = OrderedMap[Self.K, Stamped]()
        self.order = OrderedMap[UInt64, Self.K]()
        self.next = 0
        self.bound = bound
        self.evicted = List[Self.K]()

    def get(self, key: Self.K) -> Optional[UInt64]:
        """`key`'s floor, if it has one."""
        var at = self.asks.index_of(key)
        if at < 0:
            return Optional[UInt64]()
        return Optional[UInt64](self.asks.value_ref(at).ask)

    def stamped(self, key: Self.K) -> Optional[Stamped]:
        """`key`'s floor with the stamp it was raised under."""
        return self.asks.get(key)

    def raise_to(mut self, key: Self.K, ask: UInt64):
        """Raises `key`'s floor to `ask` (it never falls), and makes it the
        newest."""
        var stamp = self.next
        self.next += 1
        var before: UInt64 = 0
        var old = self.asks.remove(key)
        if old:
            before = old.value().ask
            _ = self.order.remove(old.value().stamp)
        var kept = ask
        if before > ask:
            kept = before
        self.asks.insert(key.copy(), Stamped(kept, stamp))
        self.order.insert(stamp, key.copy())
        self.evict()

    def lower(mut self, key: Self.K, ask: UInt64) -> Optional[UInt64]:
        """Lowers `key`'s floor to `ask` (0 forgets it), keeping its place in
        the order; never raises. The stamp it keeps, if the floor changed."""
        var at = self.asks.index_of(key)
        if at < 0:
            return Optional[UInt64]()
        var before = self.asks.value_ref(at).copy()
        if ask >= before.ask:
            return Optional[UInt64]()
        var stamp = before.stamp
        if ask == 0:
            _ = self.asks.remove_at(at)
            _ = self.order.remove(stamp)
        else:
            self.asks.value_mut(at).ask = ask
        return Optional[UInt64](stamp)

    def evict(mut self):
        """Forgets the floors raised longest ago until no more than the bound
        remain."""
        while len(self.asks) > self.bound:
            var first = self.order.pop_first()
            var oldest = first.take()
            _ = self.asks.remove(oldest.value)
            self.evicted.append(oldest.value.copy())

    def restore(mut self, var rows: List[FloorRow[Self.K]]):
        """Takes up `rows` (this holds none so far, with stamps no two alike)
        in the order their stamps give, and raises later floors past the
        largest stamp."""
        for row in rows:
            self.asks.insert(row.key.copy(), Stamped(row.ask, row.stamp))
            self.order.insert(row.stamp, row.key.copy())
            var after = UInt64.MAX
            if row.stamp < UInt64.MAX:
                after = row.stamp + 1
            if after > self.next:
                self.next = after
        self.evict()

    def take_evicted(mut self) -> List[Self.K]:
        """The keys forgotten since the last call, which it forgets."""
        var out = self.evicted.copy()
        self.evicted.clear()
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            map_eq(self.asks, other.asks)
            and self.next == other.next
            and self.bound == other.bound
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct MemoryState(Copyable, Movable, Equatable):
    """The memory state of one scheduler: its floors, with the order they were
    raised in, each operation's memory kills while the scheduler holds the
    operation, and each node's busy-node kills. Equal for two schedulers given
    the same inputs; any kill, or a different order of raises (which decides
    the next floor forgotten), makes it differ."""

    # The floors by work key.
    var floors: Floors[WorkKey]
    # The floors by size key, with the order they were raised in.
    var key_floors: Floors[UInt64]
    # The operations with a memory kill, while the scheduler holds them.
    var ops: OrderedMap[OperationId, OpKills]
    # How many leases each node has killed under memory pressure, for every
    # node that has.
    var pressure: OrderedMap[WorkerId, UInt64]

    def __init__(out self, bound: Int = MEMORY_FLOORS):
        """No kills yet, keeping at most `bound` floors."""
        self.floors = Floors[WorkKey](bound)
        self.key_floors = Floors[UInt64](bound)
        self.ops = OrderedMap[OperationId, OpKills]()
        self.pressure = OrderedMap[WorkerId, UInt64]()

    def runs(self, operation: OperationId) -> List[MemoryRun]:
        """The runs of `operation` killed for memory, oldest first."""
        var at = self.ops.index_of(operation)
        if at < 0:
            return List[MemoryRun]()
        return self.ops.value_ref(at).runs.copy()

    def runs_by_operation(self) -> OrderedMap[OperationId, List[MemoryRun]]:
        """Every held operation's memory runs, oldest first: what a successor
        that took the operations over must hold too."""
        var out = OrderedMap[OperationId, List[MemoryRun]]()
        for i in range(len(self.ops)):
            out.insert(self.ops.key_at(i), self.ops.value_ref(i).runs.copy())
        return out^

    def restore(mut self, operation: OperationId, var runs: List[MemoryRun]):
        """Takes up the kills `operation` had before, in a scheduler that
        holds it now."""
        if len(runs) > 0:
            self.ops.insert(operation, OpKills(runs=runs^))

    def forget(mut self, operation: OperationId):
        """Forgets the kills of `operation`, which the scheduler has dropped.
        """
        _ = self.ops.remove(operation)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.floors == other.floors
            and self.key_floors == other.key_floors
            and map_eq(self.ops, other.ops)
            and map_eq(self.pressure, other.pressure)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Floor(Copyable, Movable, Equatable):
    """One memory floor as the state store keeps it."""

    # The work it floors.
    var key: WorkKey
    # The least memory a submission of `key` books, in bytes.
    var ask: UInt64
    # When it was raised, among the floors: a larger stamp is a later raise.
    # Equal for no two floors.
    var stamp: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.key == other.key
            and self.ask == other.ask
            and self.stamp == other.stamp
        )


@fieldwise_init
struct KeyFloor(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """One key floor as the state store keeps it: the floor an operation with
    size key `key` books at least."""

    # The size key.
    var key: UInt64
    # The least memory a request of `key` books, in bytes.
    var ask: UInt64
    # When it was raised, among the key floors: a larger stamp is a later
    # raise. Equal for no two key floors.
    var stamp: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.key == other.key
            and self.ask == other.ask
            and self.stamp == other.stamp
        )


struct FloorChange(Copyable, Movable, Equatable):
    """What a memory kill changed in the scheduler's floors, to write down
    with the requeue that follows it."""

    # The floor the kill raised, as it stands now; None when the kill raised
    # none (or a later raise has already forgotten it).
    var raised: Optional[Floor]
    # The keys forgotten since the last change was taken, to forget in the
    # store too.
    var evicted: List[WorkKey]
    # The key floor of the operation's `size_key`, as it stands now; None when
    # the operation has none.
    var key_raised: Optional[KeyFloor]
    # The size keys forgotten since the last change was taken, to forget in the
    # store too.
    var key_evicted: List[UInt64]

    def __init__(out self):
        """No change."""
        self.raised = Optional[Floor]()
        self.evicted = List[WorkKey]()
        self.key_raised = Optional[KeyFloor]()
        self.key_evicted = List[UInt64]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.raised == other.raised
            and self.evicted == other.evicted
            and self.key_raised == other.key_raised
            and self.key_evicted == other.key_evicted
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
