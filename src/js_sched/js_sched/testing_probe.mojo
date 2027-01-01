# =============================================================================
# testing_probe.mojo: the rig of the probe tests (`Request.pin`): requests, a
# probe of the same shape, and a harness that drives one scheduler through its
# public inputs.
#
# The port of crates/js-sched/tests/probe_rig/mod.rs.
#
# Differences from the Rust code:
# - `Harness.tick` answers a `Ticked` (the grants and every other effect), and
#   `Harness.place` answers the grants;
# - the farm time is `Harness.now`, a `FarmTime`; `Harness.at` takes seconds;
# - `Harness.state` answers the operation's `OpState` by value and fails the test
#   when the operation does not exist.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import NodeCaps
from js_types.sched.usage import NodeLoad
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.probe import ProbeRefusal
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import leases_on, next_operation, state, twin, unservable
from js_sched.state import OpState
from js_sched.testing_rig import linux, repeat_hash, result_of, work_key
from js_sched.unservable import Unservable
from js_types.sched import (
    ControlRecord,
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseKind,
    OperationId,
    Outcome,
    Qos,
    RefusalRecord,
    Resources,
    WaiterId,
    Waiting,
    WorkerId,
)

comptime GIB: UInt64 = 1 << 30


def w(name: String) -> WorkerId:
    """The worker `name`."""
    return WorkerId.new(name)


def secs(s: UInt64) -> FarmTime:
    """Farm time of `s` seconds."""
    return FarmTime.from_millis(s * 1_000)


def request(n: UInt8) -> Request:
    """An ordinary request of one core and one GiB, hermetic and cacheable (so
    joinable)."""
    var r = Request.new(
        work_key(repeat_hash(n), UInt64(n)), LeaseKind.Action, Resources.new(1_000, GIB)
    )
    r.qos = Qos.Ci()
    return r^


def probe(n: UInt8, host: String) -> Request:
    """`request` `n`, pinned to `host`: the same shape, a probe."""
    var r = request(n)
    r.pin = Optional[WorkerId](w(host))
    return r^


struct Ticked(Movable):
    """What a tick proposed: the grants, and every other effect."""

    var grants: List[LeaseGrant]
    var other: List[Effect]

    def __init__(out self):
        self.grants = List[LeaseGrant]()
        self.other = List[Effect]()


struct Harness(Movable):
    """One scheduler driven through its public inputs."""

    var s: Scheduler
    var now: FarmTime
    var next_waiter: UInt64

    def __init__(out self):
        """A scheduler of term 1 at farm time zero."""
        self.s = Scheduler(1)
        self.now = FarmTime.default()
        self.next_waiter = 0

    @staticmethod
    def with_scheduler(var s: Scheduler) -> Self:
        """A harness around `s`, at farm time zero."""
        var h = Self()
        h.s = s^
        return h^

    def at(mut self, s: UInt64):
        """Moves the farm time to `s` seconds."""
        self.now = secs(s)

    def feed(mut self, var event: Event) -> List[Effect]:
        """Applies `event` at the farm time now."""
        return apply(self.s, Input.new(self.now, event^))

    def worker(mut self, name: String) raises:
        """Registers `name` with 4 CPUs and 8 GiB."""
        self.worker_of(name, Resources.new(4_000, 8 * GIB), linux())

    def worker_of(mut self, name: String, var capacity: Resources, var caps: NodeCaps):
        """Registers (or registers again) `name` with `capacity` and `caps`."""
        _ = self.feed(
            Event.WorkerUp(w(name), DaemonInstance.new(name), False, capacity^, caps^)
        )

    def heartbeat(mut self, name: String):
        """Heartbeats `name` with the leases it holds and no load reading."""
        var running = leases_on(self.s, w(name))
        _ = self.feed(Event.Heartbeat(w(name), running^, Optional[NodeLoad]()))

    def submit(mut self, var request: Request) raises -> OperationId:
        """Submits `request`; the operation it is queued as, or the twin it
        joined."""
        var waiter = WaiterId(value=self.next_waiter)
        self.next_waiter += 1
        var joined = twin(self.s, request)
        var next = next_operation(self.s)
        if joined:
            next = joined.value()
        var effects = self.feed(Event.Submit(waiter, request^))
        assert_equal(len(effects), 0)
        return next

    def tick(mut self) -> Ticked:
        """Ticks; the grants proposed, and every other effect."""
        var out = Ticked()
        for e in self.feed(Event.Tick()):
            if e.is_commit() and Bool(e.record.value().lease):
                out.grants.append(e.record.value().lease.value().copy())
            else:
                out.other.append(e.copy())
        return out^

    def place(mut self) -> List[LeaseGrant]:
        """Ticks, commits every grant and reports each started; the grants."""
        var ticked = self.tick()
        var grants = List[LeaseGrant]()
        for g in ticked.grants:
            grants.append(g.copy())
        for g in grants:
            _ = self.feed(Event.Committed(ControlRecord.Lease(g.copy())))
            _ = self.feed(Event.Started(g.operation, g.lease))
        return grants^

    def finish(mut self, grant: LeaseGrant):
        """Reports `grant` done and commits the result."""
        self.report(grant, Outcome.Completed(result_of(200)))

    def report(mut self, grant: LeaseGrant, var outcome: Outcome):
        """Reports `grant`'s run ended with `outcome` and commits what that
        proposes."""
        var proposed = self.feed(Event.Report(grant.operation, grant.lease, outcome^))
        for e in proposed:
            if e.is_commit():
                _ = self.feed(Event.Committed(e.record.value().copy()))

    def cordon(mut self, name: String) raises:
        """Cordons `name`; it answers no effect."""
        assert_equal(len(self.feed(Event.Cordon(w(name)))), 0)

    def state(self, op: OperationId) raises -> OpState:
        """The state of `op`, which must exist."""
        var got = state(self.s, op)
        assert_true(Bool(got))
        return got.value().copy()

    def refused_at_once(mut self, op: OperationId, why: ProbeRefusal) raises:
        """Ticks once and expects exactly the refusal of `op`, proposed in that
        round with the probe reason `why`, its waiters told the reason first.
        Commits it."""
        var ticked = self.tick()
        assert_equal(len(ticked.grants), 0)
        var text = String(why)
        assert_equal(len(ticked.other), 2)
        assert_true(
            ticked.other[0]
            == Effect.Waiting(Waiting(operation=op, reason=Optional[String](text)))
        )
        var refusal = ControlRecord.Refusal(RefusalRecord(operation=op, reason=text))
        assert_true(ticked.other[1] == Effect.Commit(refusal.copy()))
        var cause = unservable(self.s, op)
        assert_true(Bool(cause))
        assert_true(cause.value() == Unservable.Probe(why.copy()))
        var answered = self.feed(Event.Committed(refusal^))
        assert_equal(len(answered), 1)
        assert_true(answered[0].is_refuse())
        assert_true(answered[0].refusal.value().operation == op)
        var after = self.state(op)
        assert_true(after == OpState.Refused(text))
