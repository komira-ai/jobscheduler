# =============================================================================
# testing_memory.mojo: the rig of the memory-kill tests (`test_memory_climb`,
# `test_memory_kills`): a scheduler for term 1 that records requeues, with a
# clock the test moves, every commit fed straight back as the single-node server
# does.
#
# The port of the helpers of crates/js-sched/tests/memory.rs. Test-support code:
# nothing outside the tests reads it.
#
# Differences from Rust: `both_rules!` is `for rule in rules()` in each test
# (see `js_sched.testing_whole`); the `Farm` takes the rule it runs under;
# outcomes are built by `oom()`, `pressure()` and `ok()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_sched.admission.config import LoadConfig
from js_sched.harness import feed
from js_sched.input import DaemonInstance, Event, Request
from js_sched.requeue import RequeueReason
from js_sched.scheduler.core import Scheduler, recording_requeues, take_requeues, with_load_config
from js_sched.scheduler.memory import memory_runs
from js_sched.testing_whole import done_ref, w, work_key
from js_types.sched.usage import NodeLoad
from js_types.sched import (
    Effect,
    Failure,
    FarmTime,
    LeaseKind,
    LeaseId,
    MemoryKill,
    MemoryRun,
    Outcome,
    Qos,
    Resources,
    StartLease,
    WaiterId,
    WorkKey,
)

comptime GIB: UInt64 = 1 << 30


def key(n: UInt8) -> WorkKey:
    """The key of action `n`."""
    return work_key(n)


def oom() -> Outcome:
    """The own-limit memory kill."""
    return Outcome.Failed(Failure.OutOfMemory())


def pressure() -> Outcome:
    """The busy node's memory kill."""
    return Outcome.Failed(Failure.NodeMemoryPressure())


def ok() -> Outcome:
    """A finished action."""
    return Outcome.Completed(done_ref())


def request(n: UInt8, memory: UInt64) raises -> Request:
    """Action `n`: one core and `memory` bytes, on Linux."""
    var r = Request.new(key(n), LeaseKind.Action, Resources.new(1_000, memory))
    r.qos = Qos.Ci()
    var platform = List[CapEntry]()
    platform.append(CapEntry(String("OSFamily"), String("linux")))
    r.needs = request_from_platform(platform)
    return r^


def _report(arch: String, os: String) -> List[CapEntry]:
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), arch))
    entries.append(CapEntry(String("os"), os))
    return entries^


def _drivers(a: String, b: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    if b != "":
        out.append(b)
    return out^


def linux() raises -> NodeCaps:
    """A Linux node."""
    return node_caps_from_report(_report("x86_64", "linux")).with_drivers(_drivers("container"))


def whole() raises -> NodeCaps:
    """A Linux node that also serves whole-machine leases."""
    return node_caps_from_report(_report("x86_64", "linux")).with_drivers(
        _drivers("container", "native-whole-machine")
    )


def whole_only() raises -> NodeCaps:
    """A Linux node that serves whole-machine leases alone."""
    return node_caps_from_report(_report("x86_64", "linux")).with_drivers(
        _drivers("native-whole-machine")
    )


def mac() raises -> NodeCaps:
    """A Mac node."""
    return node_caps_from_report(_report("arm64", "macos")).with_drivers(_drivers("native"))


def own(worker: String, booked_gib: UInt64, cap_gib: UInt64) -> MemoryRun:
    """A run killed at its own limit of `cap_gib`."""
    return MemoryRun(w(worker), booked_gib * GIB, MemoryKill.OwnLimit(cap_gib * GIB))


def busy_run(worker: String, booked_gib: UInt64) -> MemoryRun:
    """A run killed by its node's memory pressure."""
    return MemoryRun(w(worker), booked_gib * GIB, MemoryKill.NodePressure())


def oom_reason(booked_gib: UInt64, raised_gib: UInt64) -> RequeueReason:
    """The requeue of an own-limit kill raised from `booked_gib` to `raised_gib`."""
    return RequeueReason.OutOfMemory(booked=booked_gib * GIB, raised=raised_gib * GIB)


def same_reasons(got: List[RequeueReason], want: List[RequeueReason]) -> Bool:
    """Whether the two lists hold equal reasons in order."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if not (got[i] == want[i]):
            return False
    return True


def same_runs(got: Optional[List[MemoryRun]], want: List[MemoryRun]) -> Bool:
    """Whether `got` is a list equal to `want`."""
    if not got:
        return False
    var runs = got.value().copy()
    if len(runs) != len(want):
        return False
    for i in range(len(runs)):
        if not (runs[i] == want[i]):
            return False
    return True


def is_floor(got: Optional[UInt64], want: Optional[UInt64]) -> Bool:
    """Whether the two optional asks are equal."""
    if Bool(got) != Bool(want):
        return False
    return not Bool(got) or got.value() == want.value()


struct Farm(Movable):
    """A scheduler for term 1 that records requeues, with a clock the test moves.
    Every commit is fed straight back, as the single-node server does."""

    var s: Scheduler
    var now: FarmTime

    def __init__(out self, rule: LoadConfig):
        self.s = Scheduler(1)
        with_load_config(self.s, rule.copy())
        recording_requeues(self.s)
        self.now = FarmTime.from_millis(0)

    def at_secs(mut self, secs: UInt64):
        self.now = FarmTime.from_millis(secs * 1_000)

    def feed(mut self, var event: Event) -> List[Effect]:
        """Feeds `event`, then every commit it asks for, and returns the other
        effects."""
        return feed(self.s, self.now, event^)

    def up(mut self, name: String, var capacity: Resources, var caps: NodeCaps) raises:
        """Registers `name` with `capacity` and `caps`."""
        var event = Event.WorkerUp(w(name), DaemonInstance.new(name), False, capacity^, caps^)
        assert_equal(len(self.feed(event^)), 0)

    def node(mut self, name: String, memory_gib: UInt64, var caps: NodeCaps) raises:
        """Registers `name` with 8 cores and `memory_gib` GiB."""
        self.up(name, Resources.new(8_000, memory_gib * GIB), caps^)

    def heartbeat(mut self, name: String, running: List[StartLease]) raises:
        var leases = List[LeaseId]()
        for r in running:
            leases.append(r.lease)
        var event = Event.Heartbeat(w(name), leases^, Optional[NodeLoad]())
        assert_equal(len(self.feed(event^)), 0)

    def submit(mut self, waiter: UInt64, var request: Request) -> List[Effect]:
        return self.feed(Event.Submit(WaiterId(waiter), request^))

    def start(mut self) raises -> StartLease:
        """A placement round, which must start exactly one lease."""
        var effects = self.feed(Event.Tick())
        var found = List[StartLease]()
        for e in effects:
            if e.is_start():
                found.append(e.start.value().copy())
        assert_equal(len(found), 1, "want one Start")
        return found[0].copy()

    def end(mut self, start: StartLease, var outcome: Outcome) -> List[Effect]:
        """`start`'s lease ends with `outcome`; the effects, and those of a
        placement round."""
        var effects = self.feed(Event.Report(start.operation, start.lease, outcome^))
        for e in self.feed(Event.Tick()):
            effects.append(e.copy())
        return effects^

    def killed(mut self, start: StartLease, var outcome: Outcome) raises -> StartLease:
        """`start`'s lease is killed for memory as `outcome` says, and the
        operation runs again: the next `Start`, which is for the same operation."""
        var effects = self.end(start, outcome^)
        for e in effects:
            assert_false(e.is_answer(), "answered after the kill")
        var next = Optional[StartLease]()
        for e in effects:
            if e.is_start() and not next:
                next = Optional[StartLease](e.start.value().copy())
        assert_true(Bool(next), "no rerun after the kill")
        var again = next.value().copy()
        assert_true(again.operation == start.operation)
        assert_false(again.lease == start.lease)
        return again^

    def finishes(mut self, start: StartLease, var outcome: Outcome) raises:
        """`start`'s lease ends with `outcome`, which must finish its operation
        with it."""
        var wanted = outcome.copy()
        var effects = self.end(start, outcome^)
        var answers = List[Outcome]()
        for e in effects:
            if e.is_answer():
                var answer = e.answer.value().copy()
                assert_true(answer.operation == start.operation)
                answers.append(answer.outcome.copy())
            assert_false(e.is_start(), "a rerun after the final outcome")
        assert_equal(len(answers), 1, "want one answer")
        assert_true(answers[0] == wanted)

    def requeues(mut self) -> List[RequeueReason]:
        var out = List[RequeueReason]()
        for r in take_requeues(self.s):
            out.append(r.reason)
        return out^


def runs_of(*items: MemoryRun) -> List[MemoryRun]:
    """The memory runs `items`, in order."""
    var out = List[MemoryRun]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def reasons_of(*items: RequeueReason) -> List[RequeueReason]:
    """The requeue reasons `items`, in order."""
    var out = List[RequeueReason]()
    for i in range(len(items)):
        out.append(items[i])
    return out^
