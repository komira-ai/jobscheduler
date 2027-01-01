# =============================================================================
# testing_place.mojo: what the tests of admission by load at placement share:
# a worker of 8 cores, where each start went, the scheduler with two workers
# and a blocked head, and a scheduler rebuilt from the grants of another.
#
# The port of the helpers of crates/js-sched/tests/admission_place.rs (`node`,
# `on`, `place_on`, `config`, `where_one_more_goes`, `nine_big`, `Blocked`,
# `placed_with_grants`, `restarted`), on the rig of `testing_load`.
#
# Differences from the Rust helpers:
# - `on` is `on_workers` and writes the worker of each start as a list;
# - what the Rust helpers assert with `assert_eq!` is checked by `assert_on`,
#   `assert_on_n`, `assert_hold` and `assert_no_hold`, which raise;
# - the pair `(Scheduler, Vec<LeaseGrant>)` is `Placed`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import LoadCounters, Prediction
from js_sched.harness import feed
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.scheduler.machine import apply
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.scheduler.view import head_hold, load_counters, request, set_cost
from js_sched.testing import lease_grant_of, is_lease_commit, request_kind
from js_sched.testing_load import GIB, Rig, caps, leases, w, warm
from js_types.sched import (
    FarmTime,
    FencePolicy,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    OperationId,
    Outcome,
    Resources,
    ResultRef,
    StartLease,
    WaiterId,
    WorkKey,
)
from js_types.sched.usage import LeaseCost


def node() -> Resources:
    """A worker of 8 cores and 32 GiB."""
    return Resources.new(8_000, 32 * GIB)


def config(mode: PlacementLoad) -> LoadConfig:
    """The default settings with the placement `mode`."""
    var c = LoadConfig()
    c.mode = mode
    return c^


def hint(p: Prediction) -> Optional[Prediction]:
    """`p` as the optional prediction `Rig.action` takes."""
    return Optional[Prediction](p)


def on_workers(starts: List[StartLease]) -> List[String]:
    """The worker each start went to, in order."""
    var out = List[String]()
    for s in starts:
        out.append(s.worker.as_str())
    return out^


def assert_on(starts: List[StartLease], *names: String) raises:
    """Checks that the starts went to exactly `names`, in order."""
    var got = on_workers(starts)
    assert_equal(len(got), len(names))
    for i in range(len(names)):
        assert_equal(got[i], names[i])


def assert_on_n(starts: List[StartLease], name: String, count: Int) raises:
    """Checks that there are `count` starts and all went to `name`."""
    var got = on_workers(starts)
    assert_equal(len(got), count)
    for g in got:
        assert_equal(g, name)


def assert_hold(r: Rig, op: OperationId, name: String) raises:
    """Checks that the blocked head `op` holds the worker `name`."""
    var h = head_hold(r.s, op)
    assert_true(Bool(h))
    assert_equal(h.value().as_str(), name)


def assert_no_hold(r: Rig, op: OperationId) raises:
    """Checks that `op` holds no worker as a blocked head."""
    assert_true(not Bool(head_hold(r.s, op)))


def place_on(
    mut r: Rig,
    worker: String,
    others: List[String],
    count: UInt64,
    cpu_millis: UInt64,
) raises:
    """Places `count` actions of `cpu_millis` on `worker` alone, by cordoning
    `others` for the round: the score packs onto the fitter worker, so a setup
    that wants a worker loaded says which."""
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))
    for _ in range(Int(count)):
        _ = r.action(cpu_millis, 4 * GIB, hint(warm(cpu_millis, 0)))
    var starts = r.tick()
    assert_on_n(starts, worker, Int(count))
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))


def names(*list: String) -> List[String]:
    """The names given, as a list."""
    var out = List[String]()
    for n in list:
        out.append(n)
    return out^


def where_one_more_goes(
    mode: PlacementLoad, memory: UInt64, pack_limit_permille: UInt32
) raises -> String:
    """Worker `b` holds four leases booked at a core each and measured at 1000 m;
    worker `a` holds one booked at a quarter core and measured at 6000 m (its
    lease is not the only thing on it). Every lease books `memory` bytes. Where
    one more action goes under `mode`, with the pack limit at
    `pack_limit_permille`."""
    var c = config(mode)
    c.pack_limit_permille = pack_limit_permille
    var r = Rig(c)
    r.up("b", node())
    for _ in range(4):
        _ = r.action(1_000, memory, hint(warm(250, 0)))
    var b_held = leases(r.tick())
    r.up("a", node())
    _ = r.action(250, memory, hint(warm(250, 0)))
    var a_held = leases(r.tick())
    assert_equal(len(a_held), 1)
    assert_equal(len(b_held), 4)
    r.window("a", 0, 0, a_held)
    r.window("a", 6_000, 0, a_held)
    r.window("b", 0, 0, b_held)
    r.window("b", 1_000, 0, b_held)
    _ = r.action(250, memory, hint(warm(250, 0)))
    return r.tick()[0].worker.as_str()


struct NineBig(Movable):
    """What nine actions, each booking a quarter core and predicted at 4 GiB,
    do on one 32 GiB worker."""

    # The operation, the lease and the worker of each start, in order.
    var operations: List[OperationId]
    var leases: List[LeaseId]
    var workers: List[String]
    # The counters afterwards.
    var counters: LoadCounters

    def __init__(out self, mode: PlacementLoad) raises:
        """Runs the nine actions under `mode`."""
        var r = Rig(config(mode))
        r.up("a", node())
        for _ in range(9):
            _ = r.action(250, 8 * GIB, hint(warm(250, 4 * GIB)))
        var starts = r.tick()
        self.operations = List[OperationId]()
        self.leases = List[LeaseId]()
        self.workers = List[String]()
        for s in starts:
            self.operations.append(s.operation)
            self.leases.append(s.lease)
            self.workers.append(s.worker.as_str())
        self.counters = load_counters(r.s)


struct Blocked(Movable):
    """Two 8-core workers `a` and `b`, each holding four leases predicted at a
    core (charged by prediction: no readings), and a head of 6 cores queued
    ahead of a stream of small actions."""

    var r: Rig
    var held_a: List[LeaseId]
    var held_b: List[LeaseId]

    def __init__(out self) raises:
        """The two workers with their leases."""
        self.r = Rig.on()
        self.r.up("a", node())
        self.r.up("b", node())
        self.r.baseline("a")
        self.r.baseline("b")
        place_on(self.r, "a", names("b"), 4, 1_000)
        place_on(self.r, "b", names("a"), 4, 1_000)
        self.held_a = self.r.held("a")
        self.held_b = self.r.held("b")

    def head(mut self) -> OperationId:
        """Queues the head of 6 cores."""
        return self.r.action(6_000, 4 * GIB, hint(warm(6_000, 0)))

    def smalls(mut self, count: UInt64) -> List[StartLease]:
        """Queues `count` small actions and runs a round a second on."""
        for _ in range(Int(count)):
            _ = self.r.action(500, 4 * GIB, hint(warm(500, 0)))
        return self.r.round(1_000)

    def end(mut self, held: List[LeaseId]):
        """Ends every lease `held` names. Operations were submitted in order and
        leases granted in order, so a lease's sequence is its operation's id."""
        for lease in held:
            var start = StartLease(
                worker=w("a"),
                lease=lease,
                operation=OperationId(value=lease.seq),
                key=WorkKey.new("x", "y"),
                kind=LeaseKind.Action,
                resources=Resources.default(),
                fence=FencePolicy.RunOn,
                device=Optional[String](),
            )
            self.r.end(start, Outcome.Completed(ResultRef.new(ones(), 1)))


def ones() -> List[UInt8]:
    """32 bytes of 1."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(1)
    return out^


def plain_request(class_name: String, n: UInt64, memory: UInt64) -> Request:
    """An action of the key `class_name`/`n` taking a core and `memory` bytes."""
    return request_kind(
        WorkKey.new(class_name, String(n)), LeaseKind.Action, Resources.new(1_000, memory)
    )


def worker_up(mut s: Scheduler, ms: UInt64, name: String, capacity: Resources) raises:
    """Registers a container worker `name` of `capacity` in `s` at `ms`."""
    _ = apply(
        s,
        Input.new(
            FarmTime.from_millis(ms),
            Event.WorkerUp(
                w(name), DaemonInstance.new(name), False, capacity.copy(), caps("container")
            ),
        ),
    )


struct Placed(Movable):
    """A scheduler with `n` actions placed on worker `a` and the grants it
    committed."""

    var s: Scheduler
    var grants: List[LeaseGrant]

    def __init__(out self, n: UInt64) raises:
        """Places `n` actions of a core booked, 8 GiB limit, predicted at
        500 m and 2 GiB."""
        self.grants = List[LeaseGrant]()
        self.s = Scheduler(1)
        with_load_config(self.s, LoadConfig())
        var t = FarmTime.from_millis(0)
        worker_up(self.s, 0, "a", node())
        for i in range(Int(n)):
            var request = plain_request("load", UInt64(i), 8 * GIB)
            _ = apply(self.s, Input.new(t, Event.Submit(WaiterId(value=UInt64(i)), request^)))
            set_cost(self.s, OperationId(value=UInt64(i)), warm(500, 2 * GIB))
        for e in apply(self.s, Input.new(t, Event.Tick())):
            if is_lease_commit(e):
                self.grants.append(lease_grant_of(e))


def restarted(
    s: Scheduler, grants: List[LeaseGrant], keep_cost: Bool
) raises -> Scheduler:
    """Rebuilds a scheduler from `grants` as the state store would hold them,
    whose estimator now predicts something else, and registers worker `a`."""
    var b = Scheduler(2)
    with_load_config(b, LoadConfig())
    var operations = List[Recovered]()
    for g in grants:
        var cost = Optional[LeaseCost]()
        if keep_cost:
            cost = Optional[LeaseCost](g.cost)
        operations.append(
            Recovered(
                g.operation,
                request(s, g.operation).value().copy(),
                WaiterId(value=g.operation.value),
                Optional[RecoveredLease](RecoveredLease(g.lease, g.worker.copy(), cost^)),
                0,
                Optional[Fate](),
            )
        )
    recover(b, 2, OperationId(value=UInt64(len(grants))), 0, operations^)
    for g in grants:
        # The estimator has moved on.
        set_cost(b, g.operation, warm(9_999, 99 * GIB))
    worker_up(b, 1_000, "a", node())
    return b^


def more_started(mut s: Scheduler, seq: UInt64) -> Int:
    """Queues 20 actions of a core booked and 8 GiB limit, predicted at 500 m
    and 2 GiB, whose operations are `seq` on, and runs a round; how many
    started."""
    var t = FarmTime.from_millis(2_000)
    for i in range(20):
        var request = plain_request("more", UInt64(i), 8 * GIB)
        _ = apply(s, Input.new(t, Event.Submit(WaiterId(value=100 + UInt64(i)), request^)))
        set_cost(s, OperationId(value=seq + UInt64(i)), warm(500, 2 * GIB))
    var count = 0
    for e in feed(s, t, Event.Tick()):
        if e.is_start():
            count += 1
    return count
