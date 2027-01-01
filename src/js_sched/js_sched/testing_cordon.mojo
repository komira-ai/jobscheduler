# =============================================================================
# testing_cordon.mojo: the scheduler harness of the cordon tests.
#
# The port of the `Harness` struct of crates/js-sched/tests/cordon.rs: a
# scheduler with a clock the test moves, workers of 4 cores and 8 GiB, requests
# numbered by the test, and the steps the cordon scenarios repeat. Unlike the
# rig of `testing_load`, it does not feed a commit back by itself: `place`
# commits and starts the grants it takes, and `uncordon` answers the grants the
# uncordon proposes without committing them.
#
# Differences from the Rust code:
# - `at` does not return the harness; a test calls it as a statement.
# - `tick` answers a `CordonTick`, a struct, where Rust answers a tuple.
# - `state` raises where Rust's `expect` panics; every step that expects an
#   effect shape raises where Rust asserts or panics.
# - The request of a digest `n` is `testing.request_of(n)`; `finish` reports the
#   result of the digest (32 bytes 200, size 200) as `testing.ok(100)`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import NodeCaps
from js_sched.input import DaemonInstance, Event, Input
from js_sched.scheduler.core import Scheduler, with_unservable_wait
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import leases_on, state
from js_sched.state import OpState
from js_sched.testing import GIB, linux_caps, ok, request_of
from js_types.sched import (
    ControlRecord,
    Effect,
    FarmTime,
    LeaseGrant,
    OperationId,
    Resources,
    WaiterId,
    WorkerId,
)
from js_types.sched.usage import NodeLoad

comptime TEN_SECONDS_NS: UInt64 = 10_000_000_000


def secs(s: UInt64) -> FarmTime:
    """Farm time `s` seconds in."""
    return FarmTime.from_millis(s * 1_000)


struct CordonTick(Copyable, Movable):
    """What a tick proposed: the lease grants, and every other effect."""

    var grants: List[LeaseGrant]
    var other: List[Effect]

    def __init__(out self):
        self.grants = List[LeaseGrant]()
        self.other = List[Effect]()


struct CordonHarness(Movable):
    """A scheduler for term 1 with a clock the test moves."""

    var s: Scheduler
    var now: FarmTime
    var next_waiter: UInt64

    def __init__(out self):
        """A harness over a new scheduler, at farm time 0."""
        self.s = Scheduler(1)
        self.now = FarmTime.from_millis(0)
        self.next_waiter = 0

    @staticmethod
    def waiting_ten_seconds() -> Self:
        """A harness over a scheduler that refuses unservable work after ten
        seconds."""
        var h = Self()
        with_unservable_wait(h.s, TEN_SECONDS_NS)
        return h^

    def at(mut self, s: UInt64):
        """Moves the clock to `s` seconds."""
        self.now = secs(s)

    def feed(mut self, var event: Event) -> List[Effect]:
        """Applies `event` at the clock's time."""
        return apply(self.s, Input.new(self.now, event^))

    def worker(mut self, name: String) raises:
        """Registers `name` (again) with 4 CPUs and 8 GiB."""
        _ = self.feed(
            Event.WorkerUp(
                WorkerId.new(name),
                DaemonInstance.new(name),
                False,
                Resources.new(4_000, 8 * GIB),
                linux_caps(),
            )
        )

    def submit(mut self, n: UInt8):
        """Submits the request numbered `n` for the next waiter."""
        var waiter = WaiterId(self.next_waiter)
        self.next_waiter += 1
        _ = self.feed(Event.Submit(waiter, request_of(n)))

    def tick(mut self) -> CordonTick:
        """Ticks; the grants proposed, and every other effect."""
        var out = CordonTick()
        for e in self.feed(Event.Tick()):
            if e.is_commit() and e.record.value().is_lease():
                out.grants.append(e.record.value().lease.value().copy())
            else:
                out.other.append(e.copy())
        return out^

    def tick_other(mut self) -> List[Effect]:
        """Ticks; every effect proposed other than a lease grant."""
        var ticked = self.tick()
        return ticked.other.copy()

    def place(mut self) -> List[LeaseGrant]:
        """Ticks, commits every grant and reports each started; the grants."""
        var ticked = self.tick()
        for g in ticked.grants:
            _ = self.feed(Event.Committed(ControlRecord.Lease(g.copy())))
            _ = self.feed(Event.Started(g.operation, g.lease))
        return ticked.grants.copy()

    def finish(mut self, grant: LeaseGrant) raises:
        """Reports `grant` done and commits the result."""
        var proposed = self.feed(Event.Report(grant.operation, grant.lease, ok(100)))
        assert_true(
            len(proposed) == 1 and proposed[0].is_commit(),
            String("report proposed ") + String(len(proposed)) + " effects",
        )
        var record = proposed[0].record.value().copy()
        _ = self.feed(Event.Committed(record^))

    def cordon(mut self, name: String) raises:
        """Cordons `name`; the cordon takes no effect."""
        assert_equal(len(self.feed(Event.Cordon(WorkerId.new(name)))), 0, "a cordon proposed an effect")

    def drain(mut self, name: String, deadline: UInt64) raises:
        """Drains `name` until `deadline` seconds; the drain takes no effect."""
        assert_equal(
            len(self.feed(Event.Drain(WorkerId.new(name), secs(deadline)))), 0, "a drain proposed an effect"
        )

    def uncordon(mut self, name: String) raises -> List[LeaseGrant]:
        """Uncordons `name`; the grants placed at once (waiting reasons cleared
        too)."""
        var grants = List[LeaseGrant]()
        for e in self.feed(Event.Uncordon(WorkerId.new(name))):
            if e.is_commit() and e.record.value().is_lease():
                grants.append(e.record.value().lease.value().copy())
            else:
                assert_true(
                    e.is_waiting() and not e.waiting.value().reason,
                    String("an uncordon proposed ") + String(e),
                )
        return grants^

    def state(self, op: OperationId) raises -> OpState:
        """Where the operation `op` is; raises when the scheduler holds none."""
        var got = state(self.s, op)
        assert_true(Bool(got), "the operation exists")
        return got.take()

    def heartbeat(mut self, name: String) raises:
        """A heartbeat from `name` listing the leases the scheduler holds on
        it."""
        var running = leases_on(self.s, WorkerId.new(name))
        _ = self.feed(Event.Heartbeat(WorkerId.new(name), running^, Optional[NodeLoad]()))
