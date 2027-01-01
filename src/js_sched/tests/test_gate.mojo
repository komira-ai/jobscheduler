# =============================================================================
# test_gate.mojo: what the backfill gate keeps for an operation, and when it lets
# go of it.
#
# The port of the `#[cfg(test)] mod tests` of crates/js-sched/src/scheduler/gate.rs:
# the tests a_forgotten_operation_leaves_no_set,
# a_forgotten_operation_leaves_no_judged_map,
# a_forgotten_operation_leaves_no_memory_judged_set and
# the_set_holds_across_a_requeue_and_goes_at_retirement.
#
# Differences from the Rust tests:
# - The scheduler's functions are free functions of `js_sched.scheduler.*`; the
#   gate's maps are read with `only_of`, `judged_of` and `memory_judged_of`.
#
# Catches: a set kept for an operation forgotten as queued (a later operation
# given the same id would be held to it, and the table grows for ever); a
# judged-CPU map or a judged-memory set kept the same way; a set dropped when
# the operation's lease is undone (it would then be placed anywhere), and a set
# kept after the operation finished and retired.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, node_caps_from_report
from js_sched.harness import feed
from js_sched.input import DaemonInstance, Event, Request
from js_sched.ordered import OrderedMap
from js_sched.scheduler.core import FINISHED_RETENTION_NS, Scheduler
from js_sched.scheduler.gate_ops import (
    place_only_on,
    set_cpu_judged,
    set_memory_judged,
)
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.ids import unplace
from js_sched.scheduler.view import leases_on, next_operation, state
from js_sched.state import OpState
from js_types.sched import (
    Failure,
    FarmTime,
    LeaseId,
    LeaseKind,
    OperationId,
    Outcome,
    Qos,
    Resources,
    WaiterId,
    WorkKey,
    WorkerId,
)


def _at(ms: UInt64) -> FarmTime:
    return FarmTime.from_millis(ms)


def _queued(mut s: Scheduler) raises -> OperationId:
    """Gives `s` the worker `a` of 8 cores and 16 GiB, and queues one action;
    answers its operation."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("drivers"), String("container")))
    entries.append(CapEntry(String("cpus"), String("8")))
    entries.append(CapEntry(String("mem_gib"), String("16")))
    var caps = node_caps_from_report(entries)
    _ = feed(
        s,
        _at(0),
        Event.WorkerUp(
            WorkerId.new("a"),
            DaemonInstance.new("a"),
            False,
            Resources.new(8_000, UInt64(16) << 30),
            caps^,
        ),
    )
    var operation = next_operation(s)
    var request = Request.new(
        WorkKey.new("gate", "one"), LeaseKind.Action, Resources.new(1_000, UInt64(1) << 30)
    )
    request.qos = Qos.Ci()
    request.do_not_cache = True
    _ = feed(s, _at(0), Event.Submit(WaiterId(value=1), request^))
    return operation


def _leased_on_a(s: Scheduler, op: OperationId) raises -> LeaseId:
    """The one lease `a` holds, which must be `op`'s, committed."""
    var held = leases_on(s, WorkerId.new("a"))
    assert_equal(len(held), 1)
    var leased = OpState.Leased(held[0], WorkerId.new("a"), committed=True)
    assert_true(state(s, op).value() == leased)
    return held[0]


def _only_a() -> List[WorkerId]:
    var out = List[WorkerId]()
    out.append(WorkerId.new("a"))
    return out^


def _is_only_a(set: Optional[List[WorkerId]]) -> Bool:
    return Bool(set) and len(set.value()) == 1 and set.value()[0] == WorkerId.new("a")


def test_a_forgotten_operation_leaves_no_set() raises:
    var s = Scheduler(1)
    var op = _queued(s)
    place_only_on(s, op, _only_a())
    assert_true(_is_only_a(s.backfill.only_of(op)))
    assert_true(Bool(forget_queued(s, op)))
    assert_false(Bool(s.backfill.only_of(op)))


def test_a_forgotten_operation_leaves_no_judged_map() raises:
    var s = Scheduler(1)
    var op = _queued(s)
    var figures = OrderedMap[WorkerId, UInt64]()
    figures.insert(WorkerId.new("a"), 1_000)
    set_cpu_judged(s, op, figures^)
    var judged = s.backfill.judged_of(op)
    assert_true(Bool(judged))
    assert_equal(len(judged.value()), 1)
    assert_true(Bool(forget_queued(s, op)))
    assert_false(Bool(s.backfill.judged_of(op)))


def test_a_forgotten_operation_leaves_no_memory_judged_set() raises:
    var s = Scheduler(1)
    var op = _queued(s)
    set_memory_judged(s, op, _only_a())
    assert_true(_is_only_a(s.backfill.memory_judged_of(op)))
    assert_true(Bool(forget_queued(s, op)))
    assert_false(Bool(s.backfill.memory_judged_of(op)))


def test_the_set_holds_across_a_requeue_and_goes_at_retirement() raises:
    var s = Scheduler(1)
    var op = _queued(s)
    place_only_on(s, op, _only_a())
    _ = feed(s, _at(1), Event.Tick())
    var lease = _leased_on_a(s, op)
    var undone = unplace(s, lease)
    assert_true(Bool(undone) and undone.value() == op)
    assert_true(state(s, op).value() == OpState.Queued())
    assert_true(_is_only_a(s.backfill.only_of(op)))
    _ = feed(s, _at(2), Event.Tick())
    lease = _leased_on_a(s, op)
    _ = feed(s, _at(3), Event.Report(op, lease, Outcome.Failed(Failure.Timeout())))
    var retired = _at(3).saturating_add(FINISHED_RETENTION_NS)
    _ = feed(s, retired, Event.Tick())
    assert_false(Bool(state(s, op)))
    assert_false(Bool(s.backfill.only_of(op)))


def main() raises:
    test_a_forgotten_operation_leaves_no_set()
    test_a_forgotten_operation_leaves_no_judged_map()
    test_a_forgotten_operation_leaves_no_memory_judged_set()
    test_the_set_holds_across_a_requeue_and_goes_at_retirement()
    print("test_gate: PASS")
