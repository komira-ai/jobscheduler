# =============================================================================
# testing_world.mojo: a fluid model of a farm for the simulations of admission
# by load.
#
# The port of crates/js-sched/tests/load_world/mod.rs: `GIB`, `W`, `Spec`,
# `Reporting`, `Node`, `Stats`, `World` and `fair`.
#
# Time is logical ticks of one second. Each running action has a demand profile
# in millicores and a memory profile, both over its own progress. Each tick the
# model shares a node's cores among its running actions max-min fairly (an
# action gets at most what it demands), moves each action's progress by the
# share it got over the demand it had (an idle phase passes at full speed, a
# starved one slows), and counts the node's true demand and true memory. Every
# fifth tick (the window `W`) each node's agent sends a reading as a heartbeat:
# cumulative CPU, the working set, and the leases that ran the whole window.
# Bounds are checked against the true demand, never against the scheduler's
# figures. With `World.lease_cpu` each finished lease's result also reports the
# CPU time it used, as a job's `cpu.stat` does, and a node's counter can be stuck
# or count CPU no lease used (a broken reader), for the plausibility check.
#
# Differences from the Rust code:
# - the curves of a simulation are the scheduler's own `CurveBook`
#   (`World.s.curves`), changed through `World.set_curve`, `set_curve_all`,
#   `set_life` and `set_life_all`, whose keys are of the class `sim`; there is no
#   separate `World.with_curves`, and `restart` hands the new scheduler a copy of
#   the book;
# - a `(ticks, value)` pair of a profile is a `Phase`;
# - the maps are `OrderedMap`s; a class's statistics, a node and the peaks are
#   read through `stat`, `peak_demand`, `peak_memory`, `peak_running` and set
#   through `set_cache`, `set_reporting`;
# - `restart` collects what the old scheduler holds before the new one replaces
#   it, so the old scheduler is never held beside the new one.
# =============================================================================

from std.testing import assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_caps import Request as Needs
from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.harness import feed
from js_sched.input import DaemonInstance, Event, Request
from js_sched.ordered import OrderedMap, set_insert
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.scheduler.view import (
    lease_cost,
    lease_cpu_used,
    leases_on,
    next_operation,
    queued,
    request,
    set_cost,
)
from js_sched.testing_load import Point, make
from js_sched.testing_rig import entry
from js_types.sched import (
    Effect,
    Failure,
    FarmTime,
    LeaseId,
    LeaseKind,
    OperationId,
    Outcome,
    Qos,
    Resources,
    ResultRef,
    StartLease,
    WaiterId,
    WorkKey,
    WorkerId,
)
from js_types.sched.usage import LeaseClock, LeaseMinute, NodeLoad

comptime GIB: UInt64 = 1 << 30
# The window `W`, in ticks.
comptime W: UInt64 = 5
# The class of the keys the simulations give curves to.
comptime CLASS = "sim"


@fieldwise_init
struct Phase(Copyable, Movable):
    """One stretch of a profile: `ticks` ticks of progress at `value`."""

    var ticks: UInt64
    var value: UInt64


def ph1(a_ticks: UInt64, a_value: UInt64) -> List[Phase]:
    """A profile of one stretch."""
    var out = List[Phase]()
    out.append(Phase(a_ticks, a_value))
    return out^


def ph2(
    a_ticks: UInt64, a_value: UInt64, b_ticks: UInt64, b_value: UInt64
) -> List[Phase]:
    """A profile of two stretches."""
    var out = ph1(a_ticks, a_value)
    out.append(Phase(b_ticks, b_value))
    return out^


@fieldwise_init
struct Spec(Copyable, Movable):
    """A kind of action: what the scheduler is told and what it really does."""

    # A label for statistics.
    var class_: String
    var kind: LeaseKind
    # The cores it books.
    var request_cpu: UInt64
    # The memory limit it first runs under.
    var limit: UInt64
    # The prediction fed for it; empty is charged its request's cores and no
    # memory.
    var hint: Optional[Prediction]
    # Millicores demanded, by `(ticks, millicores)` over its own progress. The
    # run ends when the profile does.
    var demand: List[Phase]
    # Memory in use, by `(ticks, bytes)` over its own progress; the last holds
    # on.
    var mem: List[Phase]
    var needs: Optional[Needs]
    # Its demand is the whole node it runs on (a pool-sized action), whatever
    # `demand` says; `demand` still gives its length.
    var wide: Bool
    # The dedup key of the request, so that the curves of a `CurveSource` and the
    # shape guard see the runs of one key; empty is a key of its own.
    var key: Optional[String]

    @staticmethod
    def flat(class_: String, millis: UInt64, ticks: UInt64, hint: Prediction) -> Self:
        """A constant demand of `millis` for `ticks`, predicted at `hint`."""
        return Self(
            class_=class_,
            kind=LeaseKind.Action,
            request_cpu=1_000,
            limit=8 * GIB,
            hint=Optional[Prediction](hint),
            demand=ph1(ticks, millis),
            mem=ph1(ticks, 0),
            needs=Optional[Needs](),
            wide=False,
            key=Optional[String](),
        )

    def total_ticks(self) -> UInt64:
        """The length of the run, in ticks."""
        var total = UInt64(0)
        for p in self.demand:
            total += p.ticks
        return total


def at(profile: List[Phase], pos_milli_ticks: UInt64) -> UInt64:
    """The value of `profile` at a progress of `pos_milli_ticks` thousandths of
    a tick: the last holds on."""
    var from_ = UInt64(0)
    for p in profile:
        from_ += p.ticks * 1000
        if pos_milli_ticks < from_:
            return p.value
    var last = UInt64(0)
    if len(profile) > 0:
        last = profile[len(profile) - 1].value
    return last


def _demand_of(spec: Spec, pos: UInt64, node_millis: UInt64) -> UInt64:
    """The demand of an action now on a node of `node_millis` millicores."""
    if spec.wide and pos < spec.total_ticks() * 1000:
        return node_millis
    return at(spec.demand, pos)


@fieldwise_init
struct Reporting(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How a node's agent reports."""

    var _v: UInt8

    # A reading every window.
    comptime Normal = Reporting(_v=0)
    # Heartbeats without a reading.
    comptime Silent = Reporting(_v=1)
    # Readings that list no covered lease.
    comptime NoCovered = Reporting(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct Node(Copyable, Movable):
    """A node of the model and what its agent counts."""

    var capacity: Resources
    var caps: NodeCaps
    var reporting: Reporting
    # Bytes of file pages the agent counts in the working set on top of what the
    # running actions use (retained active file pages).
    var cache: UInt64
    var seq: UInt64
    var cpu_usec: UInt64
    # The CPU counter the agent reports: `cpu_usec` while the reader works.
    var reported_cpu_usec: UInt64
    # The reported counter is stuck: it does not move however busy the node is.
    var counter_stuck: Bool
    # Millicores the reported counter adds every tick that no process used (a
    # reader of the wrong group); 0 for a healthy reader.
    var counter_extra_millis: UInt64
    # Most true demand in a tick, in millicores.
    var peak_demand: UInt64
    var peak_memory: UInt64
    var peak_running: Int
    # Closed minutes of its leases the agent has not sent yet.
    var pending_minutes: List[LeaseMinute]

    def __init__(out self, var capacity: Resources, var caps: NodeCaps):
        self.capacity = capacity^
        self.caps = caps^
        self.reporting = Reporting.Normal
        self.cache = 0
        self.seq = 0
        self.cpu_usec = 0
        self.reported_cpu_usec = 0
        self.counter_stuck = False
        self.counter_extra_millis = 0
        self.peak_demand = 0
        self.peak_memory = 0
        self.peak_running = 0
        self.pending_minutes = List[LeaseMinute]()


struct Running(Copyable, Movable):
    """A lease that runs in the model."""

    var spec_index: Int
    var node: String
    var start: UInt64
    # The operation the lease was granted to.
    var operation: OperationId
    # Progress, in thousandths of a tick.
    var pos: UInt64
    var cpu_milli_ticks: UInt64
    # The minute being counted: its number, the ticks, millicore-ticks, busiest
    # tick and largest working set so far.
    var minute: UInt32
    var minute_ticks: UInt64
    var minute_cpu: UInt64
    var minute_peak: UInt64
    var minute_ws: UInt64

    def __init__(out self, spec_index: Int, var node: String, start: UInt64, operation: OperationId):
        self.spec_index = spec_index
        self.node = node^
        self.start = start
        self.operation = operation
        self.pos = 0
        self.cpu_milli_ticks = 0
        self.minute = 0
        self.minute_ticks = 0
        self.minute_cpu = 0
        self.minute_peak = 0
        self.minute_ws = 0


struct Stats(Copyable, Movable):
    """Per class statistics."""

    var submitted: UInt64
    var started: UInt64
    var finished: UInt64
    var killed: UInt64
    # Ticks each start waited, in start order.
    var waits: List[UInt64]

    def __init__(out self):
        self.submitted = 0
        self.started = 0
        self.finished = 0
        self.killed = 0
        self.waits = List[UInt64]()


@fieldwise_init
struct Start(Copyable, Movable):
    """One start: tick, class, node, operation, lease."""

    var tick: UInt64
    var class_: String
    var node: String
    var operation: OperationId
    var lease: LeaseId


@fieldwise_init
struct _Ended(Copyable, Movable):
    var lease: LeaseId
    var done: Bool


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _now(tick: UInt64) -> FarmTime:
    return FarmTime.from_millis(tick * 1000)


def _contains(items: List[LeaseId], lease: LeaseId) -> Bool:
    var found = False
    for item in items:
        found = found or item == lease
    return found


def _ones() -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(32):
        out.append(1)
    return out^


def fair(demands: List[UInt64], capacity: UInt64) -> List[UInt64]:
    """Max-min fair shares of `capacity` among `demands`."""
    var order = List[Int]()
    for i in range(len(demands)):
        order.append(i)
    # A stable insertion sort by demand.
    for i in range(1, len(order)):
        var j = i
        while j > 0 and demands[order[j - 1]] > demands[order[j]]:
            var swap = order[j - 1]
            order[j - 1] = order[j]
            order[j] = swap
            j -= 1
    var grants = List[UInt64]()
    for _ in range(len(demands)):
        grants.append(0)
    var left = capacity
    for done in range(len(order)):
        var i = order[done]
        var share = left // UInt64(len(demands) - done)
        grants[i] = min(demands[i], share)
        left -= grants[i]
    return grants^


def linux_caps() raises -> NodeCaps:
    """A Linux x86_64 worker that runs containers and whole machines."""
    var report = List[CapEntry]()
    report.append(entry("arch", "x86_64"))
    report.append(entry("os", "linux"))
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    return node_caps_from_report(report).with_drivers(drivers)


struct World(Movable):
    """A scheduler and the fluid model of the nodes that run what it starts."""

    var s: Scheduler
    var config: LoadConfig
    var tick: UInt64
    var nodes: OrderedMap[String, Node]
    var specs: List[Spec]
    var spec_of: OrderedMap[OperationId, Int]
    var submitted_at: OrderedMap[OperationId, UInt64]
    var running: OrderedMap[LeaseId, Running]
    var stats: OrderedMap[String, Stats]
    # Every start, in order.
    var starts: List[Start]
    var next_waiter: UInt64
    # Each finished lease's CPU time is fed to the scheduler as its result
    # reports it (`lease_cpu_used`).
    var lease_cpu: Bool

    def __init__(out self, config: LoadConfig):
        """A world whose scheduler admits as `config` says."""
        self.s = Scheduler(1)
        with_load_config(self.s, config)
        self.config = config
        self.tick = 0
        self.nodes = OrderedMap[String, Node]()
        self.specs = List[Spec]()
        self.spec_of = OrderedMap[OperationId, Int]()
        self.submitted_at = OrderedMap[OperationId, UInt64]()
        self.running = OrderedMap[LeaseId, Running]()
        self.stats = OrderedMap[String, Stats]()
        self.starts = List[Start]()
        self.next_waiter = 0
        self.lease_cpu = False

    # --- the curves the scheduler is given -----------------------------------

    def set_curve_all(mut self, points: List[Point], runs: UInt16) raises:
        """The same curve for every key."""
        self.s.curves.set_all(make(points, runs))

    def set_curve(mut self, key: String, points: List[Point], runs: UInt16) raises:
        """The curve of `key`, fitted from `runs` runs: minute `i` asks for
        `points[i]` millicores and bytes."""
        self.s.curves.set_curve(WorkKey.new(CLASS, key), make(points, runs))

    def set_life(mut self, key: String, minutes: UInt32):
        """The P90 of the wall minutes the runs of `key` lasted."""
        self.s.curves.set_life(WorkKey.new(CLASS, key), minutes)

    def set_life_all(mut self, minutes: UInt32):
        """The same P90 of wall minutes for every key."""
        self.s.curves.set_life_all(minutes)

    # --- nodes ---------------------------------------------------------------

    def add_node(mut self, name: String, var capacity: Resources, var caps: NodeCaps):
        """Adds the node `name` and registers it with the scheduler."""
        var shown = caps.copy()
        self.nodes.insert(name, Node(capacity^, caps^))
        self._register(name, shown^)

    def _register(mut self, name: String, var caps: NodeCaps):
        var capacity = self.nodes.value_ref(self.nodes.index_of(name)).capacity.copy()
        _ = feed(
            self.s,
            _now(self.tick),
            Event.WorkerUp(
                _w(name), DaemonInstance.new(name), False, capacity^, caps^
            ),
        )

    def baseline(mut self, name: String):
        """The node's first reading, sent now with nothing busy or covered: it
        gives no window, but a node that has reported once is not charged the
        least a lease costs on a node nothing measures. Without it the node
        reports first at the end of the first window."""
        var ni = self.nodes.index_of(name)
        self.nodes.value_mut(ni).seq += 1
        var load = NodeLoad.default()
        load.seq = self.nodes.value_ref(ni).seq
        load.mono_usec = self.tick * 1_000_000
        load.cpu_usage_usec = self.nodes.value_ref(ni).reported_cpu_usec
        var held = leases_on(self.s, _w(name))
        _ = feed(
            self.s,
            _now(self.tick),
            Event.Heartbeat(_w(name), held^, Optional[NodeLoad](load^)),
        )

    def linux(mut self, name: String, cores: UInt64, gib: UInt64) raises:
        """A Linux container node of `cores` cores and `gib` GiB."""
        self.add_node(name, Resources.new(cores * 1000, gib * GIB), linux_caps())

    def set_cache(mut self, name: String, bytes: UInt64):
        """Sets the file pages the node's agent counts in the working set."""
        self.nodes.value_mut(self.nodes.index_of(name)).cache = bytes

    def set_reporting(mut self, name: String, reporting: Reporting):
        """Sets how the node's agent reports."""
        self.nodes.value_mut(self.nodes.index_of(name)).reporting = reporting

    def peak_demand(self, name: String) -> UInt64:
        """The most true demand the node has had in a tick, in millicores."""
        return self.nodes.value_ref(self.nodes.index_of(name)).peak_demand

    def peak_memory(self, name: String) -> UInt64:
        """The most true memory the node has held, in bytes."""
        return self.nodes.value_ref(self.nodes.index_of(name)).peak_memory

    def peak_running(self, name: String) -> Int:
        """The most leases the node has run at once."""
        return self.nodes.value_ref(self.nodes.index_of(name)).peak_running

    # --- submitting ----------------------------------------------------------

    def submit(mut self, spec: Spec) raises -> OperationId:
        """Submits one action of `spec` now. A second request of the same key
        while the first is in flight joins it, as the scheduler joins hermetic
        cacheable work."""
        return self._submit_as(spec, False)

    def submit_unjoined(mut self, spec: Spec) raises -> OperationId:
        """Submits one action of `spec` now as its own operation even when
        another of its key is in flight (`do_not_cache` set, so it is not
        joined): a fan-out of one key."""
        return self._submit_as(spec, True)

    def _submit_as(mut self, spec: Spec, do_not_cache: Bool) raises -> OperationId:
        var index = len(self.specs)
        self.specs.append(spec.copy())
        var n = self.next_waiter
        self.next_waiter += 1
        var dedup = String("k") + String(n)
        if spec.key:
            dedup = spec.key.value().copy()
        var r = Request.new(
            WorkKey.new(CLASS, dedup),
            spec.kind,
            Resources.new(spec.request_cpu, spec.limit),
        )
        r.qos = Qos.Ci()
        if spec.needs:
            r.needs = spec.needs.value().copy()
        r.hermetic = True
        r.do_not_cache = do_not_cache
        var op = next_operation(self.s)
        _ = feed(self.s, _now(self.tick), Event.Submit(WaiterId(value=n), r^))
        if spec.hint:
            set_cost(self.s, op, spec.hint.value())
        self.spec_of.insert(op, index)
        self.submitted_at.insert(op, self.tick)
        self.stats.value_mut(self._stats_at(spec.class_)).submitted += 1
        return op

    def submit_many(mut self, count: UInt64, spec: Spec) raises -> List[OperationId]:
        """Submits `count` actions of `spec` now."""
        var out = List[OperationId]()
        for _ in range(Int(count)):
            out.append(self.submit(spec))
        return out^

    def _stats_at(mut self, class_: String) -> Int:
        var at_ = self.stats.index_of(class_)
        if at_ < 0:
            self.stats.insert(class_, Stats())
            at_ = self.stats.index_of(class_)
        return at_

    def stat(self, class_: String) raises -> Stats:
        """The statistics of `class_`; it raises for a class nothing was
        submitted of."""
        var at_ = self.stats.index_of(class_)
        assert_true(at_ >= 0, "no action of the class " + class_ + " was submitted")
        return self.stats.value_at(at_)

    def all_finished(self) -> Bool:
        """Whether every submitted action of every class has finished."""
        for i in range(len(self.stats)):
            var st = self.stats.value_ref(i).submitted
            if self.stats.value_ref(i).finished != st:
                return False
        return True

    def stats_text(self) -> String:
        """The submitted and finished counts of every class, for a message."""
        var out = String()
        for i in range(len(self.stats)):
            out += self.stats.key_at(i) + ":"
            out += String(self.stats.value_ref(i).submitted) + "/"
            out += String(self.stats.value_ref(i).finished) + " "
        return out^

    # --- what runs where -----------------------------------------------------

    def demand_on(self, node: String) -> UInt64:
        """The node's true demand now, in millicores."""
        var total = UInt64(0)
        var capacity = self.nodes.value_ref(self.nodes.index_of(node)).capacity.cpu_millis
        for i in range(len(self.running)):
            if self.running.value_ref(i).node == node:
                total += _demand_of(
                    self.specs[self.running.value_ref(i).spec_index],
                    self.running.value_ref(i).pos,
                    capacity,
                )
        return total

    def running_on(self, node: String) -> Int:
        """How many leases run on `node`."""
        var count = 0
        for i in range(len(self.running)):
            if self.running.value_ref(i).node == node:
                count += 1
        return count

    def running_of(self, class_: String) -> Int:
        """How many leases of `class_` run."""
        var count = 0
        for i in range(len(self.running)):
            if self.specs[self.running.value_ref(i).spec_index].class_ == class_:
                count += 1
        return count

    # --- restart -------------------------------------------------------------

    def restart(mut self, predict_after: Prediction) raises:
        """The scheduler restarts as a new leader of term 2 and takes up what
        the old one held (its operations, and for each lease its cost as the
        grant record kept it), as a state store would give it back; the workers
        register again and the nodes carry on. The estimator has changed
        meanwhile for the keys of the leases running: asked again, it would give
        `predict_after` for each (the queued operations are predicted as
        before). A scheduler that charged a recovered lease by asking the
        estimator again would charge it that."""
        var next = Scheduler(2)
        with_load_config(next, self.config)
        next.curves = self.s.curves.copy()
        # The operation of each lease running, by operation.
        var lease_ops = OrderedMap[OperationId, LeaseId]()
        for i in range(len(self.running)):
            var lease = self.running.key_at(i)
            lease_ops.insert(self._operation_of(lease), lease)
        var waiting = queued(self.s)
        var operations = List[Recovered]()
        for i in range(len(self.spec_of)):
            var op = self.spec_of.key_at(i)
            var in_queue = False
            for q in waiting:
                if q == op:
                    in_queue = True
            var found = Optional[Request]()
            if lease_ops.contains(op) or in_queue:
                found = request(self.s, op)
            if found:
                var lease = Optional[RecoveredLease]()
                var leased = lease_ops.get(op)
                if leased:
                    var l = leased.value()
                    var node = self.running.value_ref(self.running.index_of(l)).node.copy()
                    lease = Optional[RecoveredLease](
                        RecoveredLease(l, _w(node), lease_cost(self.s, l))
                    )
                operations.append(
                    Recovered(
                        op,
                        found.take(),
                        WaiterId(value=op.value),
                        lease^,
                        0,
                        Optional[Fate](),
                    )
                )
        var next_op = UInt64(0)
        for i in range(len(self.spec_of)):
            next_op = max(next_op, self.spec_of.key_at(i).value + 1)
        recover(next, 2, OperationId(next_op), 0, operations^)
        self.s = next^
        for i in range(len(self.spec_of)):
            var op = self.spec_of.key_at(i)
            var again = Optional[Prediction]()
            if lease_ops.contains(op):
                again = Optional[Prediction](predict_after)
            else:
                again = self.specs[self.spec_of.value_at(i)].hint.copy()
            if again:
                set_cost(self.s, op, again.value())
        for i in range(len(self.nodes)):
            var name = self.nodes.key_at(i)
            var caps = self.nodes.value_ref(i).caps.copy()
            self._register(name, caps^)

    # --- one tick ------------------------------------------------------------

    def step(mut self) raises:
        """Runs one tick: placement, starts, the sharing of cores, finishes,
        readings."""
        var t = self.tick
        var effects = feed(self.s, _now(t), Event.Tick())
        for effect in effects:
            if effect.is_start():
                self._started(effect.start.value().copy(), t)
        self._share_and_advance()
        self._finish_and_kill()
        self._heartbeats()
        self.tick += 1

    def run(mut self, ticks: UInt64) raises:
        """Runs `ticks` ticks."""
        for _ in range(Int(ticks)):
            self.step()

    def _started(mut self, start: StartLease, t: UInt64) raises:
        var op = start.operation
        var index = self.spec_of.get(op).value()
        var class_ = self.specs[index].class_.copy()
        var waited = t - self.submitted_at.get(op).value()
        var si = self._stats_at(class_)
        self.stats.value_mut(si).started += 1
        self.stats.value_mut(si).waits.append(waited)
        self.starts.append(
            Start(t, class_.copy(), start.worker.as_str(), op, start.lease)
        )
        _ = feed(self.s, _now(t), Event.Started(op, start.lease))
        self.running.insert(
            start.lease, Running(index, start.worker.as_str(), t, op)
        )

    def _used_of(self, lease: LeaseId) -> UInt64:
        """The working set a lease holds now, cut to the limit its cgroup
        enforces."""
        return self._used_at(self.running.index_of(lease))

    def _used_at(self, r_at: Int) -> UInt64:
        """`_used_of` for the lease at index `r_at` of `running`."""
        var spec_index = self.running.value_ref(r_at).spec_index
        var pos = self.running.value_ref(r_at).pos
        var limit = self.specs[spec_index].limit
        var cost = lease_cost(self.s, self.running.key_at(r_at))
        if cost:
            limit = cost.value().limit_bytes
        var ws = at(self.specs[spec_index].mem, pos)
        if limit > 0:
            return min(ws, limit)
        return ws

    def _share_and_advance(mut self):
        for ni in range(len(self.nodes)):
            var name = self.nodes.key_at(ni)
            var here = List[Int]()
            for i in range(len(self.running)):
                if self.running.value_ref(i).node == name:
                    here.append(i)
            var node_millis = self.nodes.value_ref(ni).capacity.cpu_millis
            var demands = List[UInt64]()
            for r_at in here:
                demands.append(
                    _demand_of(
                        self.specs[self.running.value_ref(r_at).spec_index],
                        self.running.value_ref(r_at).pos,
                        node_millis,
                    )
                )
            # A lease cannot hold more than the limit its cgroup enforces: it is
            # killed when it asks for more (`_finish_and_kill`).
            var used = List[UInt64]()
            var memory = UInt64(0)
            for r_at in here:
                var u = self._used_at(r_at)
                used.append(u)
                memory += u
            var total = UInt64(0)
            for d in demands:
                total += d
            self.nodes.value_mut(ni).peak_demand = max(
                self.nodes.value_ref(ni).peak_demand, total
            )
            self.nodes.value_mut(ni).peak_memory = max(
                self.nodes.value_ref(ni).peak_memory, memory
            )
            self.nodes.value_mut(ni).peak_running = max(
                self.nodes.value_ref(ni).peak_running, len(here)
            )
            var grants = fair(demands, node_millis)
            var granted = UInt64(0)
            for g in grants:
                granted += g
            self.nodes.value_mut(ni).cpu_usec += granted * 1000
            if not self.nodes.value_ref(ni).counter_stuck:
                self.nodes.value_mut(ni).reported_cpu_usec += (
                    granted + self.nodes.value_ref(ni).counter_extra_millis
                ) * 1000
            for j in range(len(here)):
                var ri = here[j]
                var lease = self.running.key_at(ri)
                var demand = demands[j]
                var grant = grants[j]
                var ws = used[j]
                self.running.value_mut(ri).cpu_milli_ticks += grant
                self.running.value_mut(ri).minute_cpu += grant
                self.running.value_mut(ri).minute_peak = max(
                    self.running.value_ref(ri).minute_peak, grant
                )
                self.running.value_mut(ri).minute_ws = max(
                    self.running.value_ref(ri).minute_ws, ws
                )
                self.running.value_mut(ri).minute_ticks += 1
                if self.running.value_ref(ri).minute_ticks == 60:
                    var closed = LeaseMinute(
                        lease=lease,
                        minute=self.running.value_ref(ri).minute,
                        cpu_mean_millis=UInt32(
                            min(
                                self.running.value_ref(ri).minute_cpu // 60,
                                UInt64(UInt32.MAX),
                            )
                        ),
                        cpu_peak_window_millis=UInt32(
                            min(
                                self.running.value_ref(ri).minute_peak,
                                UInt64(UInt32.MAX),
                            )
                        ),
                        ws_max_bytes=self.running.value_ref(ri).minute_ws,
                    )
                    self.nodes.value_mut(ni).pending_minutes.append(closed)
                    self.running.value_mut(ri).minute += 1
                    self.running.value_mut(ri).minute_ticks = 0
                    self.running.value_mut(ri).minute_cpu = 0
                    self.running.value_mut(ri).minute_peak = 0
                    self.running.value_mut(ri).minute_ws = 0
                # An idle phase passes at full speed; a starved one slows by what
                # it got over what it asked for.
                if demand == 0:
                    self.running.value_mut(ri).pos += 1000
                else:
                    self.running.value_mut(ri).pos += 1000 * grant // demand

    def _operation_of(self, lease: LeaseId) -> OperationId:
        # The operation of the newest start of `lease`; a lease running was
        # started.
        var found = OperationId(0)
        for i in range(len(self.starts)):
            if self.starts[i].lease == lease:
                found = self.starts[i].operation
        return found

    def _finish_and_kill(mut self) raises:
        var t = self.tick
        var ended = List[_Ended]()
        for i in range(len(self.running)):
            var lease = self.running.key_at(i)
            var spec_index = self.running.value_ref(i).spec_index
            var limit_now = self.specs[spec_index].limit
            var cost = lease_cost(self.s, lease)
            if cost:
                limit_now = cost.value().limit_bytes
            var pos = self.running.value_ref(i).pos
            if at(self.specs[spec_index].mem, pos) > limit_now and limit_now > 0:
                ended.append(_Ended(lease, False))
            elif pos >= self.specs[spec_index].total_ticks() * 1000:
                ended.append(_Ended(lease, True))
        # A lease that is killed at its limit has held the limit for the moment:
        # the node holds that, with what the others use, before it frees it.
        var killed_on = List[String]()
        for e in ended:
            if not e.done:
                var node = self.running.value_ref(self.running.index_of(e.lease)).node.copy()
                _ = set_insert(killed_on, node^)
        for name in killed_on:
            var held = UInt64(0)
            for i in range(len(self.running)):
                if self.running.value_ref(i).node == name:
                    held += self._used_of(self.running.key_at(i))
            var ni = self.nodes.index_of(name)
            self.nodes.value_mut(ni).peak_memory = max(
                self.nodes.value_ref(ni).peak_memory, held
            )
        for e in ended:
            var taken = self.running.remove(e.lease)
            var removed = taken.take()
            var op = removed.operation
            var class_ = self.specs[removed.spec_index].class_.copy()
            var si = self._stats_at(class_)
            var outcome: Outcome
            if e.done:
                self.stats.value_mut(si).finished += 1
                outcome = Outcome.Completed(ResultRef.new(_ones(), op.value))
            else:
                self.stats.value_mut(si).killed += 1
                outcome = Outcome.Failed(Failure.OutOfMemory())
            _ = feed(self.s, _now(t), Event.Report(op, e.lease, outcome^))
            if self.lease_cpu:
                # A millicore for a tick of one second is a millisecond of CPU
                # time.
                lease_cpu_used(self.s, e.lease, removed.cpu_milli_ticks * 1000)

    def _heartbeats(mut self):
        var t = self.tick
        for ni in range(len(self.nodes)):
            var name = self.nodes.key_at(ni)
            var held = leases_on(self.s, _w(name))
            var reading = t % W == W - 1
            var load = Optional[NodeLoad]()
            if reading and self.nodes.value_ref(ni).reporting != Reporting.Silent:
                self.nodes.value_mut(ni).seq += 1
                var l = NodeLoad.default()
                l.seq = self.nodes.value_ref(ni).seq
                l.mono_usec = (t + 1) * 1_000_000
                l.cpu_usage_usec = self.nodes.value_ref(ni).reported_cpu_usec
                var anon = UInt64(0)
                var clocks = List[LeaseClock]()
                for i in range(len(self.running)):
                    if self.running.value_ref(i).node == name and _contains(
                        held, self.running.key_at(i)
                    ):
                        anon += at(
                            self.specs[self.running.value_ref(i).spec_index].mem,
                            self.running.value_ref(i).pos,
                        )
                        # The agent's own start of each lease it runs, on the
                        # node's clock.
                        clocks.append(
                            LeaseClock(
                                lease=self.running.key_at(i),
                                started_mono_usec=self.running.value_ref(i).start
                                * 1_000_000,
                            )
                        )
                l.memory_working_set_bytes = anon + self.nodes.value_ref(ni).cache
                l.memory_active_file_bytes = self.nodes.value_ref(ni).cache
                l.lease_clocks = clocks^
                # The minutes closed since the last reading (at most 64, oldest
                # first).
                var pending = self.nodes.value_ref(ni).pending_minutes.copy()
                var take = min(len(pending), 64)
                for k in range(take):
                    l.minutes.append(pending[k])
                var rest = List[LeaseMinute]()
                for k in range(len(pending)):
                    if k >= take: rest.append(pending[k])
                self.nodes.value_mut(ni).pending_minutes = rest^
                if self.nodes.value_ref(ni).reporting != Reporting.NoCovered:
                    # Ran the whole window: started before the previous reading.
                    for i in range(len(self.running)):
                        if (
                            self.running.value_ref(i).node == name
                            and self.running.value_ref(i).start + W <= t
                        ):
                            l.covered.append(self.running.key_at(i))
                load = Optional[NodeLoad](l^)
            _ = feed(
                self.s,
                _now(t),
                Event.Heartbeat(_w(name), held^, load^),
            )
