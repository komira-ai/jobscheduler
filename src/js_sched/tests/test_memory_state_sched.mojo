# =============================================================================
# test_memory_state_sched.mojo: the memory state of a scheduler fed a generated
# sequence of submissions and memory kills.
#
# The port of the five tests of crates/js-sched/src/scheduler/memory/tests.rs
# that run a scheduler: `schedulers_fed_one_oom_sequence_hold_equal_memory_states`,
# `sequences_that_differ_in_one_kill_leave_unequal_memory_states`,
# `kills_of_dropped_operations_still_differ`,
# `the_same_kill_of_another_operation_differs` and
# `sequences_that_differ_only_in_raise_order_past_the_bound_are_unequal`. The
# other six are in test_memory_ladder.mojo and test_memory_state.mojo.
#
# Differences from the Rust tests:
# - The generated sequences come from a small seeded generator (`_Rng`, a linear
#   congruential one) where Rust draws them from `js_sim::SimRng`: the tests
#   assert properties of a sequence and of its equality, never a stream, and a
#   sweep that does not reach what it must (full floors, busy-node counts,
#   operations with two kills) fails.
# - The set of actions that held a floor is a sorted list of numbers.
# - `memory.ops == {}` is `len(memory.ops) == 0`, `memory.floors.asks.is_empty()`
#   and `memory.pressure.is_empty()` are the same reads on the ordered maps, and
#   `a.floors == b.floors` and `a.pressure == b.pressure` compare the floors'
#   stamped asks and the pressure counts.
#
# Catches: a memory state that is not a function of the scheduler's inputs; a
# kill that leaves no trace in the memory state's equality; floors or busy-node
# counts left out of it; an operation's kills kept after the scheduler drops it;
# each operation's memory runs left out of it; the order floors were raised in
# left out of it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, node_caps_from_report, request_from_platform
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.ordered import set_insert
from js_sched.scheduler.core import Scheduler, with_finished_retention, with_memory_floors
from js_sched.scheduler.machine import apply
from js_sched.scheduler.memory import memory_floor, memory_state
from js_sched.scheduler.memory_ladder import GIB
from js_types.sched import (
    Effect,
    Failure,
    FarmTime,
    LeaseKind,
    Outcome,
    Qos,
    ResultRef,
    Resources,
    StartLease,
    WaiterId,
    WorkKey,
    WorkerId,
)


def _key(n: UInt8) -> WorkKey:
    return WorkKey.new("main", "work-" + String(Int(n)))


def _oom() -> Outcome:
    return Outcome.Failed(Failure.OutOfMemory())


def _pressure() -> Outcome:
    return Outcome.Failed(Failure.NodeMemoryPressure())


def _done() -> Outcome:
    var id = List[UInt8]()
    for _ in range(32):
        id.append(7)
    return Outcome.Completed(ResultRef.new(id, 1))


struct _Sim(Movable):
    """A scheduler fed one input at a time at farm time zero, every commit fed
    straight back, as the single-node server does; the `Start`s are kept."""

    var s: Scheduler
    var now: FarmTime
    var running: List[StartLease]
    var next_waiter: UInt64

    def __init__(out self, var s: Scheduler) raises:
        self.s = s^
        self.now = FarmTime.default()
        self.running = List[StartLease]()
        self.next_waiter = 0
        var names = List[String]()
        names.append("a")
        names.append("b")
        var gibs = List[UInt64]()
        gibs.append(4)
        gibs.append(16)
        for i in range(2):
            var entries = List[CapEntry]()
            entries.append(CapEntry(String("arch"), String("x86_64")))
            entries.append(CapEntry(String("os"), String("linux")))
            var drivers = List[String]()
            drivers.append("container")
            var caps = node_caps_from_report(entries).with_drivers(drivers)
            self.feed(
                Event.WorkerUp(
                    WorkerId.new(names[i]),
                    DaemonInstance.new(names[i]),
                    False,
                    Resources.new(8_000, gibs[i] * GIB),
                    caps^,
                )
            )

    def feed(mut self, var event: Event):
        var pending = apply(self.s, Input.new(self.now, event^))
        while len(pending) > 0:
            var more = List[Effect]()
            for effect in pending:
                if effect.is_commit():
                    var again = apply(
                        self.s,
                        Input.new(self.now, Event.Committed(effect.record.value().copy())),
                    )
                    for e in again:
                        more.append(e.copy())
                elif effect.is_start():
                    self.running.append(effect.start.value().copy())
            pending = more^

    def submit(mut self, n: UInt8) raises:
        """Submits action `n` at 1 GiB, and runs a placement round."""
        var request = Request.new(_key(n), LeaseKind.Action, Resources.new(1_000, GIB))
        request.qos = Qos.Ci()
        var platform = List[CapEntry]()
        platform.append(CapEntry(String("OSFamily"), String("linux")))
        request.needs = request_from_platform(platform)
        var waiter = WaiterId(self.next_waiter)
        self.next_waiter += 1
        self.feed(Event.Submit(waiter, request^))
        self.feed(Event.Tick())

    def end(mut self, n: UInt8, var outcome: Outcome) raises:
        """The running lease of action `n` ends with `outcome`; then a placement
        round."""
        var at = -1
        for i in range(len(self.running)):
            if self.running[i].key == _key(n):
                at = i
                break
        assert_true(at >= 0, "action n runs")
        self.end_at(at, outcome^)

    def end_at(mut self, at: Int, var outcome: Outcome) raises:
        """The `at`th running lease ends with `outcome`; then a placement round."""
        var start = self.running.pop(at)
        self.feed(Event.Report(start.operation, start.lease, outcome^))
        self.feed(Event.Tick())


def _sim(bound: Int) raises -> _Sim:
    """Nodes `a` (4 GiB) and `b` (16 GiB), and at most `bound` floors. Farm time
    does not move, so no operation is dropped."""
    var s = Scheduler(1)
    with_memory_floors(s, bound)
    return _Sim(s^)


def _dropping(bound: Int) raises -> _Sim:
    """As `_sim`, but each finished operation is dropped at the next input."""
    var s = Scheduler(1)
    with_memory_floors(s, bound)
    with_finished_retention(s, 0)
    return _Sim(s^)


struct _Rng:
    """A seeded generator of the sequences."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed * 2862933555777941757 + 3037000493

    def below(mut self, n: UInt64) -> UInt64:
        self.state = self.state * 6364136223846793005 + 1442695040888963407
        return (self.state >> 33) % n


# One step of a generated sequence: a submission of an action (`kind` 0, `n` the
# action), or the end of the `pick`th running lease (modulo how many run) with an
# outcome (`kind` 1: own-limit kill, 2: busy-node kill, 3: completed).
@fieldwise_init
struct _Step(Copyable, Movable):
    var kind: Int
    var n: UInt8
    var pick: UInt64


def _outcome(step: _Step) -> Outcome:
    if step.kind == 1:
        return _oom()
    if step.kind == 2:
        return _pressure()
    return _done()


def _sequence(seed: UInt64) -> List[_Step]:
    """The sequence `seed` names: submissions of 6 actions, and ends that are
    mostly memory kills of both kinds, with 3 floors kept."""
    var rng = _Rng(seed)
    var out = List[_Step]()
    for _ in range(120):
        var roll = rng.below(5)
        if roll < 2:
            out.append(_Step(0, UInt8(Int(rng.below(6))), 0))
        elif roll == 2:
            out.append(_Step(1, 0, rng.below(64)))
        elif roll == 3:
            out.append(_Step(2, 0, rng.below(64)))
        else:
            out.append(_Step(3, 0, rng.below(64)))
    return out^


def _apply(mut sim: _Sim, step: _Step) raises -> Bool:
    """Applies `step`; an end with nothing running does nothing. Answers whether a
    lease ended."""
    if step.kind == 0:
        sim.submit(step.n)
        return False
    var running = UInt64(len(sim.running))
    if running == 0:
        return False
    var at = Int(step.pick % running)
    sim.end_at(at, _outcome(step))
    return True


def test_schedulers_fed_one_oom_sequence_hold_equal_memory_states() raises:
    var evicted = False
    var pressure = False
    var runs = False
    for seed in range(32):
        var a = _sim(3)
        var b = _sim(3)
        # The actions that held a floor at some step: more than 3 means one was
        # forgotten.
        var floored = List[UInt8]()
        var steps = _sequence(UInt64(seed))
        for step in steps:
            _ = _apply(a, step)
            _ = _apply(b, step)
            assert_true(memory_state(a.s) == memory_state(b.s), "seed " + String(seed))
            for n in range(6):
                if memory_floor(a.s, _key(UInt8(n))):
                    _ = set_insert(floored, UInt8(n))
        var memory = memory_state(a.s)
        if len(floored) > 3:
            evicted = True
        if len(memory.pressure) > 0:
            pressure = True
        for i in range(len(memory.ops)):
            if len(memory.ops.value_ref(i).runs) > 1:
                runs = True
    assert_true(evicted, "no seed raised floors past the bound")
    assert_true(pressure, "no seed had a busy-node kill")
    assert_true(runs, "no seed killed one operation twice")


def test_sequences_that_differ_in_one_kill_leave_unequal_memory_states() raises:
    for seed in range(32):
        var steps = _sequence(UInt64(seed))
        var original = _sim(3)
        var changed = _sim(3)
        var flipped = False
        for step in steps:
            _ = _apply(original, step)
            var first_kill = step.kind == 1 or step.kind == 2
            if first_kill and not flipped:
                flipped = len(changed.running) > 0
                _ = _apply(changed, _Step(3, 0, step.pick))
            else:
                _ = _apply(changed, step)
        assert_true(flipped, "seed " + String(seed) + " has no kill")
        assert_false(memory_state(original.s) == memory_state(changed.s), "seed " + String(seed))


def test_kills_of_dropped_operations_still_differ() raises:
    var quiet = _dropping(3)
    for round in range(2):
        var own_limit = round == 0
        var killed = _dropping(3)
        killed.submit(1)
        if own_limit:
            killed.end(1, _oom())
        else:
            killed.end(1, _pressure())
        killed.end(1, _done())
        # The finished retention is zero: the next input drops the operation.
        killed.feed(Event.Tick())
        var memory = memory_state(killed.s)
        assert_equal(len(memory.ops), 0)
        assert_equal(memory.floors.asks.is_empty(), not own_limit)
        assert_equal(len(memory.pressure) == 0, own_limit)
        assert_false(memory == memory_state(quiet.s))


def _killed(pick: Int) raises -> _Sim:
    var sim = _sim(3)
    # Placement spreads two operations over two nodes: keep `b` out of it.
    sim.feed(Event.Cordon(WorkerId.new("b")))
    sim.submit(1)
    sim.submit(2)
    assert_true(sim.running[0].worker == sim.running[1].worker, "one node")
    sim.end_at(pick, _pressure())
    return sim^


def test_the_same_kill_of_another_operation_differs() raises:
    var first = _killed(0)
    var second = _killed(1)
    var a = memory_state(first.s)
    var b = memory_state(second.s)
    assert_true(a.floors == b.floors)
    assert_equal(len(a.pressure), len(b.pressure))
    for i in range(len(a.pressure)):
        assert_true(a.pressure.key_at(i) == b.pressure.key_at(i))
        assert_equal(a.pressure.value_ref(i), b.pressure.value_ref(i))
    assert_false(a == b)


def _raised_in(first: UInt8, second: UInt8, third: UInt8) raises -> _Sim:
    var sim = _sim(2)
    for n in range(1, 4):
        sim.submit(UInt8(n))
    sim.end(first, _oom())
    sim.end(second, _oom())
    sim.end(third, _oom())
    return sim^


def test_sequences_that_differ_only_in_raise_order_past_the_bound_are_unequal() raises:
    var first = _raised_in(1, 2, 3)
    var second = _raised_in(1, 3, 2)
    for n in range(1, 4):
        var floor = memory_floor(first.s, _key(UInt8(n)))
        assert_true(floor == memory_floor(second.s, _key(UInt8(n))), "action " + String(n))
        if n > 1:
            assert_true(floor.value() == 4 * GIB, "action " + String(n))
        else:
            assert_false(Bool(floor), "action " + String(n))
    var a = memory_state(first.s)
    var b = memory_state(second.s)
    assert_equal(len(a.ops), len(b.ops))
    for i in range(len(a.ops)):
        assert_true(a.ops.key_at(i) == b.ops.key_at(i))
        assert_true(a.ops.value_ref(i) == b.ops.value_ref(i))
    assert_false(a == b)
    first.submit(4)
    first.end(4, _oom())
    second.submit(4)
    second.end(4, _oom())
    assert_false(Bool(memory_floor(first.s, _key(2))))
    assert_true(memory_floor(first.s, _key(3)).value() == 4 * GIB)
    assert_true(memory_floor(second.s, _key(2)).value() == 4 * GIB)
    assert_false(Bool(memory_floor(second.s, _key(3))))


def main() raises:
    test_schedulers_fed_one_oom_sequence_hold_equal_memory_states()
    test_sequences_that_differ_in_one_kill_leave_unequal_memory_states()
    test_kills_of_dropped_operations_still_differ()
    test_the_same_kill_of_another_operation_differs()
    test_sequences_that_differ_only_in_raise_order_past_the_bound_are_unequal()
    print("test_memory_state_sched: PASS")
