# =============================================================================
# testing_harness.mojo: a scheduler with a clock the test moves, and the steps
# the scheduler tests repeat.
#
# Not a port of a Rust file: it is the `Harness` struct that
# crates/js-sched/tests/scheduler.rs and session_switch.rs each declare, one
# for both.
#
# Differences from the Rust code:
# - `at_secs` and `at_millis` do not return the harness; a test calls them as
#   a statement before the step.
# - A step that expects an effect shape stops the test with an `Error` where
#   Rust panics.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.scheduler.machine import apply
from js_sched.testing import is_running, linux_caps
from js_sched.scheduler.view import state
from js_types.sched import (
    Answer,
    ControlRecord,
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseId,
    NodePhase,
    Outcome,
    Resources,
    StartLease,
    WaiterId,
    WorkerId,
)
from js_caps import NodeCaps
from js_types.sched.usage import NodeLoad


struct Ticked(Copyable, Movable):
    """What a tick proposed: the grants, and the reasons given to waiting
    operations."""

    var grants: List[LeaseGrant]
    var reasons: List[String]

    def __init__(out self):
        self.grants = List[LeaseGrant]()
        self.reasons = List[String]()


struct Harness(Movable):
    """A scheduler for term 1 with a clock the test moves."""

    var s: Scheduler
    var now: UInt64

    def __init__(out self, var s: Scheduler):
        """A harness over `s`, at farm time 0."""
        self.s = s^
        self.now = 0

    @staticmethod
    def with_config(config: LoadConfig) -> Self:
        """A harness over a scheduler of term 1 that admits as `config` says."""
        var s = Scheduler(1)
        with_load_config(s, config)
        return Self(s^)

    def at_secs(mut self, secs: UInt64):
        """Moves the clock to `secs` seconds."""
        self.now = secs * 1_000

    def at_millis(mut self, millis: UInt64):
        """Moves the clock to `millis` milliseconds."""
        self.now = millis

    def feed(mut self, var event: Event) -> List[Effect]:
        """Applies `event` at the clock's time."""
        return apply(self.s, Input.new(FarmTime.from_millis(self.now), event^))

    def worker(mut self, name: String, cpu_millis: UInt64, memory: UInt64) raises:
        """Registers `name` (again), by one daemon process named after it."""
        self.worker_by(name, name, cpu_millis, memory)

    def worker_by(
        mut self, name: String, instance: String, cpu_millis: UInt64, memory: UInt64
    ) raises:
        """Registers `name` (again), by the daemon process `instance`."""
        self.worker_with(
            name, instance, Resources.new(cpu_millis, memory), linux_caps()
        )

    def worker_with(
        mut self,
        name: String,
        instance: String,
        var capacity: Resources,
        var caps: NodeCaps,
    ) raises:
        """Registers `name` (again) as the daemon process `instance`, with the
        capacity and capabilities given; registering takes no effect."""
        var effects = self.feed(
            Event.WorkerUp(
                WorkerId.new(name),
                DaemonInstance.new(instance),
                False,
                capacity^,
                caps^,
            )
        )
        assert_equal(len(effects), 0)

    def submit(mut self, waiter: UInt64, var request: Request) raises:
        """Submits `request` for `waiter`; no effect is called for."""
        var effects = self.feed(Event.Submit(WaiterId(waiter), request^))
        assert_equal(len(effects), 0)

    def heartbeat(mut self, name: String) raises:
        """A heartbeat from `name` listing nothing running."""
        self.heartbeat_running(name, List[LeaseId]())

    def heartbeat_running(mut self, name: String, running: List[LeaseId]) raises:
        """A heartbeat from `name` listing `running`; it takes no effect."""
        var effects = self.feed(
            Event.Heartbeat(WorkerId.new(name), running.copy(), Optional[NodeLoad]())
        )
        assert_equal(len(effects), 0)

    def phase(mut self, name: String, var phase: NodePhase) -> List[Effect]:
        """A phase report of `name`."""
        return self.feed(Event.Phase(WorkerId.new(name), phase^))

    def tick_full(mut self) raises -> Ticked:
        """Ticks; the grants proposed, and the reasons given to waiting
        operations. Any other effect stops the test."""
        var out = Ticked()
        for effect in self.feed(Event.Tick()):
            if effect.is_commit() and effect.record.value().is_lease():
                out.grants.append(effect.record.value().lease.value().copy())
            elif effect.is_waiting():
                var reason = effect.waiting.value().reason
                if reason:
                    out.reasons.append(reason.value())
            else:
                raise Error(String("a tick proposed ") + String(effect))
        return out^

    def tick(mut self) raises -> List[LeaseGrant]:
        """Ticks and answers the grants proposed. Work queued while no worker is
        live waits with a reason, which is skipped here."""
        var ticked = self.tick_full()
        return ticked.grants.copy()

    def one_grant(mut self) raises -> LeaseGrant:
        """Ticks and answers the one grant it proposes."""
        var grants = self.tick()
        if len(grants) != 1:
            raise Error(String("expected one grant, got ") + String(len(grants)))
        return grants[0].copy()

    def commit(mut self, var record: ControlRecord) -> List[Effect]:
        """Feeds back `record` as committed."""
        return self.feed(Event.Committed(record^))

    def commit_and_start(mut self, grant: LeaseGrant) raises -> StartLease:
        """Commits `grant`, expects exactly its `Start`, and reports it started."""
        var effects = self.commit(ControlRecord.Lease(grant.copy()))
        if len(effects) != 1 or not effects[0].is_start():
            raise Error(String("committing a grant gave ") + String(len(effects)) + " effects")
        var start = effects[0].start.value().copy()
        _ = self.feed(Event.Started(grant.operation, grant.lease))
        return start^

    def report(mut self, grant: LeaseGrant, var outcome: Outcome) -> List[Effect]:
        """A worker's report of `grant`'s end."""
        return self.feed(Event.Report(grant.operation, grant.lease, outcome^))

    def propose(mut self, grant: LeaseGrant, var outcome: Outcome) raises -> ControlRecord:
        """Reports and expects the result proposed for commit."""
        var proposed = self.report(grant, outcome^)
        if len(proposed) != 1 or not proposed[0].is_commit():
            raise Error(String("a report proposed ") + String(len(proposed)) + " effects")
        return proposed[0].record.value().copy()

    def running(self, grant: LeaseGrant) -> Bool:
        """Whether `grant`'s operation is running under some lease."""
        return is_running(state(self.s, grant.operation))

    def finish(mut self, grant: LeaseGrant, var outcome: Outcome) raises -> Answer:
        """Reports, commits the proposed result, and answers it."""
        var record = self.propose(grant, outcome^)
        var answered = self.commit(record^)
        if len(answered) != 1 or not answered[0].is_answer():
            raise Error(String("committing a result gave ") + String(len(answered)) + " effects")
        return answered[0].answer.value().copy()
