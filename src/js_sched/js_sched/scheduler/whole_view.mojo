# =============================================================================
# whole_view.mojo: one view of why a whole-machine request waits (`whole_state`)
# and of the numbers the caps use (`whole_summary`), for a caller that shows them
# (a status page, a metric) without reading the accessors one by one.
#
# The port of crates/js-sched/src/scheduler/whole_view.rs: `WholeState`,
# `WholeReason`, `WholeSummary`, `whole_state`, `whole_summary` and `state_of`.
#
# Both read what the placement rounds recorded, the marks, bars and waits
# (`whole_mark`, `whole_barred`, `whole_wait`), and count with the code the caps
# use, so neither can drift from what admission enforces. One thing is read at the
# scheduler's time now instead: which bars have not ended, so a bar that ended
# since the last round no longer shows as barring.
#
# Differences from the Rust code:
# - `WholeState` and `WholeReason` are structs with a tag. `WholeReason` orders by
#   variant, then by the cap, as the derived `Ord` does, and is the key of
#   `WholeSummary.waiting`, kept as a sorted list of `WaitingCount`.
# - Counts are `Int`; `Barred.workers` is an `OrderedMap`.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.view import queued
from js_sched.scheduler.whole_api import whole_mark, whole_wait
from js_sched.scheduler.whole_round import ceiling_of, whole_at_rest
from js_sched.state import OpState
from js_sched.unservable import Unservable
from js_sched.whole.drain import WholeWait
from js_types.sched import FarmTime, LeaseKind, OperationId, WorkerId
from js_whole.caps import Blocked

comptime _EARLY: UInt8 = 0
comptime _HOLDING: UInt8 = 1
comptime _BARRED: UInt8 = 2
comptime _STOPPED: UInt8 = 3
comptime _QUEUED: UInt8 = 4
comptime _UNSERVABLE: UInt8 = 5

# The tags of `WholeReason`, in the Rust declaration order.
comptime _R_EARLY: UInt8 = 0
comptime _R_HOLDING: UInt8 = 1
comptime _R_BARRED: UInt8 = 2
comptime _R_CAP: UInt8 = 3
comptime _R_LAST_CAPABLE: UInt8 = 4
comptime _R_QUEUED: UInt8 = 5
comptime _R_UNSERVABLE: UInt8 = 6


struct WholeReason(Copyable, Movable, Equatable, Comparable):
    """The kind of a `WholeState`, for counting."""

    var _tag: UInt8
    # The cap of `Cap`.
    var _blocked: Blocked

    def __init__(out self, *, _tag: UInt8, var _blocked: Blocked = Blocked.Ceiling()):
        self._tag = _tag
        self._blocked = _blocked^

    @staticmethod
    def Early() -> Self:
        """`WholeState.Early`, which is not shown any more: no count has it."""
        return Self(_tag=_R_EARLY)

    @staticmethod
    def Holding() -> Self:
        """`WholeState.Holding`."""
        return Self(_tag=_R_HOLDING)

    @staticmethod
    def Barred() -> Self:
        """`WholeState.Barred`."""
        return Self(_tag=_R_BARRED)

    @staticmethod
    def Cap(var blocked: Blocked) -> Self:
        """`WholeState.Stopped` by a cap."""
        return Self(_tag=_R_CAP, _blocked=blocked^)

    @staticmethod
    def LastCapable() -> Self:
        """`WholeState.Stopped` by the last-capable rule."""
        return Self(_tag=_R_LAST_CAPABLE)

    @staticmethod
    def Queued() -> Self:
        """`WholeState.Queued`."""
        return Self(_tag=_R_QUEUED)

    @staticmethod
    def Unservable() -> Self:
        """`WholeState.Unservable`."""
        return Self(_tag=_R_UNSERVABLE)

    def blocked(self) -> Blocked:
        """The cap of `Cap`."""
        return self._blocked.copy()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag != _R_CAP or self._blocked == other._blocked

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return self._tag < other._tag
        return self._tag == _R_CAP and self._blocked < other._blocked

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


struct WholeState(Copyable, Movable):
    """Why a queued whole-machine request is not yet granted a worker, with
    settings on (`whole_state`)."""

    var _tag: UInt8
    # When it could first have held a worker: `Early`.
    var may_hold_at: FarmTime
    # The held worker: `Holding`.
    var worker: Optional[WorkerId]
    # When the hold was made: `Holding`.
    var made: FarmTime
    # When the worker is expected to be drained at the latest
    # (`WholeMark.deadline`); reaching it does not end the hold: `Holding`.
    var deadline: FarmTime
    # Whether the worker still has leases, so it is draining; when it has none the
    # next round grants it: `Holding`.
    var draining: Bool
    # The end of the worker's tail when the mark was made (`WholeMark.tail_end`):
    # when the request is expected to start there: `Holding`.
    var tail_end: Optional[FarmTime]
    # The barred workers, each with when its bar ends (exclusive; the end of time,
    # `UInt64.MAX` milliseconds, for a bar for life): `Barred`.
    var workers: OrderedMap[WorkerId, FarmTime]
    # The cap or the last-capable rule that stopped a hold: `Stopped`.
    var wait: Optional[WholeWait]
    # Why no live worker can run it: the string `waiting` returns: `Unservable`.
    var reason: String
    # The same reason as a value (`unservable`): `Unservable`.
    var cause: Optional[Unservable]

    def __init__(out self, *, _tag: UInt8):
        self._tag = _tag
        self.may_hold_at = FarmTime.default()
        self.worker = Optional[WorkerId]()
        self.made = FarmTime.default()
        self.deadline = FarmTime.default()
        self.draining = False
        self.tail_end = Optional[FarmTime]()
        self.workers = OrderedMap[WorkerId, FarmTime]()
        self.wait = Optional[WholeWait]()
        self.reason = String()
        self.cause = Optional[Unservable]()

    @staticmethod
    def Early(may_hold_at: FarmTime) -> Self:
        """Not shown any more: it named a request that had not yet waited out
        `drain_after`, and that wait is removed, so every request may hold a worker
        from the first round. `whole_state` never returns it."""
        var out = Self(_tag=_EARLY)
        out.may_hold_at = may_hold_at
        return out^

    @staticmethod
    def Holding(
        var worker: WorkerId,
        made: FarmTime,
        deadline: FarmTime,
        draining: Bool,
        tail_end: Optional[FarmTime],
    ) -> Self:
        """It holds a worker: no request after it in queue order is placed there,
        and the worker is granted to it when it has no lease."""
        var out = Self(_tag=_HOLDING)
        out.worker = Optional[WorkerId](worker^)
        out.made = made
        out.deadline = deadline
        out.draining = draining
        out.tail_end = tail_end
        return out^

    @staticmethod
    def Barred(var workers: OrderedMap[WorkerId, FarmTime]) -> Self:
        """It holds no worker and some are barred to it (`whole_barred`): those
        barred with `bar_whole` or put back, until their bar ends; no other worker
        could be held."""
        var out = Self(_tag=_BARRED)
        out.workers = workers^
        return out^

    @staticmethod
    def Stopped(var wait: WholeWait) -> Self:
        """A cap, or the last-capable rule, stopped a hold (`whole_wait`)."""
        var out = Self(_tag=_STOPPED)
        out.wait = Optional[WholeWait](wait^)
        return out^

    @staticmethod
    def Queued() -> Self:
        """It holds nothing, and no cap, bar or unservable reason is recorded.
        Either every worker it could hold is held by a request ahead of it, or no
        placement round has run since it was queued (or since its bar ended). A
        status page may label it "Waiting"."""
        return Self(_tag=_QUEUED)

    @staticmethod
    def Unservable(var reason: String, var cause: Unservable) -> Self:
        """No live worker could ever hold it: the first round that finds no worker
        records it. `reason` is shown verbatim; its wording is not an interface."""
        var out = Self(_tag=_UNSERVABLE)
        out.reason = reason^
        out.cause = Optional[Unservable](cause^)
        return out^

    def is_early(self) -> Bool:
        """Whether this is `Early`."""
        return self._tag == _EARLY

    def is_holding(self) -> Bool:
        """Whether this is `Holding`."""
        return self._tag == _HOLDING

    def is_barred(self) -> Bool:
        """Whether this is `Barred`."""
        return self._tag == _BARRED

    def is_stopped(self) -> Bool:
        """Whether this is `Stopped`."""
        return self._tag == _STOPPED

    def is_queued(self) -> Bool:
        """Whether this is `Queued`."""
        return self._tag == _QUEUED

    def is_unservable(self) -> Bool:
        """Whether this is `Unservable`."""
        return self._tag == _UNSERVABLE

    def reason_of(self) -> WholeReason:
        """The kind of this state."""
        if self._tag == _EARLY:
            return WholeReason.Early()
        if self._tag == _HOLDING:
            return WholeReason.Holding()
        if self._tag == _BARRED:
            return WholeReason.Barred()
        if self._tag == _STOPPED:
            var blocked = self.wait.value().blocked()
            if blocked:
                return WholeReason.Cap(blocked.value().copy())
            return WholeReason.LastCapable()
        if self._tag == _QUEUED:
            return WholeReason.Queued()
        return WholeReason.Unservable()


struct WaitingCount(Copyable, Movable):
    """How many queued whole-machine requests wait for one reason."""

    var reason: WholeReason
    var count: Int

    def __init__(out self, var reason: WholeReason, count: Int):
        """A count."""
        self.reason = reason^
        self.count = count


struct WholeSummary(Copyable, Movable):
    """What the caps of whole-node settings count and allow now
    (`whole_summary`)."""

    # Workers held by a whole-machine lease.
    var held: Int
    # Workers held by a queued request's mark.
    var marks: Int
    # Workers whole: `held` plus `marks`, what `max_whole_node` and the ceiling
    # bound.
    var whole: Int
    # The marks on a worker that still has leases: what `max_draining` bounds.
    var draining: Int
    # The most workers that may be whole: `max_whole_node`, or the capable hosts
    # less `keep_for_ordinary` if that is fewer (always the latter when
    # `max_whole_node` is not set). It falls when workers leave the pool; held
    # leases stay above it until they end, so `whole` can exceed it for a time.
    var ceiling: Int
    # `max_whole_node` as set; empty when the settings set none.
    var max_whole_node: Optional[Int]
    # The workers that serve whole-machine leases, less those leaving the pool
    # (draining) or quarantined; a silent one still counts.
    var capable_hosts: Int
    # `keep_for_ordinary` as set.
    var keep_for_ordinary: Int
    # `max_draining` as set.
    var max_draining: Int
    # The queued whole-machine requests by their reason, those with one at least,
    # in reason order.
    var waiting: List[WaitingCount]

    def __init__(
        out self,
        held: Int,
        marks: Int,
        whole: Int,
        draining: Int,
        ceiling: Int,
        max_whole_node: Optional[Int],
        capable_hosts: Int,
        keep_for_ordinary: Int,
        max_draining: Int,
        var waiting: List[WaitingCount],
    ):
        """A summary with every field given."""
        self.held = held
        self.marks = marks
        self.whole = whole
        self.draining = draining
        self.ceiling = ceiling
        self.max_whole_node = max_whole_node
        self.capable_hosts = capable_hosts
        self.keep_for_ordinary = keep_for_ordinary
        self.max_draining = max_draining
        self.waiting = waiting^


def whole_state(s: Scheduler, operation: OperationId) -> Optional[WholeState]:
    """Why queued whole-machine `operation` is not yet granted a worker, with
    whole-node settings on (`with_whole_node`); empty without them, or if
    `operation` is not a queued whole-machine request (unknown, cancelled, placed
    or finished). The marks and waits are as of the last placement round; which
    bars have not ended is read at the scheduler's time now. It is never
    `WholeState.Early`: nothing waits before it holds."""
    if not s.whole_node:
        return Optional[WholeState]()
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[WholeState]()
    ref op = s.ops.value_ref(at)
    if op.request.kind != LeaseKind.WholeMachine or not (op.state == OpState.Queued()):
        return Optional[WholeState]()
    return Optional[WholeState](state_of(s, operation))


def whole_summary(s: Scheduler) -> Optional[WholeSummary]:
    """The caps' numbers now and how many queued whole-machine requests wait for
    each reason, with whole-node settings on; empty without them. The counts are
    those admission reads."""
    if not s.whole_node:
        return Optional[WholeSummary]()
    var cfg = s.whole_node.value().copy()
    var rest = whole_at_rest(s, cfg)
    var waiting = List[WaitingCount]()
    for operation in queued(s):
        if s.ops.value_ref(s.ops.index_of(operation)).request.kind != LeaseKind.WholeMachine:
            continue
        var reason = state_of(s, operation).reason_of()
        var placed = False
        for i in range(len(waiting)):
            if waiting[i].reason == reason:
                waiting[i].count += 1
                placed = True
                break
        if not placed:
            var at = 0
            while at < len(waiting) and waiting[at].reason < reason:
                at += 1
            waiting.insert(at, WaitingCount(reason^, 1))
    var max_whole_node = Optional[Int]()
    if rest.limits.max_whole_node:
        max_whole_node = Optional[Int](Int(rest.limits.max_whole_node.value()))
    return Optional[WholeSummary](
        WholeSummary(
            held=rest.held,
            marks=Int(rest.counts.whole) - rest.held,
            whole=Int(rest.counts.whole),
            draining=Int(rest.counts.reserved),
            ceiling=ceiling_of(rest.limits),
            max_whole_node=max_whole_node,
            capable_hosts=Int(rest.limits.capable_hosts),
            keep_for_ordinary=Int(rest.limits.keep_for_ordinary),
            max_draining=Int(rest.limits.max_draining),
            waiting=waiting^,
        )
    )


def state_of(s: Scheduler, operation: OperationId) -> WholeState:
    """The state of queued whole-machine `operation`, in the order the placement
    round decides it."""
    ref op = s.ops.value_ref(s.ops.index_of(operation))
    if op.unservable:
        return WholeState.Unservable(
            op.unservable.value().text, op.unservable.value().reason.copy()
        )
    var mark = whole_mark(s, operation)
    if mark:
        var at = s.workers.index_of(mark.value().worker)
        return WholeState.Holding(
            mark.value().worker.copy(),
            mark.value().made,
            mark.value().deadline,
            at >= 0 and s.workers.value_ref(at).leases > 0,
            mark.value().tail_end,
        )
    var wait = whole_wait(s, operation)
    if wait:
        return WholeState.Stopped(wait.take())
    var workers = s.drain.barred_until(operation, s.now)
    if workers.is_empty():
        return WholeState.Queued()
    return WholeState.Barred(workers^)
