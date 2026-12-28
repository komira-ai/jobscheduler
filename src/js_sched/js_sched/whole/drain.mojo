# =============================================================================
# drain.mojo: the drain state of the whole-node requests: the mark each
# queued whole-machine request has on the worker it holds while that worker
# drains, the workers barred to each request, why a request without a mark
# waits, and the whole holders a caller named.
#
# The port of the part of crates/js-sched/src/scheduler/whole.rs that reads
# no scheduler state: `WholeWait`, `WholeMark`, `Drain` and `Turn`, with their
# tests that need no scheduler. The scheduler's own methods of that file
# (the drain order, the round, the hold, the caps' counts) come with the
# scheduler, in a later step.
#
# A mark belongs to its request until the request is placed or is cancelled,
# whatever its deadline, and is never taken by another request's hold or
# mark. The whole-node state of each operation is kept in memory only: its
# mark (the worker, when it was made, its deadline and the end of the tail the
# worker was chosen on) and the workers barred to it, each with a `Bar`. The
# waits are only the last round's reading. A caller that keeps the rest
# outside the scheduler (a ledger, a store) puts it back after a restart.
#
# Differences from the Rust code:
# - The Rust enum `WholeWait` is a struct with a tag: `LastCapable` is a
#   static method, as is `Cap(blocked)`, and `blocked()` reads the cap.
# - `Drain`'s maps are `OrderedMap`s and its sets sorted lists (`ordered`).
#   `marks` and `waits`, which the Rust scheduler module reads directly, are
#   public fields. So is `holders`, which in Rust only the scheduler's methods
#   of whole.rs touch: those methods come with the scheduler, outside this
#   module. The bars are read through the methods, as in Rust.
# - `kept_off` answers a `KeptOff` for Rust's pair of sets, and `avoiding` a
#   new list for Rust's `Cow`.
# - A max wall time is `UInt64` nanoseconds (Rust `Duration`), its
#   milliseconds truncated.
# - `Drain`, `Turn` and their methods, visible to the Rust scheduler module
#   only, are public here: Mojo has no such privacy, and the scheduler of a
#   later step calls them.
# =============================================================================

from js_types.sched import FarmTime, OperationId, WorkerId
from js_whole import WholeNodeConfig
from js_whole.caps import Blocked

from ..ordered import OrderedMap, set_remove, set_union
from .bar import Bar, WorkerBars, set_bar

# The tags of `WholeWait`, in the Rust declaration order.
comptime _CAP: UInt8 = 0
comptime _LAST_CAPABLE: UInt8 = 1

# A millisecond, in nanoseconds.
comptime _NS_PER_MS: UInt64 = 1_000_000


struct WholeWait(Copyable, Movable, Equatable):
    """Why a whole-machine request that fits nowhere holds no worker."""

    var _tag: UInt8
    # The cap that stops a new mark: `Cap` only.
    var _blocked: Blocked

    def __init__(out self, *, _tag: UInt8, var _blocked: Blocked):
        self._tag = _tag
        self._blocked = _blocked^

    @staticmethod
    def Cap(var blocked: Blocked) -> Self:
        """A cap of the pool stops a new mark."""
        return Self(_tag=_CAP, _blocked=blocked^)

    @staticmethod
    def LastCapable() -> Self:
        """Every worker it could hold is the last one an older ordinary
        request could run on, and `allow_last_capable` is off."""
        return Self(_tag=_LAST_CAPABLE, _blocked=Blocked.Ceiling())

    def blocked(self) -> Optional[Blocked]:
        """The cap that stops a new mark: `Cap` only."""
        if self._tag == _CAP:
            return Optional[Blocked](self._blocked.copy())
        return Optional[Blocked]()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag == _LAST_CAPABLE or self._blocked == other._blocked

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct WholeMark(Copyable, Movable, Equatable):
    """The mark a queued whole-machine request has on the worker it holds
    while that worker drains."""

    # The held worker.
    var worker: WorkerId
    # When the mark was made.
    var made: FarmTime
    # When the worker is expected to be drained at the latest:
    # `drain_deadline_ms`, else the request's wall limit, after the mark was
    # made. Reaching it changes nothing: the mark is kept, and nothing running
    # on its worker is stopped.
    var deadline: FarmTime
    # The end of the worker's tail when the mark was made on it: when the
    # request is expected to start there (None: not known). Taken when the
    # mark is made or moves to another worker, and kept while the mark stays
    # on that worker; work after the request is placed there only as backfill
    # that ends by it, or by the tail now if that ends sooner. A mark made
    # with none admits no backfill until it moves.
    var tail_end: Optional[FarmTime]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.worker == other.worker
            and self.made == other.made
            and self.deadline == other.deadline
            and self.tail_end == other.tail_end
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Turn(Copyable, Movable):
    """What a request may do in one placement round, from `Drain.turn`."""

    # The mark the request had at the start of the round, if any.
    var kept: Optional[WholeMark]
    # The workers the request may not hold now, sorted.
    var barred: List[WorkerId]


@fieldwise_init
struct KeptOff(Copyable, Movable):
    """The workers a request is barred from, split as placement reads them
    (`Drain.kept_off`)."""

    # Those hard-barred, which it is never granted, sorted.
    var hard: List[WorkerId]
    # Those in a back-off, which it avoids as it avoids a `Fate`'s avoided
    # workers, sorted.
    var soft: List[WorkerId]


struct Drain(Copyable, Movable):
    """The drain state of the whole-node requests: marks and bars, kept in
    memory only, empty unless whole-node settings are on; and the whole
    holders the caller named, whether or not they are."""

    # The mark of each request that holds a worker, as of the last placement
    # round.
    var marks: OrderedMap[OperationId, WholeMark]
    # The operations named as holding their worker whole, sorted.
    var holders: List[OperationId]
    # The workers each request is barred from, and how.
    var _bars: OrderedMap[OperationId, WorkerBars]
    # Why each request without a mark waits, as of the last placement round.
    var waits: OrderedMap[OperationId, WholeWait]

    def __init__(out self):
        """No mark, holder, bar or wait."""
        self.marks = OrderedMap[OperationId, WholeMark]()
        self.holders = List[OperationId]()
        self._bars = OrderedMap[OperationId, WorkerBars]()
        self.waits = OrderedMap[OperationId, WholeWait]()

    def bars_at(self, operation: OperationId, now: FarmTime) -> WorkerBars:
        """The bars of `operation` that hold at `now`."""
        var out = WorkerBars()
        var bars = self._bars.get(operation)
        if not bars:
            return out^
        var all = bars.take()
        for i in range(len(all)):
            var bar = all.value_at(i)
            if bar.holds_at(now):
                out.insert(all.key_at(i), bar)
        return out^

    def barred_until(
        self, operation: OperationId, now: FarmTime
    ) -> OrderedMap[WorkerId, FarmTime]:
        """The workers `operation` is barred from at `now`, each with when its
        bar ends (exclusive; the end of time for a bar for life)."""
        var bars = self.bars_at(operation, now)
        var out = OrderedMap[WorkerId, FarmTime]()
        for i in range(len(bars)):
            out.insert(bars.key_at(i), bars.value_at(i).end())
        return out^

    def barred(self, operation: OperationId, now: FarmTime) -> List[WorkerId]:
        """The workers `operation` may not mark at `now`: every one barred to
        it, sorted."""
        return self.bars_at(operation, now).keys()

    def kept_off(self, operation: OperationId, now: FarmTime) -> KeptOff:
        """The workers `operation` is barred from at `now`, split as placement
        reads them: those hard-barred, which it is never granted, and those in
        a back-off, which it avoids."""
        var bars = self.bars_at(operation, now)
        var out = KeptOff(hard=List[WorkerId](), soft=List[WorkerId]())
        for i in range(len(bars)):
            if bars.value_at(i).is_hard():
                out.hard.append(bars.key_at(i))
            else:
                out.soft.append(bars.key_at(i))
        return out^

    def barred_operations(
        self, worker: WorkerId, now: FarmTime
    ) -> List[OperationId]:
        """The operations `worker` is barred to at `now`, sorted."""
        var out = List[OperationId]()
        for i in range(len(self._bars)):
            var bar = self._bars.value_at(i).get(worker)
            if bar and bar.value().holds_at(now):
                out.append(self._bars.key_at(i))
        return out^

    def bar(
        mut self,
        operation: OperationId,
        var worker: WorkerId,
        bar: Bar,
        now: FarmTime,
    ):
        """Bars `worker` to `operation` with `bar` at `now`; the worker keeps
        the stronger bar."""
        var bars = self._bars.remove(operation)
        var mine = WorkerBars()
        if bars:
            mine = bars.value().copy()
        set_bar(mine, worker^, bar, now)
        self._bars.insert(operation, mine^)

    @staticmethod
    def avoiding(
        avoid: List[WorkerId], barred: List[WorkerId]
    ) -> List[WorkerId]:
        """`avoid` with the workers `barred` added, both sorted."""
        return set_union(avoid, barred)

    def turn(mut self, operation: OperationId, now: FarmTime) -> Turn:
        """What `operation` may hold this round: the mark it had and the
        workers barred to it at `now`. Every round is its turn, however long
        it has been queued: the deprecated `drain_after` is not read, so
        nothing waits before it holds a worker. A hold is never given up
        either: a mark past its deadline is kept as any other is, so a drain
        never ends while the worker's work runs (whole-node.md section 4)."""
        return Turn(
            kept=self.marks.remove(operation),
            barred=self.barred(operation, now),
        )

    @staticmethod
    def mark(
        worker: WorkerId,
        tail: Optional[UInt64],
        var kept: Optional[WholeMark],
        now: FarmTime,
        cfg: WholeNodeConfig,
        max_wall_ns: Optional[UInt64],
    ) -> WholeMark:
        """The mark on `worker` at `now`: the one kept, when it is on the same
        worker, else a new one on `worker` whose deadline is
        `drain_deadline_ms`, or the request's wall limit `max_wall_ns` when
        none is set (`WholeNodeConfig.deadline_for_wall`), after now, whose
        tail end is `tail` (the end of the worker's tail now) and whose time
        of making is the kept mark's: a mark that moves, to a worker with a
        shorter tail or off one that can no longer hold its request, keeps its
        age."""
        var made = now
        if kept:
            made = kept.value().made
            if kept.value().worker == worker:
                return kept.take()
        var wall = UInt64.MAX
        if max_wall_ns:
            wall = max_wall_ns.value() // _NS_PER_MS
        var wait = cfg.deadline_for_wall(wall)
        var at = now.as_millis()
        var deadline = UInt64.MAX
        if wait <= UInt64.MAX - at:
            deadline = at + wait
        var tail_end = Optional[FarmTime]()
        if tail:
            tail_end = Optional[FarmTime](FarmTime.from_millis(tail.value()))
        return WholeMark(
            worker=worker.copy(),
            made=made,
            deadline=FarmTime.from_millis(deadline),
            tail_end=tail_end,
        )

    def restore(mut self, operation: OperationId, var bars: WorkerBars):
        """Puts back the bars of `operation`, replacing its own."""
        self._bars.insert(operation, bars^)

    def forget(mut self, operation: OperationId):
        """Forgets `operation`: its mark, its bars, its wait and its naming as
        a whole holder."""
        _ = self.marks.remove(operation)
        _ = self._bars.remove(operation)
        _ = self.waits.remove(operation)
        _ = set_remove(self.holders, operation)
