# =============================================================================
# snapshot.mojo: a copy of what the scheduler holds and queues, for a caller that
# lists the leases and the queue: plain values, taken in one call, so the caller
# releases the scheduler's lock before it renders anything.
#
# The port of crates/js-sched/src/scheduler/snapshot.rs: `MAX_AVOIDED`,
# `LeasePhase`, `LeaseView`, `QueueGroup`, `WaitingGroup`, `Avoided`, `QueueView`,
# `Snapshot`, `platform_label`, `snapshot`, `lease_snapshot` and `queue_snapshot`.
#
# Ages are as of the scheduler's newest input (`Snapshot.now`), which is at most a
# tick old, so they never run ahead of what the scheduler has seen. The copy is
# bounded: the leases are as many as the farm holds (never more than its capacity
# allows), the queue is summarised per platform and QoS, and the lists of examples
# and avoided workers are capped (`MAX_AVOIDED`).
#
# Differences from the Rust code:
# - A `Duration` is `UInt64` nanoseconds. `LeasePhase` is a unit-enum struct with
#   `comptime` members; `lease_snapshot` takes `Optional[WorkerId]` for the node.
# - The derived equality of every record is written by hand.
# - The `BTreeMap`s of `queue_snapshot` (groups by platform, then QoS most urgent
#   first; waiting groups by reason text) are sorted lists built by insertion.
# =============================================================================

from js_caps import Request as Needs
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.view import queued
from js_sched.state import OpState
from js_sched.unservable import Unservable
from js_types.sched import FarmTime, LeaseId, OperationId, Qos, WorkKey, WorkerId

# The most operations `QueueView.avoided` lists; `QueueView.avoided_total` is the
# count before the cap.
comptime MAX_AVOIDED: Int = 100


struct LeasePhase(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What a lease is doing."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # The grant is proposed to the control log and not committed: no `Start` was
    # sent.
    comptime Proposed = LeasePhase(_v=0)
    # The grant is committed and its `Start` sent; the worker has not said it
    # started.
    comptime Granted = LeasePhase(_v=1)
    # The worker reported it started.
    comptime Running = LeasePhase(_v=2)

    def name(self) -> StaticString:
        """The name the operator API shows."""
        if self._v == 0:
            return "proposed"
        if self._v == 1:
            return "granted"
        return "running"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct LeaseView(Copyable, Movable, Equatable):
    """One lease the scheduler holds."""

    # The lease id.
    var lease: LeaseId
    # The operation it runs.
    var operation: OperationId
    # The work key of the operation.
    var key: WorkKey
    # The worker that holds it.
    var node: WorkerId
    # The platform the action asked for (`platform_label`).
    var platform: String
    # The operation's QoS level.
    var qos: Qos
    # What it is doing.
    var phase: LeasePhase
    # When it was granted.
    var granted_at: FarmTime
    # When the worker reported it started; empty until it did.
    var started_at: Optional[FarmTime]
    # How long ago it was granted, in nanoseconds.
    var age: UInt64
    # How long ago its current phase began: the grant until it started, then the
    # start, in nanoseconds.
    var phase_age: UInt64

    def __init__(
        out self,
        lease: LeaseId,
        operation: OperationId,
        var key: WorkKey,
        var node: WorkerId,
        var platform: String,
        var qos: Qos,
        phase: LeasePhase,
        granted_at: FarmTime,
        started_at: Optional[FarmTime],
        age: UInt64,
        phase_age: UInt64,
    ):
        """A lease view with every field given."""
        self.lease = lease
        self.operation = operation
        self.key = key^
        self.node = node^
        self.platform = platform^
        self.qos = qos^
        self.phase = phase
        self.granted_at = granted_at
        self.started_at = started_at
        self.age = age
        self.phase_age = phase_age

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.operation == other.operation
            and self.key == other.key
            and self.node == other.node
            and self.platform == other.platform
            and self.qos == other.qos
            and self.phase == other.phase
            and self.granted_at == other.granted_at
            and self.started_at == other.started_at
            and self.age == other.age
            and self.phase_age == other.phase_age
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct QueueGroup(Copyable, Movable, Equatable):
    """The queued operations at one platform and QoS level."""

    # The platform they asked for (`platform_label`).
    var platform: String
    # Their QoS level.
    var qos: Qos
    # How many wait.
    var depth: Int
    # How long the longest has waited in the queue, in nanoseconds.
    var oldest_age: UInt64

    def __init__(out self, var platform: String, var qos: Qos, depth: Int, oldest_age: UInt64):
        """A group with every field given."""
        self.platform = platform^
        self.qos = qos^
        self.depth = depth
        self.oldest_age = oldest_age

    def __eq__(self, other: Self) -> Bool:
        return (
            self.platform == other.platform
            and self.qos == other.qos
            and self.depth == other.depth
            and self.oldest_age == other.oldest_age
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct WaitingGroup(Copyable, Movable, Equatable):
    """Queued operations that no live worker can run, grouped by the reason they
    wait."""

    # Why, as their callers are told (`Unservable`'s text).
    var reason: String
    # Why, as a value to match on or count by.
    var cause: Unservable
    # How many wait for it.
    var count: Int
    # The first of them in queue order, as one to look at.
    var example: OperationId
    # Its work key.
    var example_key: WorkKey

    def __init__(
        out self,
        var reason: String,
        var cause: Unservable,
        count: Int,
        example: OperationId,
        var example_key: WorkKey,
    ):
        """A group with every field given."""
        self.reason = reason^
        self.cause = cause^
        self.count = count
        self.example = example
        self.example_key = example_key^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.reason == other.reason
            and self.cause == other.cause
            and self.count == other.count
            and self.example == other.example
            and self.example_key == other.example_key
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Avoided(Copyable, Movable, Equatable):
    """A queued operation placement keeps off some workers: its runs ended there
    as the farm's fault, or the worker dropped its `Start`."""

    # The operation.
    var operation: OperationId
    # Its work key.
    var key: WorkKey
    # The workers placement prefers it not run on, in name order.
    var nodes: List[WorkerId]

    def __init__(
        out self, operation: OperationId, var key: WorkKey, var nodes: List[WorkerId]
    ):
        """An avoided operation."""
        self.operation = operation
        self.key = key^
        self.nodes = nodes^

    def __eq__(self, other: Self) -> Bool:
        if self.operation != other.operation or self.key != other.key:
            return False
        if len(self.nodes) != len(other.nodes):
            return False
        for i in range(len(self.nodes)):
            if self.nodes[i] != other.nodes[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct QueueView(Copyable, Movable, Equatable):
    """The queue, summarised."""

    # How many operations wait for a lease (`queued_len`).
    var depth: Int
    # How long the longest has waited in the queue, in nanoseconds; empty when
    # none waits.
    var oldest_age: Optional[UInt64]
    # Per platform, then QoS most urgent first.
    var groups: List[QueueGroup]
    # Per reason, in reason order.
    var waiting: List[WaitingGroup]
    # Queued operations with workers to avoid, in operation order, at most
    # `MAX_AVOIDED`.
    var avoided: List[Avoided]
    # How many there are, before the cap.
    var avoided_total: Int

    def __init__(out self):
        """The summary of an empty queue."""
        self.depth = 0
        self.oldest_age = Optional[UInt64]()
        self.groups = List[QueueGroup]()
        self.waiting = List[WaitingGroup]()
        self.avoided = List[Avoided]()
        self.avoided_total = 0

    def __eq__(self, other: Self) -> Bool:
        if (
            self.depth != other.depth
            or self.oldest_age != other.oldest_age
            or self.avoided_total != other.avoided_total
            or len(self.groups) != len(other.groups)
            or len(self.waiting) != len(other.waiting)
            or len(self.avoided) != len(other.avoided)
        ):
            return False
        for i in range(len(self.groups)):
            if self.groups[i] != other.groups[i]:
                return False
        for i in range(len(self.waiting)):
            if self.waiting[i] != other.waiting[i]:
                return False
        for i in range(len(self.avoided)):
            if self.avoided[i] != other.avoided[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Snapshot(Copyable, Movable, Equatable):
    """The scheduler's leases and queue at one moment."""

    # The leader term of this scheduler: every lease's `term`.
    var term: UInt64
    # The scheduler's newest input time, which the ages are measured at.
    var now: FarmTime
    # Every lease held, in lease order.
    var leases: List[LeaseView]
    # The queue.
    var queue: QueueView

    def __init__(
        out self,
        term: UInt64,
        now: FarmTime,
        var leases: List[LeaseView],
        var queue: QueueView,
    ):
        """A snapshot with every field given."""
        self.term = term
        self.now = now
        self.leases = leases^
        self.queue = queue^

    def __eq__(self, other: Self) -> Bool:
        if (
            self.term != other.term
            or self.now != other.now
            or self.queue != other.queue
            or len(self.leases) != len(other.leases)
        ):
            return False
        for i in range(len(self.leases)):
            if self.leases[i] != other.leases[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def platform_label(needs: Needs) -> String:
    """A platform request as one label: its properties as `key=value`,
    comma-separated, in the request's fixed order; `any` for a request that asks
    for nothing."""
    var properties = needs.properties()
    if len(properties) == 0:
        return "any"
    var out = String()
    for i in range(len(properties)):
        if i > 0:
            out += ","
        out += properties[i].key + "=" + properties[i].value
    return out^


def snapshot(s: Scheduler) -> Snapshot:
    """The leases and the queue, copied."""
    return Snapshot(s.term, s.now, lease_snapshot(s, Optional[WorkerId]()), queue_snapshot(s))


def lease_snapshot(s: Scheduler, node: Optional[WorkerId]) -> List[LeaseView]:
    """The leases held, in lease order: all of them, or only `node`'s."""
    var out = List[LeaseView]()
    for i in range(len(s.held)):
        ref held = s.held.value_ref(i)
        var at = s.ops.index_of(held.operation)
        if at < 0:
            continue
        ref op = s.ops.value_ref(at)
        var holding = op.state.holding()
        if not holding:
            continue
        if node and node.value() != holding.value().worker:
            continue
        var phase = LeasePhase.Granted
        var lease = holding.value().lease
        var holder = holding.value().worker.copy()
        if op.state == OpState.Running(lease, holder.copy()):
            phase = LeasePhase.Running
        elif op.state == OpState.Leased(lease, holder.copy(), committed=False):
            phase = LeasePhase.Proposed
        var began = held.granted_at
        if held.started_at:
            began = held.started_at.value()
        out.append(
            LeaseView(
                s.held.key_at(i),
                held.operation,
                op.request.key.copy(),
                holder^,
                platform_label(op.request.needs),
                op.request.qos.copy(),
                phase,
                held.granted_at,
                held.started_at,
                s.now.saturating_duration_since(held.granted_at),
                s.now.saturating_duration_since(began),
            )
        )
    return out^


def _group_at(groups: List[QueueGroup], platform: String, qos: Qos) -> Int:
    """Where in `groups`, sorted by platform and then QoS most urgent first, the
    group of `platform` and `qos` is, or minus its insertion place minus one."""
    for i in range(len(groups)):
        if groups[i].platform == platform and groups[i].qos == qos:
            return i
        if groups[i].platform > platform or (
            groups[i].platform == platform and groups[i].qos < qos
        ):
            return -i - 1
    return -len(groups) - 1


def _waiting_at(groups: List[WaitingGroup], reason: String) -> Int:
    """Where in `groups`, sorted by reason text, the group of `reason` is, or
    minus its insertion place minus one."""
    for i in range(len(groups)):
        if groups[i].reason == reason:
            return i
        if groups[i].reason > reason:
            return -i - 1
    return -len(groups) - 1


def queue_snapshot(s: Scheduler) -> QueueView:
    """The queue, summarised."""
    var groups = List[QueueGroup]()
    var since = List[FarmTime]()
    var waiting = List[WaitingGroup]()
    var avoided = List[Avoided]()
    var oldest = Optional[FarmTime]()
    # A queued operation is always held: no branch on it.
    for id in queued(s):
        var at = s.ops.index_of(id)
        if at < 0:
            continue
        ref op = s.ops.value_ref(at)
        if not oldest or op.queued_at < oldest.value():
            oldest = Optional[FarmTime](op.queued_at)
        var platform = platform_label(op.request.needs)
        var found = _group_at(groups, platform, op.request.qos)
        if found >= 0:
            groups[found].depth += 1
            if op.queued_at < since[found]:
                since[found] = op.queued_at
        else:
            var place = -found - 1
            groups.insert(place, QueueGroup(platform^, op.request.qos.copy(), 1, 0))
            since.insert(place, op.queued_at)
        if op.unservable:
            ref u = op.unservable.value()
            var w = _waiting_at(waiting, u.text)
            if w >= 0:
                waiting[w].count += 1
            else:
                waiting.insert(
                    -w - 1,
                    WaitingGroup(u.text, u.reason.copy(), 1, id, op.request.key.copy()),
                )
        if len(op.avoid) > 0:
            avoided.append(Avoided(id, op.request.key.copy(), op.avoid.copy()))
    # `queued` is in queue order, not operation order.
    var sorted_avoided = List[Avoided]()
    for item in avoided:
        var place = len(sorted_avoided)
        for j in range(len(sorted_avoided)):
            if item.operation < sorted_avoided[j].operation:
                place = j
                break
        sorted_avoided.insert(place, item.copy())
    var avoided_total = len(sorted_avoided)
    while len(sorted_avoided) > MAX_AVOIDED:
        _ = sorted_avoided.pop()
    var view = QueueView()
    view.depth = len(s.queue)
    if oldest:
        view.oldest_age = Optional[UInt64](s.now.saturating_duration_since(oldest.value()))
    for i in range(len(groups)):
        groups[i].oldest_age = s.now.saturating_duration_since(since[i])
    view.groups = groups^
    view.waiting = waiting^
    view.avoided = sorted_avoided^
    view.avoided_total = avoided_total
    return view^
