# =============================================================================
# test_memory_kills.mojo: memory kills of a scheduler through its public inputs:
# a whole-machine lease's kill, a kill of a lease given up, the bound on floors,
# the floor change handed to the state store, the runs by operation, and the
# switch that turns the climb off.
#
# The port of the last eight tests of crates/js-sched/tests/memory.rs:
# `a_whole_machine_kill_asks_for_a_larger_node`,
# `a_memory_kill_of_a_lease_given_up_changes_nothing`,
# `floors_are_bounded`,
# `a_floor_change_names_the_raise_and_the_forgotten_keys_once`,
# `the_runs_by_operation_list_the_killed_operations_runs_and_no_other`,
# `the_climb_is_on_by_default`,
# `with_the_climb_off_an_own_limit_kill_fails_out_of_memory_and_raises_nothing`
# and `with_the_climb_off_a_node_pressure_kill_still_reruns_at_the_same_booking`.
# The first nine are in test_memory_climb.mojo. The rig is
# `js_sched.testing_memory`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; a floor change is compared
# field by field; `std::mem::replace` of the scheduler is a call on the
# scheduler in place.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.requeue import Requeue, RequeueReason
from js_sched.scheduler.core import (
    Scheduler,
    set_memory_climb,
    with_load_config,
    with_memory_climb,
    with_memory_floors,
)
from js_sched.scheduler.memory import (
    key_floor,
    memory_floor,
    memory_pressure,
    memory_runs,
    memory_state,
    restore_floors,
    set_size_key,
    take_floor_change,
)
from js_sched.scheduler.memory_state import Floor, FloorChange
from js_sched.scheduler.core import take_requeues
from js_sched.scheduler.view import farm_runs, next_operation, state
from js_sched.state import OpState
from js_sched.testing_memory import (
    GIB,
    Farm,
    busy_run,
    is_floor,
    key,
    linux,
    oom,
    oom_reason,
    ok,
    own,
    pressure,
    reasons_of,
    request,
    runs_of,
    same_reasons,
    same_runs,
    whole,
)
from js_sched.testing_whole import rules, w
from js_types.sched import (
    ControlRecord,
    Failure,
    FarmFault,
    FarmRun,
    LeaseKind,
    LostWhy,
    OperationId,
    Outcome,
    ResultRecord,
    StartLease,
)


def _a_whole_machine_kill_asks_for_a_larger_node(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("a-small", 4, whole())
    f.node("b-large", 8, whole())
    var machine = request(1, GIB)
    machine.kind = LeaseKind.WholeMachine
    _ = f.submit(1, machine^)
    var first = f.start()
    assert_true(first.worker == w("a-small"))
    assert_equal(first.resources.memory_bytes, 4 * GIB)
    var second = f.killed(first, oom())
    assert_true(second.worker == w("b-large"))
    assert_true(same_reasons(f.requeues(), reasons_of(oom_reason(4, 8))))
    f.finishes(second, oom())


def _a_memory_kill_of_a_lease_given_up_changes_nothing(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("a", 16, linux())
    _ = f.submit(1, request(1, GIB))
    var first = f.start()
    f.at_secs(60)
    # Nowhere live to run it again: it waits.
    _ = f.feed(Event.Tick())
    var requeued = take_requeues(f.s)
    assert_equal(len(requeued), 1)
    assert_true(
        requeued[0] == Requeue(first.operation, first.lease, w("a"), RequeueReason.Silent)
    )
    var outcomes = List[Outcome]()
    outcomes.append(oom())
    outcomes.append(pressure())
    outcomes.append(Outcome.Failed(Failure.Lost(LostWhy.Fenced)))
    for outcome in outcomes:
        var record = ResultRecord(first.lease, first.operation, outcome.copy())
        var effects = f.feed(Event.Committed(ControlRecord.Result(record^)))
        assert_equal(len(effects), 0)
    assert_true(state(f.s, first.operation).value() == OpState.Queued())
    assert_true(same_runs(memory_runs(f.s, first.operation), runs_of()))
    assert_false(Bool(memory_floor(f.s, key(1))))
    assert_equal(memory_pressure(f.s, w("a")), 0)
    var runs = farm_runs(f.s, first.operation).value().copy()
    assert_equal(len(runs), 1)
    assert_true(runs[0] == FarmRun(w("a"), FarmFault.Lost(LostWhy.Fenced)))
    f.heartbeat("a", List[StartLease]())
    var again = f.start()
    assert_equal(again.resources.memory_bytes, GIB)
    assert_true(again.worker == w("a"))


def _bounded_farm(rule: LoadConfig) raises -> Farm:
    var f = Farm(rule)
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    with_memory_floors(s, 1)
    f.s = s^
    return f^


def _floors_are_bounded(rule: LoadConfig) raises:
    var f = _bounded_farm(rule)
    f.node("a", 16, linux())
    for n in range(1, 3):
        _ = f.submit(UInt64(n), request(UInt8(n), GIB))
        var start = f.start()
        var next = f.killed(start, oom())
        f.finishes(next, ok())
    assert_false(Bool(memory_floor(f.s, key(1))))
    assert_true(is_floor(memory_floor(f.s, key(2)), Optional[UInt64](4 * GIB)))
    _ = f.submit(3, request(1, GIB))
    assert_equal(f.start().resources.memory_bytes, GIB)


def _a_floor_change_names_the_raise_and_the_forgotten_keys_once(rule: LoadConfig) raises:
    var f = _bounded_farm(rule)
    f.node("a", 16, linux())
    var ops = List[OperationId]()
    for n in range(1, 3):
        _ = f.submit(UInt64(n), request(UInt8(n), GIB))
        var start = f.start()
        ops.append(start.operation)
        var next = f.killed(start, oom())
        f.finishes(next, ok())
    var first = take_floor_change(f.s, ops[0])
    # Both kills happened before the first call: key 1 was forgotten, so the
    # change for its operation raises nothing, and reports the forgotten key.
    assert_false(Bool(first.raised))
    assert_equal(len(first.evicted), 1)
    assert_true(first.evicted[0] == key(1))
    var second = take_floor_change(f.s, ops[1])
    assert_true(Bool(second.raised))
    assert_true(second.raised.value() == Floor(key(2), 4 * GIB, 1))
    assert_equal(len(second.evicted), 0)
    assert_true(take_floor_change(f.s, OperationId(99)) == FloorChange())

    var successor = Scheduler(2)
    with_load_config(successor, rule.copy())
    with_memory_floors(successor, 1)
    var floors = List[Floor]()
    floors.append(Floor(key(1), 4 * GIB, 0))
    floors.append(second.raised.value().copy())
    restore_floors(successor, floors^)
    assert_false(Bool(memory_floor(successor, key(1))), "the bound")
    assert_true(is_floor(memory_floor(successor, key(2)), Optional[UInt64](4 * GIB)))
    var forgotten = take_floor_change(successor, OperationId(99))
    assert_equal(len(forgotten.evicted), 1)
    assert_true(forgotten.evicted[0] == key(1))
    assert_false(Bool(forgotten.raised))


def _the_runs_by_operation_list_the_killed_operations_runs_and_no_other(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("a", 64, linux())
    assert_true(memory_state(f.s).runs_by_operation().is_empty())
    assert_equal(len(f.submit(1, request(1, 4 * GIB))), 0)
    var first = f.start()
    _ = f.killed(first, oom())
    assert_equal(len(f.submit(2, request(2, 4 * GIB))), 0)

    var by_operation = memory_state(f.s).runs_by_operation()
    var keys = by_operation.keys()
    assert_equal(len(keys), 1)
    assert_true(keys[0] == first.operation)
    assert_true(same_runs(memory_runs(f.s, first.operation), by_operation.get(first.operation).value().copy()))


def _the_climb_is_on_by_default(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("a-small", 8, linux())
    f.node("b-large", 64, linux())
    var next = next_operation(f.s)
    set_size_key(f.s, next, 7)
    assert_equal(len(f.submit(1, request(1, 4 * GIB))), 0)
    var first = f.start()
    var second = f.killed(first, oom())
    assert_equal(second.resources.memory_bytes, 16 * GIB)
    assert_true(same_reasons(f.requeues(), reasons_of(oom_reason(4, 16))))
    assert_true(is_floor(memory_floor(f.s, key(1)), Optional[UInt64](16 * GIB)))
    assert_true(is_floor(key_floor(f.s, 7), Optional[UInt64](16 * GIB)))
    var on = Scheduler(1)
    with_memory_climb(on, True)
    assert_true(memory_state(on) == memory_state(Scheduler(1)))


def _with_the_climb_off_an_own_limit_kill_fails_out_of_memory_and_raises_nothing(
    rule: LoadConfig,
) raises:
    var f = Farm(rule)
    with_memory_climb(f.s, False)
    f.node("a-small", 8, linux())
    f.node("b-large", 64, linux())
    var next = next_operation(f.s)
    set_size_key(f.s, next, 7)
    assert_equal(len(f.submit(1, request(1, 4 * GIB))), 0)
    var first = f.start()
    assert_equal(first.resources.memory_bytes, 4 * GIB)

    f.finishes(first, oom())
    var op = first.operation
    assert_equal(len(f.requeues()), 0, "a kill with the climb off requeued")
    assert_true(state(f.s, op).value() == OpState.Failed(first.lease, Failure.OutOfMemory()))
    assert_true(same_runs(memory_runs(f.s, op), runs_of(own("a-small", 4, 64))))
    assert_false(Bool(memory_floor(f.s, key(1))))
    assert_false(Bool(key_floor(f.s, 7)))
    assert_true(take_floor_change(f.s, op) == FloorChange())

    # A later submission of the key books what the front asks for.
    _ = f.submit(2, request(1, 4 * GIB))
    assert_equal(f.start().resources.memory_bytes, 4 * GIB)


def _with_the_climb_off_a_node_pressure_kill_still_reruns_at_the_same_booking(
    rule: LoadConfig,
) raises:
    var f = Farm(rule)
    set_memory_climb(f.s, False)
    f.node("busy", 16, linux())
    f.node("other", 16, linux())
    _ = f.submit(1, request(1, 2 * GIB))
    var first = f.start()
    var second = f.killed(first, pressure())
    assert_true(second.resources == first.resources)
    assert_false(second.worker == first.worker, "the rerun avoids the killing node")
    assert_true(same_reasons(f.requeues(), reasons_of(RequeueReason.NodeMemoryPressure)))
    assert_equal(memory_pressure(f.s, first.worker), 1)
    assert_false(Bool(memory_floor(f.s, key(1))))
    assert_true(
        same_runs(
            memory_runs(f.s, first.operation), runs_of(busy_run(String(first.worker.as_str()), 2))
        )
    )
    f.finishes(second, ok())


def test_a_whole_machine_kill_asks_for_a_larger_node() raises:
    for rule in rules():
        _a_whole_machine_kill_asks_for_a_larger_node(rule)


def test_a_memory_kill_of_a_lease_given_up_changes_nothing() raises:
    for rule in rules():
        _a_memory_kill_of_a_lease_given_up_changes_nothing(rule)


def test_floors_are_bounded() raises:
    for rule in rules():
        _floors_are_bounded(rule)


def test_a_floor_change_names_the_raise_and_the_forgotten_keys_once() raises:
    for rule in rules():
        _a_floor_change_names_the_raise_and_the_forgotten_keys_once(rule)


def test_the_runs_by_operation_list_the_killed_operations_runs_and_no_other() raises:
    for rule in rules():
        _the_runs_by_operation_list_the_killed_operations_runs_and_no_other(rule)


def test_the_climb_is_on_by_default() raises:
    for rule in rules():
        _the_climb_is_on_by_default(rule)


def test_with_the_climb_off_an_own_limit_kill_fails_out_of_memory_and_raises_nothing() raises:
    for rule in rules():
        _with_the_climb_off_an_own_limit_kill_fails_out_of_memory_and_raises_nothing(rule)


def test_with_the_climb_off_a_node_pressure_kill_still_reruns_at_the_same_booking() raises:
    for rule in rules():
        _with_the_climb_off_a_node_pressure_kill_still_reruns_at_the_same_booking(rule)


def main() raises:
    test_a_whole_machine_kill_asks_for_a_larger_node()
    test_a_memory_kill_of_a_lease_given_up_changes_nothing()
    test_floors_are_bounded()
    test_a_floor_change_names_the_raise_and_the_forgotten_keys_once()
    test_the_runs_by_operation_list_the_killed_operations_runs_and_no_other()
    test_the_climb_is_on_by_default()
    test_with_the_climb_off_an_own_limit_kill_fails_out_of_memory_and_raises_nothing()
    test_with_the_climb_off_a_node_pressure_kill_still_reruns_at_the_same_booking()
    print("test_memory_kills: PASS")
