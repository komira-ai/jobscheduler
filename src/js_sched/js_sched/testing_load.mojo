# =============================================================================
# testing_load.mojo: a rig for tests of admission by load, and the rig of the
# tests of profile admission.
#
# The port of crates/js-sched/tests/load_rig/mod.rs, load_curves/mod.rs and
# profile_rig/mod.rs: a scheduler with workers, actions that carry a predicted
# cost, and readings fed as a worker's heartbeat. The control log is in process (a
# `Commit` is fed straight back). Time is the rig's own, in milliseconds, moved
# only by the test.
#
# Differences from the Rust code:
# - the curves of the Rust `Curves` fake are the scheduler's own `CurveBook`
#   (`Scheduler.curves`), changed through `Rig.set_curve`, `Rig.set_curve_all`,
#   `Rig.remove_curve`, `Rig.set_life` and `Rig.set_life_all`, whose keys are of
#   the class `load`;
# - `cluster` and `holding_busy_at` answer the rig alone, since it holds the
#   curves;
# - a curve is a list of `Point` values (millicores, bytes);
# - the per-worker gauges are two parallel lists.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.harness import feed
from js_sched.load import Charge
from js_sched.input import DaemonInstance, Event, Request
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.scheduler.view import charged_ahead, leases_on, next_operation, set_cost
from js_sched.testing_rig import entry
from js_types.sched import (
    Effect,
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
from js_types.sched.usage import (
    Curve,
    LeaseClock,
    LeaseMinute,
    MinutePoint,
    NodeLoad,
)

comptime GIB: UInt64 = 1 << 30
comptime MIB: UInt64 = 1 << 20
# The window `W` of the default configuration, in milliseconds.
comptime W_MS: UInt64 = 5_000
# One hour on the agent's clock: leases can be given an age before the baseline.
comptime HOUR: UInt64 = 3_600_000_000


def w(name: String) -> WorkerId:
    """The worker `name`."""
    return WorkerId.new(name)


def caps(driver: String) raises -> NodeCaps:
    """A Linux x86_64 worker that runs `driver`."""
    var report = List[CapEntry]()
    report.append(entry("arch", "x86_64"))
    report.append(entry("os", "linux"))
    var drivers = List[String]()
    drivers.append(driver)
    return node_caps_from_report(report).with_drivers(drivers)


@fieldwise_init
struct Point(Copyable, Movable):
    """One minute of a curve to build: millicores and a working set."""

    var cores: UInt32
    var ws: UInt64


def make(points: List[Point], runs: UInt16) raises -> Curve:
    """A curve of `points` per minute, fitted from `runs` runs."""
    var out = List[MinutePoint]()
    for p in points:
        out.append(MinutePoint(cores_milli=p.cores, working_set_bytes=p.ws))
    return Curve.new(out^, runs)


def dilated(points: List[Point], delta: Int) -> List[Point]:
    """`points` with each value the largest within `delta` minutes: the
    dilation of the fit."""
    var out = List[Point]()
    var n = len(points)
    for i in range(n):
        var from_ = max(i - delta, 0)
        var to = min(i + delta, n - 1)
        var cores = UInt32(0)
        var ws = UInt64(0)
        for j in range(from_, to + 1):
            cores = max(cores, points[j].cores)
            ws = max(ws, points[j].ws)
        out.append(Point(cores, ws))
    return out^


def flat_ws(cores: List[UInt32], ws: UInt64) -> List[Point]:
    """A curve of `cores` millicores per minute with the working set `ws` at
    each."""
    var out = List[Point]()
    for c in cores:
        out.append(Point(c, ws))
    return out^


def quiet_busy_at(busy: Int, minutes: Int) -> List[Point]:
    """Quiet (10 cores) for `minutes` minutes except 90 cores at minute
    `busy`."""
    var cores = List[UInt32]()
    for _ in range(minutes):
        cores.append(10_000)
    cores[busy] = 90_000
    return flat_ws(cores, GIB)


def warm(cpu_millis: UInt64, memory_bytes: UInt64) -> Prediction:
    """A warm prediction."""
    return Prediction(
        cpu_millis=cpu_millis, memory_bytes=memory_bytes, cold=False, life_minutes=1
    )


def cold(cpu_millis: UInt64, memory_bytes: UInt64) -> Prediction:
    """A cold prediction of `cpu_millis` cores and `memory_bytes`."""
    return Prediction(
        cpu_millis=cpu_millis, memory_bytes=memory_bytes, cold=True, life_minutes=1
    )


def minute(
    lease: LeaseId, minute: UInt32, cpu_mean_millis: UInt32, ws_max_bytes: UInt64
) -> LeaseMinute:
    """A closed minute of `lease`."""
    return LeaseMinute(
        lease=lease,
        minute=minute,
        cpu_mean_millis=cpu_mean_millis,
        cpu_peak_window_millis=cpu_mean_millis,
        ws_max_bytes=ws_max_bytes,
    )


def leases(starts: List[StartLease]) -> List[LeaseId]:
    """The leases of `starts`."""
    var out = List[LeaseId]()
    for s in starts:
        out.append(s.lease)
    return out^


@fieldwise_init
struct Gauge(Copyable, Movable):
    """What a worker's agent counts: the sequence and the two cumulative
    clocks."""

    var seq: UInt64
    var mono_usec: UInt64
    var cpu_usec: UInt64


struct Rig(Movable):
    """A scheduler with workers, actions that carry a predicted cost, and
    readings fed as a worker's heartbeat."""

    var s: Scheduler
    var ms: UInt64
    var next: UInt64
    var gauge_names: List[String]
    var gauges: List[Gauge]

    def __init__(out self, config: LoadConfig):
        """A scheduler configured with `config`, at time 0."""
        self.s = Scheduler(1)
        with_load_config(self.s, config)
        self.ms = 0
        self.next = 0
        self.gauge_names = List[String]()
        self.gauges = List[Gauge]()

    @staticmethod
    def on() -> Self:
        """A scheduler with the default configuration (the predicate on)."""
        return Self(LoadConfig())

    def _gauge(self, name: String) -> Int:
        # A name not registered leaves the end of the list, which no gauge has.
        var at = len(self.gauge_names)
        for i in range(len(self.gauge_names)):
            if self.gauge_names[i] == name:
                at = i
        return at

    def set_clock(mut self, name: String, mono_usec: UInt64):
        """Sets `name`'s monotonic clock to `mono_usec`, so that a lease can be
        given an age before the first reading. Call it before the baseline."""
        var at = self._gauge(name)
        self.gauges[at].mono_usec = mono_usec

    def now(self) -> FarmTime:
        """The rig's time."""
        return FarmTime.from_millis(self.ms)

    def feed(mut self, var event: Event) -> List[Effect]:
        """Feeds `event` at the rig's time, and every commit it asks for."""
        return feed(self.s, self.now(), event^)

    def up(mut self, name: String, capacity: Resources) raises:
        """Registers a container worker of `capacity`."""
        self.up_with(name, capacity, caps("container"))

    def up_with(mut self, name: String, capacity: Resources, var node_caps: NodeCaps):
        """Registers `name` with `capacity` and `node_caps`."""
        var known = False
        for i in range(len(self.gauge_names)):
            if self.gauge_names[i] == name:
                self.gauges[i] = Gauge(0, 0, 0)
                known = True
        if not known:
            self.gauge_names.append(name)
            self.gauges.append(Gauge(0, 0, 0))
        _ = self.feed(
            Event.WorkerUp(
                w(name), DaemonInstance.new(name), False, capacity.copy(), node_caps^
            )
        )

    def request(mut self, kind: LeaseKind, cpu_millis: UInt64, limit: UInt64) -> Request:
        """A request for an action of `cpu_millis` booked cores and `limit`
        bytes of memory limit, of a key no other request shares."""
        var n = self.next
        self.next += 1
        var r = Request.new(
            WorkKey.new("load", "k" + String(n)), kind, Resources.new(cpu_millis, limit)
        )
        r.qos = Qos.Ci()
        return r^

    def submit(mut self, var request: Request) -> OperationId:
        """Submits `request`; the operation's id is the count of operations
        before it."""
        var op = next_operation(self.s)
        _ = self.feed(Event.Submit(WaiterId(value=op.value), request^))
        return op

    def action(
        mut self, cpu_millis: UInt64, limit: UInt64, hint: Optional[Prediction] = None
    ) -> OperationId:
        """Submits an action with the prediction `hint` fed for it."""
        var request = self.request(LeaseKind.Action, cpu_millis, limit)
        var op = self.submit(request^)
        if hint:
            set_cost(self.s, op, hint.value())
        return op

    def keyed(
        mut self, key: String, cpu_millis: UInt64, limit: UInt64, hint: Prediction
    ) -> OperationId:
        """Submits an action of the key `key` (shared by whoever names the
        same) with the prediction `hint` fed for it."""
        var request = self.request(LeaseKind.Action, cpu_millis, limit)
        request.key = WorkKey.new("load", key)
        var op = self.submit(request^)
        set_cost(self.s, op, hint)
        return op

    def actions(mut self, count: UInt64, hint: Prediction, limit: UInt64) -> List[OperationId]:
        """`count` actions of the same prediction."""
        var out = List[OperationId]()
        for _ in range(Int(count)):
            out.append(self.action(hint.cpu_millis, limit, Optional[Prediction](hint)))
        return out^

    def tick(mut self) -> List[StartLease]:
        """One placement round; the leases it started."""
        var out = List[StartLease]()
        for e in self.feed(Event.Tick()):
            if e.is_start():
                out.append(e.start.value().copy())
        return out^

    def round(mut self, ms: UInt64) -> List[StartLease]:
        """Moves time on by `ms` and runs a round."""
        self.ms += ms
        return self.tick()

    def reading(
        mut self,
        name: String,
        busy_milli: UInt64,
        working_set: UInt64,
        covered: List[LeaseId],
    ) -> NodeLoad:
        """A reading of `name` after one more window: `busy_milli` cores busy
        over it, `working_set` bytes, and `covered` leases. The agent's clocks
        move by one window whatever the farm time does."""
        return self.reading_file(name, busy_milli, working_set, 0, covered)

    def reading_file(
        mut self,
        name: String,
        busy_milli: UInt64,
        working_set: UInt64,
        active_file: UInt64,
        covered: List[LeaseId],
    ) -> NodeLoad:
        """As `reading`, with `active_file` bytes of the working set being hot
        file pages."""
        var at = self._gauge(name)
        self.gauges[at].seq += 1
        self.gauges[at].mono_usec += W_MS * 1000
        self.gauges[at].cpu_usec += busy_milli * W_MS
        var load = NodeLoad.default()
        load.seq = self.gauges[at].seq
        load.mono_usec = self.gauges[at].mono_usec
        load.cpu_usage_usec = self.gauges[at].cpu_usec
        load.memory_working_set_bytes = working_set
        load.memory_active_file_bytes = active_file
        load.covered = covered.copy()
        return load^

    def beat(mut self, name: String, var load: Optional[NodeLoad]) -> List[Effect]:
        """Sends `load` as the heartbeat of `name`, listing every lease the
        scheduler holds on it as running."""
        var running = leases_on(self.s, w(name))
        return self.feed(Event.Heartbeat(w(name), running^, load^))

    def baseline(mut self, name: String):
        """The first reading of `name`'s session, with nothing busy and nothing
        covered: it gives no window, so the worker is still charged by
        prediction, but it has now measured. The farm time does not move."""
        var load = self.reading(name, 0, 0, List[LeaseId]())
        _ = self.beat(name, Optional[NodeLoad](load^))

    def window(
        mut self, name: String, busy_milli: UInt64, working_set: UInt64, covered: List[LeaseId]
    ):
        """One window passes on `name`: the farm time moves by `W`, and it
        sends a reading of `busy_milli` cores, `working_set` bytes, `covered`
        leases."""
        self.window_file(name, busy_milli, working_set, 0, covered)

    def window_file(
        mut self,
        name: String,
        busy_milli: UInt64,
        working_set: UInt64,
        active_file: UInt64,
        covered: List[LeaseId],
    ):
        """As `window`, with `active_file` bytes of the working set being hot
        file pages."""
        self.ms += W_MS
        var load = self.reading_file(name, busy_milli, working_set, active_file, covered)
        _ = self.beat(name, Optional[NodeLoad](load^))

    def window_clocked(
        mut self,
        name: String,
        busy_milli: UInt64,
        working_set: UInt64,
        covered: List[LeaseId],
        ages: List[LeaseAge],
        minutes: List[LeaseMinute],
    ):
        """One window passes on `name` as in `window`, and the reading carries
        the start of each lease in `ages` (that many whole minutes ago on the
        agent's clock) and the closed `minutes`."""
        self.ms += W_MS
        var load = self.reading(name, busy_milli, working_set, covered)
        var clocks = List[LeaseClock]()
        for a in ages:
            clocks.append(
                LeaseClock(
                    lease=a.lease,
                    started_mono_usec=load.mono_usec - UInt64(a.age) * 60_000_000,
                )
            )
        load.lease_clocks = clocks^
        load.minutes = minutes.copy()
        _ = self.beat(name, Optional[NodeLoad](load^))

    def finish(mut self, start: StartLease):
        """The worker reports that `start` ended with a result."""
        self.end(
            start,
            Outcome.Completed(ResultRef.new(_ones(), start.operation.value)),
        )

    def end(mut self, start: StartLease, var outcome: Outcome):
        """The worker reports that `start` ended with `outcome`."""
        _ = self.feed(Event.Started(start.operation, start.lease))
        _ = self.feed(Event.Report(start.operation, start.lease, outcome^))

    def held(self, name: String) -> List[LeaseId]:
        """The leases held on `name`."""
        return leases_on(self.s, w(name))

    def set_curve(mut self, key: String, points: List[Point], runs: UInt16) raises:
        """The curve of `key`, fitted from `runs` runs: minute `i` asks for
        `points[i]`."""
        self.s.curves.set_curve(WorkKey.new("load", key), make(points, runs))

    def set_curve_all(mut self, points: List[Point], runs: UInt16) raises:
        """The same curve for every key."""
        self.s.curves.set_all(make(points, runs))

    def remove_curve(mut self, key: String):
        """Takes the own curve of `key` out."""
        _ = self.s.curves.remove_curve(WorkKey.new("load", key))

    def set_life(mut self, key: String, minutes: UInt32):
        """The P90 of the wall minutes the runs of `key` lasted."""
        self.s.curves.set_life(WorkKey.new("load", key), minutes)

    def set_life_all(mut self, minutes: UInt32):
        """The same P90 of wall minutes for every key."""
        self.s.curves.set_life_all(minutes)


def _ones() -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(32):
        out.append(1)
    return out^


@fieldwise_init
struct LeaseAge(Copyable, Movable):
    """A lease and its age, in whole minutes on the agent's clock."""

    var lease: LeaseId
    var age: UInt32


def node() -> Resources:
    """A 100-core worker with 64 GiB: the CPU limit is 110 cores."""
    return Resources.new(100_000, 64 * GIB)


def cluster(config: LoadConfig) raises -> Rig:
    """A worker `a` that has measured (a baseline and a window), and the curves
    it is given."""
    return cluster_on(config, node())


def cluster_on(config: LoadConfig, capacity: Resources) raises -> Rig:
    """As `cluster`, with a worker of `capacity`."""
    var r = Rig(config)
    r.up("a", capacity)
    r.set_clock("a", HOUR)
    r.baseline("a")
    r.window("a", 0, 0, List[LeaseId]())
    return r^


def ahead(r: Rig, minutes: UInt32) raises -> Charge:
    """The cores and memory `a` is charged `minutes` minutes ahead."""
    var got = charged_ahead(r.s, w("a"), minutes)
    assert_true(Bool(got))
    return got.value()


def place(mut r: Rig, key: String, hint: Prediction) raises -> StartLease:
    """Places one action of `key` predicted at `hint` on the worker; its
    start."""
    _ = r.keyed(key, 1_000, 8 * GIB, hint)
    var started = r.tick()
    assert_equal(len(started), 1)
    return started[0].copy()


def holding_busy_at(busy: Int, minutes: Int) raises -> Rig:
    """A worker holding one lease `first`, covered at age 0, whose curve is
    quiet (10 cores) except for 90 cores at `busy`; it is predicted at 20 cores
    (a floor of 15)."""
    var r = cluster(LoadConfig())
    r.set_curve("first", quiet_busy_at(busy, minutes), 5)
    var first = place(r, "first", warm(20_000, GIB))
    var covered = List[LeaseId]()
    covered.append(first.lease)
    var ages = List[LeaseAge]()
    ages.append(LeaseAge(first.lease, 0))
    r.window_clocked("a", 5_000, GIB, covered, ages, List[LeaseMinute]())
    return r^


def busy_pair(config: LoadConfig, p_bar: UInt64) raises -> Tuple[Rig, Int]:
    """The cores and memory of the first lease are charged by the curve below;
    the second is predicted at `p_bar`."""
    var r = cluster(config)
    var early = List[UInt32]()
    var late = List[UInt32]()
    for _ in range(20):
        early.append(10_000)
        late.append(10_000)
    early[5] = 60_000
    late[12] = 60_000
    r.set_curve("early", flat_ws(early, GIB), 5)
    r.set_curve("late", flat_ws(late, GIB), 5)
    # Not covered yet: the first lease carries its charge whole.
    _ = r.keyed("early", 1_000, 8 * GIB, warm(p_bar, GIB))
    _ = r.keyed("late", 1_000, 8 * GIB, warm(p_bar, GIB))
    var placed = len(r.tick())
    return (r^, placed)
