# =============================================================================
# testing_whole.mojo: what the whole-node tests share: a scheduler driven by
# farm time, with workers, actions and whole-machine requests. Every time is a
# value fed to the scheduler.
#
# The port of the test rigs crates/js-sched/tests/whole_rig/mod.rs (`Farm`, `up`,
# `request`, `w`, `secs`, `caps`), tests/whole_api/mod.rs (`cfg`, `farm`, `busy`,
# `ask`, `placed`, `waiter`, `restored`, `mark_on`, `ordinary_worker`, `job`,
# `MAX_WALL`, `DAY`), tests/booked/mod.rs (`booked`, and `rules`, the two rules a
# `both_rules!` test runs under) and tests/digest/mod.rs (`work_key`, the key of
# the work a digest of `n` repeated 32 times and size `n` names).
#
# Differences from the Rust rigs:
# - A `Duration` is `UInt64` nanoseconds (`secs`); a farm time is `FarmTime`
#   (`t`, milliseconds).
# - `both_rules!` runs a test body once under each rule from a macro; here a
#   test calls its body for each config `rules()` lists, and the body takes the
#   `LoadConfig` it places under: Rust's thread-local `current()` is that
#   argument.
# - `snapshot` is the Rust `format!("{:?}", scheduler)`: `Scheduler` has no
#   `Debug`, so `scheduler_text` writes the fields a call of the whole-node API
#   could change (the queue, the operations, the leases, the workers' bookings,
#   the marks, waits, bars and holders, the reservations and the walls) as one
#   text, and two texts are equal when those fields are.
# - Rust asserts inside a rig with `assert!`; here the rig raises an `Error`
#   with the same condition's message.
# =============================================================================

from std.testing import assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_caps import Request as Needs
from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import next_operation, reservation
from js_sched.scheduler.whole_api import set_max_wall, set_whole_holder, whole_mark
from js_sched.scheduler.whole_restore import RestoredMark, RestoredWhole
from js_sched.ordered import OrderedMap
from js_sched.whole.bar import Bar
from js_types.sched import (
    ControlRecord,
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    OperationId,
    Outcome,
    Qos,
    ResultRef,
    Resources,
    WaiterId,
    WorkKey,
    WorkerId,
)
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig

comptime GIB: UInt64 = 1 << 30

# The longest the whole-node tests let a lease run, in seconds.
comptime MAX_WALL: UInt64 = 600

# A ceiling no wall time in the whole-node tests reaches: a day, in nanoseconds.
comptime DAY: UInt64 = 86_400 * 1_000_000_000


def capacity() -> Resources:
    """What each test worker offers: 8 cores and 16 GiB."""
    return Resources.new(8_000, 16 * GIB)


def action_size() -> Resources:
    """What an action of `request` asks for: a core and a GiB."""
    return Resources.new(1_000, GIB)


def _hex_digit(d: Int) -> String:
    if d < 10:
        return chr(ord("0") + d)
    return chr(ord("a") + d - 10)


def _hex2(n: UInt8) -> String:
    return _hex_digit(Int(n >> 4)) + _hex_digit(Int(n & 15))


def work_key(n: UInt8) -> WorkKey:
    """The key of the action of the digest `n` repeated 32 times with size `n` on
    the instance `main`: its text form is 64 lowercase hex digits, `/`, the size."""
    var text = String()
    for _ in range(32):
        text += _hex2(n)
    text += "/" + String(Int(n))
    return WorkKey.new("main", text)


def request(n: UInt8, kind: LeaseKind) -> Request:
    """A CI request of the work `n`, of `kind`, asking for `action_size()`."""
    var r = Request.new(work_key(n), kind, action_size())
    r.qos = Qos.Ci()
    return r^


def w(name: String) -> WorkerId:
    """The worker `name`."""
    return WorkerId.new(name)


def secs(n: UInt64) -> UInt64:
    """`n` seconds, in nanoseconds."""
    return n * 1_000_000_000


def t(ms: UInt64) -> FarmTime:
    """The farm time `ms` milliseconds after the epoch."""
    return FarmTime.from_millis(ms)


def caps() raises -> NodeCaps:
    """A Linux x86_64 node running the container and whole-machine drivers."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    return node_caps_from_report(entries).with_drivers(drivers)


def ordinary_caps() raises -> NodeCaps:
    """A Linux x86_64 node running the container driver only."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    var drivers = List[String]()
    drivers.append("container")
    return node_caps_from_report(entries).with_drivers(drivers)


def booked() -> LoadConfig:
    """The settings that place by the booked rule."""
    var config = LoadConfig.default()
    config.mode = PlacementLoad.Off
    return config^


def rules() -> List[LoadConfig]:
    """The rules a test that holds under both runs under: the booked rule, then
    the default load settings."""
    var out = List[LoadConfig]()
    out.append(booked())
    out.append(LoadConfig.default())
    return out^


def up(mut s: Scheduler, at_ms: UInt64, name: String) raises:
    """Registers the worker `name` at farm time `at_ms`."""
    _ = apply(
        s,
        Input.new(
            t(at_ms),
            Event.WorkerUp(
                w(name), DaemonInstance.new(name), False, capacity(), caps()
            ),
        ),
    )


def _check(ok: Bool, what: String) raises:
    assert_true(ok, what)


struct Running(Copyable, Movable):
    """A lease started and not finished, with its worker."""

    var worker: WorkerId
    var lease: LeaseId

    def __init__(out self, var worker: WorkerId, lease: LeaseId):
        """The lease `lease` on `worker`."""
        self.worker = worker^
        self.lease = lease


struct PlacedAt(Copyable, Movable, Equatable):
    """A grant's operation and worker."""

    var operation: OperationId
    var worker: WorkerId

    def __init__(out self, operation: OperationId, var worker: WorkerId):
        """The operation `operation` placed on `worker`."""
        self.operation = operation
        self.worker = worker^

    def __eq__(self, other: Self) -> Bool:
        return self.operation == other.operation and self.worker == other.worker

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def placed(grants: List[LeaseGrant]) -> List[PlacedAt]:
    """Each grant's operation and worker."""
    var out = List[PlacedAt]()
    for grant in grants:
        out.append(PlacedAt(grant.operation, grant.worker.copy()))
    return out^


def placed_is(grants: List[LeaseGrant], operation: OperationId, worker: String) -> Bool:
    """Whether `grants` is one grant, of `operation` on `worker`."""
    return len(grants) == 1 and grants[0].operation == operation and grants[0].worker == w(worker)


struct Farm(Movable):
    """A scheduler and the farm time its next input carries."""

    var s: Scheduler
    var now: UInt64
    var next_n: UInt8
    # The workers registered, for `beat`.
    var workers: List[WorkerId]
    # The leases started and not finished, with their workers.
    var running: List[Running]

    def __init__(out self, var s: Scheduler):
        """A farm of `s` at farm time zero."""
        self.s = s^
        self.now = 0
        self.next_n = 0
        self.workers = List[WorkerId]()
        self.running = List[Running]()

    def feed(mut self, var event: Event) -> List[Effect]:
        """Feeds `event` at the farm time now."""
        return apply(self.s, Input.new(t(self.now), event^))

    def worker(mut self, name: String) raises:
        """Registers `name`, at the farm time now."""
        up(self.s, self.now, name)
        self.workers.append(w(name))

    def at(mut self, ms: UInt64):
        """Moves the farm time to `ms`."""
        self.now = ms

    def beat(mut self):
        """Every worker reports the leases it runs, at the farm time now."""
        var names = self.workers.copy()
        for name in names:
            var running = List[LeaseId]()
            for entry in self.running:
                if entry.worker == name:
                    running.append(entry.lease)
            _ = self.feed(Event.Heartbeat(name.copy(), running^, Optional[NodeLoad]()))

    def advance(mut self, ms: UInt64) -> List[LeaseGrant]:
        """Moves the farm time to `ms` in steps of ten seconds, the workers
        reporting at each, so none is taken for silent; the placement rounds'
        grants."""
        var grants = List[LeaseGrant]()
        while self.now + 10_000 < ms:
            self.now += 10_000
            self.beat()
            for g in self.grants():
                grants.append(g.copy())
        self.now = ms
        self.beat()
        for g in self.grants():
            grants.append(g.copy())
        return grants^

    def lease(mut self, wall_ns: UInt64) raises -> LeaseGrant:
        """Submits an action that may run `wall_ns`, places it and starts it now;
        the grant."""
        return self.lease_after(wall_ns, 0)

    def lease_on(mut self, name: String, wall_ns: UInt64) raises -> LeaseGrant:
        """As `lease`, on the worker `name`: the layout a test sets up does not
        depend on which worker the placement rule would pick."""
        return self.place_on(name, Optional[UInt64](wall_ns))

    def place_on(mut self, name: String, wall_ns: Optional[UInt64]) raises -> LeaseGrant:
        """An action that may run `wall_ns` (empty: no wall time given), placed on
        the worker `name` and started now. The other workers are cordoned for the
        round and uncordoned after it, which places nothing."""
        return self.place_sized_on(name, wall_ns, action_size())

    def place_sized_on(
        mut self, name: String, wall_ns: Optional[UInt64], resources: Resources
    ) raises -> LeaseGrant:
        """As `place_on`, the action asking for `resources`."""
        var others = List[WorkerId]()
        for worker in self.workers:
            if not (worker == w(name)):
                others.append(worker.copy())
        for worker in others:
            _check(len(self.feed(Event.Cordon(worker.copy()))) == 0, "a cordon answers nothing")
        self.next_n += 1
        var operation = next_operation(self.s)
        if wall_ns:
            set_max_wall(self.s, operation, wall_ns.value())
        var r = request(self.next_n, LeaseKind.Action)
        r.resources = resources.copy()
        self.submit(r^)
        var found = self.grants()
        _check(len(found) > 0, "the action is placed")
        var grant = found.pop()
        _check(grant.operation == operation, "the grant is the action's")
        _check(grant.worker == w(name), "the lease is placed on " + name)
        self.start(grant)
        for worker in others:
            var effects = self.feed(Event.Uncordon(worker.copy()))
            for effect in effects:
                _check(effect.is_waiting(), "an uncordon places nothing")
        return grant^

    def lease_after(mut self, wall_ns: UInt64, delay_ms: UInt64) raises -> LeaseGrant:
        """As `lease`, the worker reporting the run started `delay_ms` after the
        grant."""
        self.next_n += 1
        var operation = next_operation(self.s)
        set_max_wall(self.s, operation, wall_ns)
        self.submit(request(self.next_n, LeaseKind.Action))
        var found = self.grants()
        _check(len(found) > 0, "the action is placed")
        var grant = found.pop()
        _check(grant.operation == operation, "the grant is the action's")
        var granted = self.now
        self.now += delay_ms
        self.start(grant)
        self.now = granted
        return grant^

    def whole(mut self) raises -> OperationId:
        """Submits a whole-machine request that fits nowhere and ticks: the
        operation."""
        self.next_n += 1
        var operation = next_operation(self.s)
        self.submit(request(self.next_n, LeaseKind.WholeMachine))
        _check(len(self.grants()) == 0, "no worker is empty")
        return operation

    def submit_whole(mut self, wall_ns: Optional[UInt64]) -> OperationId:
        """Submits a whole-machine request that may run `wall_ns` (empty: no wall
        time given) without ticking: the operation."""
        self.next_n += 1
        var operation = next_operation(self.s)
        if wall_ns:
            set_max_wall(self.s, operation, wall_ns.value())
        self.submit(request(self.next_n, LeaseKind.WholeMachine))
        return operation

    def submit(mut self, var request: Request):
        """Submits `request` for the caller numbered like the request."""
        var waiter = WaiterId(UInt64(Int(self.next_n)))
        _ = self.feed(Event.Submit(waiter, request^))

    def grants(mut self) -> List[LeaseGrant]:
        """Ticks, and the lease grants it proposes."""
        var out = List[LeaseGrant]()
        for effect in self.feed(Event.Tick()):
            if effect.is_commit():
                if effect.record.value().lease:
                    out.append(effect.record.value().lease.value().copy())
        return out^

    def start(mut self, grant: LeaseGrant):
        """Commits `grant` and reports its run started."""
        self.running.append(Running(grant.worker.copy(), grant.lease))
        _ = self.feed(Event.Committed(ControlRecord.Lease(grant.copy())))
        _ = self.feed(Event.Started(grant.operation, grant.lease))

    def finish(mut self, grant: LeaseGrant) raises:
        """Reports `grant`'s run completed, and commits the result."""
        var kept = List[Running]()
        for entry in self.running:
            if not (entry.lease == grant.lease):
                kept.append(Running(entry.worker.copy(), entry.lease))
        self.running = kept^
        var proposed = self.feed(
            Event.Report(grant.operation, grant.lease, Outcome.Completed(done_ref()))
        )
        _check(len(proposed) == 1 and proposed[0].is_commit(), "one result is proposed")
        _ = self.feed(Event.Committed(proposed[0].record.value().copy()))

    def held_for(self, operation: OperationId) -> Optional[WorkerId]:
        """The worker the queued `operation` holds while it waits for it to
        empty."""
        return reservation(self.s, operation)


def done_ref() -> ResultRef:
    """The result of a finished action: the digest of 200 repeated 32 times."""
    var id = List[UInt8]()
    for _ in range(32):
        id.append(200)
    return ResultRef.new(id, 200)


def cfg(drain_after_ms: UInt64, attempts: UInt32) -> WholeNodeConfig:
    """Whole-node settings: a drain deadline of a minute, a back-off of ten
    seconds, and `drain_after_ms` and `attempts` as given."""
    var config = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    config.drain_after_ms = drain_after_ms
    config.drain_deadline_ms = Optional[UInt64](UInt64(60_000))
    config.reserve_backoff_ms = 10_000
    config.max_reserve_attempts = attempts
    return config^


def farm(var config: WholeNodeConfig) -> Farm:
    """A scheduler placing by the booked rule with whole-node settings `config`."""
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, config^)
    return Farm(s^)


def busy(var config: WholeNodeConfig) raises -> Farm:
    """One worker `a` with a lease that may run ten minutes, from farm time
    zero."""
    var f = farm(config^)
    f.worker("a")
    _ = f.lease(secs(MAX_WALL))
    return f^


def ask(mut f: Farm) raises -> OperationId:
    """Submits a whole-machine request with the ten-minute wall time at the
    current farm time and runs a round in which nothing is granted."""
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    _check(len(f.grants()) == 0, "nothing is granted")
    return op


def waiter(f: Farm) -> WaiterId:
    """The caller of the last request `Farm` submitted."""
    return WaiterId(UInt64(Int(f.next_n)))


def restored(operation: OperationId, var mark: Optional[RestoredMark]) -> RestoredWhole:
    """A restored state for `operation` queued at zero, with nothing barred."""
    return RestoredWhole(operation, t(0), OrderedMap[WorkerId, Bar](), mark^)


def mark_on(worker: String) -> RestoredMark:
    """A restored mark on `worker`, made at zero, due at ten minutes, tail
    unknown."""
    return RestoredMark(w(worker), t(0), t(600_000), Optional[FarmTime]())


def ordinary_worker(mut f: Farm, name: String) raises:
    """Registers `name` with no whole-machine driver."""
    _ = f.feed(
        Event.WorkerUp(w(name), DaemonInstance.new(name), False, capacity(), ordinary_caps())
    )
    f.workers.append(w(name))


def job(mut f: Farm, wall_ns: UInt64) raises -> Optional[WorkerId]:
    """Submits an action that may run `wall_ns` at the farm time now and runs a
    round: the worker it was placed on, if it was, its run started."""
    f.next_n += 1
    var operation = next_operation(f.s)
    set_max_wall(f.s, operation, wall_ns)
    f.submit(request(f.next_n, LeaseKind.Action))
    for grant in f.grants():
        if grant.operation == operation:
            f.start(grant)
            return Optional[WorkerId](grant.worker.copy())
    return Optional[WorkerId]()


def _res(r: Resources) -> String:
    return String(r.cpu_millis) + "m/" + String(r.memory_bytes) + "b/" + String(r.gpus) + "g/" + String(r.disk_bytes) + "d"


def _opt_time(at: Optional[FarmTime]) -> String:
    if at:
        return String(at.value().as_millis())
    return "-"


def _workers_text(items: List[WorkerId]) -> String:
    var out = String()
    for item in items:
        out += item.as_str() + ","
    return out^


def scheduler_text(s: Scheduler) -> String:
    """The fields of `s` a call of the whole-node API could change, as one text:
    two schedulers whose texts are equal agree on every one of them."""
    var out = String()
    out += "term " + String(s.term) + " seq " + String(s.next_seq) + " op " + String(s.next_op)
    out += " now " + String(s.now.as_millis()) + "\n"
    for i in range(len(s.ops)):
        ref op = s.ops.value_ref(i)
        out += "op " + String(s.ops.key_at(i)) + " " + String(op.request.key.dedup)
        out += " kind " + String(op.request.kind.name()) + " mem " + String(op.request.resources.memory_bytes)
        out += " state " + String(Int(op.state._tag))
        var holding = op.state.holding()
        if holding:
            out += " " + String(holding.value().lease) + "@" + holding.value().worker.as_str()
            out += " committed " + String(op.state._committed)
        out += " queued_at " + String(op.queued_at.as_millis())
        out += " waiters " + String(len(op.waiters))
        out += " proposed " + String(op.result_proposed) + " gave_up " + String(op.gave_up)
        out += " losses " + String(op.losses) + " not_started " + String(op.not_started)
        out += " farm_runs " + String(len(op.farm_runs)) + " avoid " + _workers_text(op.avoid)
        out += " committed_lease "
        if op.committed_lease:
            out += String(op.committed_lease.value())
        else:
            out += "-"
        out += " key_applied "
        if op.key_applied:
            out += String(op.key_applied.value().base) + "/" + String(op.key_applied.value().applied) + "/" + String(op.key_applied.value().undone)
        else:
            out += "-"
        out += " unservable " + String(Bool(op.unservable)) + "\n"
    out += "queue"
    for key in s.queue:
        out += " " + String(key.id)
    out += "\n"
    for i in range(len(s.held)):
        ref h = s.held.value_ref(i)
        out += "held " + String(s.held.key_at(i)) + " " + String(h.operation) + " " + _res(h.booked)
        out += " granted " + String(h.granted_at.as_millis()) + " started " + _opt_time(h.started_at)
        if h.start_sent:
            out += " sent " + String(h.start_sent.value().at.as_millis()) + "/" + String(h.start_sent.value().session) + "/" + String(h.start_sent.value().process)
        out += "\n"
    for i in range(len(s.workers)):
        ref wk = s.workers.value_ref(i)
        out += "worker " + s.workers.key_at(i).as_str() + " booked " + _res(wk.booked)
        out += " leases " + String(wk.leases) + " whole " + String(wk.whole)
        out += " heard " + String(wk.last_heard.as_millis()) + " ends " + _opt_time(wk.ends_at) + "\n"
    for i in range(len(s.reservations)):
        out += "reserved " + String(s.reservations.key_at(i)) + " " + s.reservations.value_ref(i).as_str() + "\n"
    for i in range(len(s.head_holds)):
        out += "head " + String(s.head_holds.key_at(i)) + " " + s.head_holds.value_ref(i).as_str() + "\n"
    for i in range(len(s.drain.marks)):
        ref m = s.drain.marks.value_ref(i)
        out += "mark " + String(s.drain.marks.key_at(i)) + " " + m.worker.as_str() + " made " + String(m.made.as_millis())
        out += " deadline " + String(m.deadline.as_millis()) + " tail " + _opt_time(m.tail_end) + "\n"
    for i in range(len(s.drain.waits)):
        ref wait = s.drain.waits.value_ref(i)
        var blocked = wait.blocked()
        out += "wait " + String(s.drain.waits.key_at(i)) + " "
        if blocked:
            out += String(blocked.value()) + "\n"
        else:
            out += "last-capable\n"
    for holder in s.drain.holders:
        out += "holder " + String(holder) + "\n"
    for i in range(len(s.drain._bars)):
        ref bars = s.drain._bars.value_ref(i)
        for j in range(len(bars)):
            ref bar = bars.value_ref(j)
            out += "bar " + String(s.drain._bars.key_at(i)) + " " + bars.key_at(j).as_str() + " " + String(Int(bar._tag)) + "/" + String(bar._until.as_millis()) + "\n"
    for i in range(len(s.max_walls)):
        out += "wall " + String(s.max_walls.key_at(i)) + " " + String(s.max_walls.value_ref(i)) + "\n"
    for i in range(len(s.capped_walls)):
        out += "capped " + String(s.capped_walls.key_at(i)) + " " + String(s.capped_walls.value_ref(i)) + "\n"
    for i in range(len(s.size_keys)):
        out += "size_key " + String(s.size_keys.key_at(i)) + " " + String(s.size_keys.value_ref(i)) + "\n"
    out += "finished " + String(len(s.finished)) + " store_down " + String(s.store_down) + "\n"
    return out^


def snapshot(f: Farm) -> String:
    """Everything the scheduler holds that a whole-node call could change, to
    compare before and after a call."""
    return scheduler_text(f.s)


def bar_text(bar: Bar) -> String:
    """A bar as text: its kind and, when it has one, its end in milliseconds."""
    if bar._tag == 0:
        return "Backoff(" + String(bar._until.as_millis()) + ")"
    if bar._tag == 1:
        return "Until(" + String(bar._until.as_millis()) + ")"
    return "ForLife"


def bars_text(bars: OrderedMap[WorkerId, Bar]) -> String:
    """The workers of `bars` in order, each with its bar: `a:Until(30000) b:ForLife`."""
    var out = String()
    for i in range(len(bars)):
        if i > 0:
            out += " "
        out += bars.key_at(i).as_str() + ":" + bar_text(bars.value_ref(i))
    return out^


def times_text(workers: OrderedMap[WorkerId, FarmTime]) -> String:
    """The workers of `workers` in order, each with its time in milliseconds."""
    var out = String()
    for i in range(len(workers)):
        if i > 0:
            out += " "
        out += workers.key_at(i).as_str() + ":" + String(workers.value_ref(i).as_millis())
    return out^


def operations_text(items: List[OperationId]) -> String:
    """The operations as text, space apart."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += " "
        out += String(items[i])
    return out^


def marked(f: Farm, operation: OperationId) -> Optional[WorkerId]:
    """The worker `operation` marks, if it marks one."""
    var mark = whole_mark(f.s, operation)
    if not mark:
        return Optional[WorkerId]()
    return Optional[WorkerId](mark.value().worker.copy())


struct HolderFarm(Movable):
    """The farm of whole_holder.rs: workers `a` and `b`, a lease on each, and
    the grants."""

    var f: Farm
    var grants: List[LeaseGrant]

    def __init__(out self, var f: Farm, var grants: List[LeaseGrant]):
        self.f = f^
        self.grants = grants^


def holder_busy(rule: LoadConfig, max_whole_node: UInt64, holder: String) raises -> HolderFarm:
    """A farm of `a` and `b` under `rule` with whole-node settings of room
    everywhere (`max_whole_node` as given), each running one action that may run
    ten minutes; the action on `holder`, if one is named, a whole holder."""
    var config = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(9)))
    config.max_draining = 9
    config.drain_deadline_ms = Optional[UInt64](UInt64(3_600_000))
    config.max_whole_node = Optional[UInt64](max_whole_node)
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    with_whole_node(s, config^)
    var f = Farm(s^)
    var grants = List[LeaseGrant]()
    var names = List[String]()
    names.append("a")
    names.append("b")
    for name in names:
        f.worker(name)
        var grant = f.lease_on(name, secs(600))
        if holder == name:
            set_whole_holder(f.s, grant.operation)
        grants.append(grant^)
    return HolderFarm(f^, grants^)


def ask_holder(mut f: Farm) raises -> OperationId:
    """Asks for a whole machine that may run ten minutes, ten seconds on, and
    runs a round."""
    _ = f.advance(f.now + 10_000)
    var op = f.submit_whole(Optional[UInt64](secs(600)))
    _check(len(f.grants()) == 0, "no worker is empty")
    return op


def is_booked(rule: LoadConfig) -> Bool:
    """Whether `rule` is the booked rule (`booked()`), the first of `rules()`."""
    return rule.mode == PlacementLoad.Off
