# =============================================================================
# test_recover.mojo: a scheduler that takes up the operations a state store
# holds (`recover`): the queue is placed again under the store's term with ids
# that continue, a held lease waits for its worker to register again, and the
# worker's first heartbeat decides it. The first part of
# crates/js-sched/tests/recover.rs; the rest is in test_recover_held.mojo.
#
# The port of the tests `a_recovered_queue_is_placed_under_the_new_term_and_ids_continue`,
# `a_recovered_queue_keeps_its_urgency_and_arrival_order`,
# `a_recovered_operation_is_joined_only_where_a_submission_would_join`,
# `a_recovered_lease_is_kept_until_its_worker_returns`,
# `a_worker_that_does_not_return_in_the_grace_loses_the_lease`,
# `a_returning_worker_that_lists_the_lease_keeps_the_run`,
# `a_returning_worker_that_leaves_the_lease_out_gets_it_requeued_at_once`,
# `only_the_returning_workers_leases_are_booked`,
# `an_exclusive_recovered_lease_keeps_its_node_to_itself`,
# `a_recovered_whole_worker_lease_books_its_whole_node`,
# `a_fate_restores_the_booking_and_the_memory_runs`,
# `a_fate_restores_the_budgets`, `a_fate_is_empty_only_when_every_part_is`,
# `a_fate_without_runs_raises_the_booking_and_holds_no_kills`,
# `an_operation_taken_in_while_running_is_joined_and_the_ids_move_past_it` and
# `an_operation_the_scheduler_holds_is_not_taken_in_again`.
#
# Differences from the Rust tests: the helpers are `js_sched.testing_recover`;
# a `Debug` message of an unexpected effect list is the failed assertion's
# position; the `Fate` of a store row is written field by field.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.fence import LEASE_GRACE_NS
from js_sched.input import Event, Request
from js_sched.requeue import Requeue, RequeueReason
from js_sched.scheduler.core import Scheduler, operations, take_requeues
from js_sched.scheduler.memory import memory_runs, memory_state
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, fate, skip_to, take_in
from js_sched.scheduler.view import (
    booked,
    farm_runs,
    leases_held,
    leases_on,
    load_at,
    next_operation,
    queued as queued_ops,
    queued_len,
    state as op_state,
    twin,
    waiters,
)
from js_sched.state import OpState
from js_sched.testing_recover import (
    TERM,
    at,
    committed_lease,
    feed,
    heartbeat,
    leased,
    node,
    queued,
    recovered,
    request,
    up,
)
from js_sched.testing_whole import GIB
from js_types.sched import (
    ControlRecord,
    Effect,
    Failure,
    FarmFault,
    FarmRun,
    LeaseId,
    LeaseKind,
    LostWhy,
    MemoryKill,
    MemoryRun,
    OperationId,
    Outcome,
    Qos,
    Resources,
    ResultRecord,
    WaiterId,
    WorkerId,
)


def _list(var a: Recovered) -> List[Recovered]:
    var out = List[Recovered]()
    out.append(a^)
    return out^


def _grants(effects: List[Effect]) -> List[Effect]:
    var out = List[Effect]()
    for e in effects:
        if e.is_commit() and e.record.value().is_lease():
            out.append(e.copy())
    return out^


def _has_commit(effects: List[Effect]) -> Bool:
    for e in effects:
        if e.is_commit():
            return True
    return False


def _submit(waiter: UInt64, var r: Request) -> Event:
    return Event.Submit(WaiterId(waiter), r^)


def _queued_state(s: Scheduler, op: UInt64) -> Bool:
    var st = op_state(s, OperationId(op))
    return Bool(st) and st.value() == OpState.Queued()


def test_a_recovered_queue_is_placed_under_the_new_term_and_ids_continue() raises:
    var s = recovered(_list(queued(3, request(3))))
    assert_true(_queued_state(s, 3))
    assert_equal(queued_len(s), 1)
    assert_true(next_operation(s) == OperationId(10))
    up(s, 0, "node-a")
    var effects = feed(s, 0, Event.Tick())
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_commit() and effects[0].record.value().is_lease())
    var grant = effects[0].record.value().lease.value().copy()
    assert_true(grant.lease == LeaseId.new(TERM, 20))
    assert_true(grant.operation == OperationId(3))
    assert_equal(len(feed(s, 0, _submit(99, request(9)))), 0)
    assert_true(_queued_state(s, 10))
    assert_true(next_operation(s) == OperationId(11))


def test_a_recovered_queue_keeps_its_urgency_and_arrival_order() raises:
    var ops = List[Recovered]()
    for n in range(10):
        ops.append(queued(UInt64(n), request(UInt8(n))))
    var urgent = request(10)
    urgent.qos = Qos.Interactive()
    ops.append(queued(10, urgent^))
    var s = recovered(ops^)
    var order = queued_ops(s)
    var expected = List[UInt64]()
    expected.append(10)
    for n in range(10):
        expected.append(UInt64(n))
    assert_equal(len(order), len(expected))
    for i in range(len(order)):
        assert_equal(order[i].value, expected[i])
    up(s, 0, "node-a")
    var effects = feed(s, 0, Event.Tick())
    var granted = _grants(effects)
    var want_ops = List[UInt64]()
    want_ops.append(10)
    want_ops.append(0)
    want_ops.append(1)
    want_ops.append(2)
    var want_seqs = List[UInt64]()
    want_seqs.append(20)
    want_seqs.append(21)
    want_seqs.append(22)
    want_seqs.append(23)
    assert_equal(len(granted), 4)
    for i in range(4):
        var g = granted[i].record.value().lease.value().copy()
        assert_equal(g.operation.value, want_ops[i])
        assert_equal(g.lease.seq, want_seqs[i])


def test_a_recovered_operation_is_joined_only_where_a_submission_would_join() raises:
    var networked = request(4)
    networked.hermetic = False
    var ops = List[Recovered]()
    ops.append(queued(3, request(3)))
    ops.append(queued(4, networked.copy()))
    var s = recovered(ops^)
    assert_equal(len(feed(s, 0, _submit(50, request(3)))), 0)
    var ws = waiters(s, OperationId(3)).value().copy()
    assert_equal(len(ws), 2)
    assert_true(ws[0] == WaiterId(3))
    assert_true(ws[1] == WaiterId(50))
    assert_equal(operations(s), 2)
    assert_equal(len(feed(s, 0, _submit(51, networked^))), 0)
    assert_equal(operations(s), 3)


def test_a_recovered_lease_is_kept_until_its_worker_returns() raises:
    var s = recovered(_list(leased(3, request(3), 5, "node-a")))
    var lease = LeaseId.new(TERM, 5)
    assert_true(committed_lease(op_state(s, OperationId(3))).value() == lease)
    assert_equal(leases_held(s), 1)
    var late = LEASE_GRACE_NS // 1_000_000_000 - 1
    assert_equal(len(feed(s, late, Event.Tick())), 0)
    assert_true(committed_lease(op_state(s, OperationId(3))).value() == lease)
    assert_equal(len(take_requeues(s)), 0)


def test_a_worker_that_does_not_return_in_the_grace_loses_the_lease() raises:
    var s = recovered(_list(leased(3, request(3), 5, "node-a")))
    _ = feed(s, LEASE_GRACE_NS // 1_000_000_000 + 1, Event.Tick())
    assert_true(_queued_state(s, 3))
    var given_up = take_requeues(s)
    assert_equal(len(given_up), 1)
    assert_true(given_up[0].reason == RequeueReason.Silent)
    assert_equal(len(farm_runs(s, OperationId(3)).value()), 1)


def test_a_returning_worker_that_lists_the_lease_keeps_the_run() raises:
    var s = recovered(_list(leased(3, request(3), 5, "node-a")))
    var lease = LeaseId.new(TERM, 5)
    up(s, 5, "node-a")
    var running = List[LeaseId]()
    running.append(lease)
    heartbeat(s, 6, "node-a", running^)
    assert_equal(len(feed(s, 7, Event.Tick())), 0)
    assert_true(committed_lease(op_state(s, OperationId(3))).value() == lease)
    assert_true(booked(s, node("node-a")).value() == Resources.new(1_000, GIB))
    var on = leases_on(s, node("node-a"))
    assert_equal(len(on), 1)
    assert_true(on[0] == lease)
    assert_equal(len(take_requeues(s)), 0)


def test_a_returning_worker_that_leaves_the_lease_out_gets_it_requeued_at_once() raises:
    var s = recovered(_list(leased(3, request(3), 5, "node-a")))
    var lease = LeaseId.new(TERM, 5)
    up(s, 5, "node-a")
    heartbeat(s, 6, "node-a", List[LeaseId]())
    assert_true(_queued_state(s, 3))
    var requeues = take_requeues(s)
    assert_equal(len(requeues), 1)
    assert_true(
        requeues[0]
        == Requeue(OperationId(3), lease, node("node-a"), RequeueReason.Reconnected)
    )
    assert_equal(len(farm_runs(s, OperationId(3)).value()), 0)
    assert_true(booked(s, node("node-a")).value() == Resources.default())


def test_only_the_returning_workers_leases_are_booked() raises:
    var ops = List[Recovered]()
    ops.append(leased(3, request(3), 5, "node-a"))
    ops.append(leased(4, request(4), 6, "node-b"))
    var s = recovered(ops^)
    up(s, 5, "node-a")
    assert_true(booked(s, node("node-a")).value() == Resources.new(1_000, GIB))
    assert_false(Bool(booked(s, node("node-b"))))
    var on = leases_on(s, node("node-a"))
    assert_equal(len(on), 1)
    assert_true(on[0] == LeaseId.new(TERM, 5))
    assert_equal(len(feed(s, 30, Event.Tick())), 0)
    assert_true(Bool(committed_lease(op_state(s, OperationId(4)))))
    _ = feed(s, LEASE_GRACE_NS // 1_000_000_000 + 1, Event.Tick())
    # The second lease was given up (node-b never came back), and its operation is
    # placed again on node-a in the same round; the first is still node-a's.
    var given_up = take_requeues(s)
    assert_equal(len(given_up), 1)
    assert_true(given_up[0].operation == OperationId(4))
    assert_true(given_up[0].worker == node("node-b"))
    assert_true(committed_lease(op_state(s, OperationId(3))).value() == LeaseId.new(TERM, 5))


def test_an_exclusive_recovered_lease_keeps_its_node_to_itself() raises:
    var whole = request(3)
    whole.kind = LeaseKind.WholeMachine
    var host = request(3)
    host.resources = Resources.new(1_000, 8 * GIB)
    for round in range(2):
        var s: Scheduler
        var want: Resources
        if round == 0:
            s = recovered(_list(leased(3, whole.copy(), 5, "node-a")))
            want = Resources.new(4_000, 8 * GIB)
        else:
            s = recovered(_list(leased(3, host.copy(), 5, "node-a")))
            want = Resources.new(1_000, 8 * GIB)
        up(s, 5, "node-a")
        assert_true(booked(s, node("node-a")).value() == want)
        assert_equal(len(feed(s, 5, _submit(99, request(9)))), 0)
        var effects = feed(s, 5, Event.Tick())
        assert_false(_has_commit(effects))


def test_a_recovered_whole_worker_lease_books_its_whole_node() raises:
    var held = request(3)
    held.whole_worker = True
    held.pin = Optional[WorkerId]()
    held.resources = Resources.new(1_000, GIB)
    var s = recovered(_list(leased(3, held^, 5, "node-a")))
    up(s, 5, "node-a")
    assert_true(booked(s, node("node-a")).value() == Resources.new(4_000, 8 * GIB))
    var charge = load_at(s, node("node-a"), 0).value()
    assert_equal(charge.cpu_millis, UInt64(4_000))
    assert_equal(charge.memory_bytes, 8 * GIB)
    assert_equal(len(feed(s, 5, _submit(99, request(9)))), 0)
    var effects = feed(s, 5, Event.Tick())
    assert_false(_has_commit(effects))


def _pressure_run(booked_bytes: UInt64) -> MemoryRun:
    return MemoryRun(
        worker=node("node-a"), booked=booked_bytes, kill=MemoryKill.NodePressure()
    )


def test_a_fate_restores_the_booking_and_the_memory_runs() raises:
    var fate_in = Fate()
    fate_in.booked_bytes = 16 * GIB
    fate_in.memory_runs.append(_pressure_run(GIB))
    var small = queued(3, request(3))
    small.fate = Optional[Fate](fate_in.copy())
    var bigger = request(4)
    bigger.resources = Resources.new(1_000, 32 * GIB)
    var big = queued(4, bigger^)
    big.fate = Optional[Fate](fate_in.copy())
    var ops = List[Recovered]()
    ops.append(small^)
    ops.append(big^)
    ops.append(queued(5, request(5)))
    var s = recovered(ops^)
    assert_true(fate(s, OperationId(3)).value() == fate_in)
    assert_equal(fate(s, OperationId(4)).value().booked_bytes, 32 * GIB)
    assert_false(Bool(fate(s, OperationId(5))))
    var runs = memory_runs(s, OperationId(3)).value().copy()
    assert_equal(len(runs), 1)
    assert_true(runs[0] == fate_in.memory_runs[0])


def test_a_fate_restores_the_budgets() raises:
    var fate_in = Fate()
    fate_in.booked_bytes = GIB
    fate_in.farm_runs.append(FarmRun(node("node-a"), FarmFault.Lost(LostWhy.Fenced)))
    fate_in.farm_runs.append(FarmRun(node("node-b"), FarmFault.Infra()))
    fate_in.avoid.append(node("node-a"))
    fate_in.avoid.append(node("node-b"))
    fate_in.not_started = 2
    var faulted = queued(3, request(3))
    faulted.fate = Optional[Fate](fate_in.copy())
    var ops = List[Recovered]()
    ops.append(faulted^)
    ops.append(queued(4, request(4)))
    var s = recovered(ops^)
    assert_true(fate(s, OperationId(3)).value() == fate_in)
    var runs = farm_runs(s, OperationId(3)).value().copy()
    assert_equal(len(runs), 2)
    assert_true(runs[0] == fate_in.farm_runs[0])
    assert_true(runs[1] == fate_in.farm_runs[1])
    assert_false(Bool(fate(s, OperationId(4))))
    assert_equal(len(farm_runs(s, OperationId(4)).value()), 0)


def test_a_fate_is_empty_only_when_every_part_is() raises:
    assert_true(Fate().is_empty())
    var memory = Fate()
    memory.memory_runs.append(_pressure_run(GIB))
    var farm = Fate()
    farm.farm_runs.append(FarmRun(node("node-a"), FarmFault.Infra()))
    var avoid = Fate()
    avoid.avoid.append(node("node-a"))
    var not_started = Fate()
    not_started.not_started = 1
    assert_false(memory.is_empty())
    assert_false(farm.is_empty())
    assert_false(avoid.is_empty())
    assert_false(not_started.is_empty())


def test_a_fate_without_runs_raises_the_booking_and_holds_no_kills() raises:
    var raised = queued(6, request(6))
    var f = Fate()
    f.booked_bytes = 8 * GIB
    raised.fate = Optional[Fate](f^)
    var s = recovered(_list(raised^))
    assert_false(Bool(fate(s, OperationId(99))))
    assert_false(Bool(fate(s, OperationId(6))))
    assert_equal(len(memory_state(s).runs_by_operation()), 0)


def test_an_operation_taken_in_while_running_is_joined_and_the_ids_move_past_it() raises:
    var s = recovered(List[Recovered]())
    _ = take_in(s, queued(12, request(3)))
    assert_true(_queued_state(s, 12))
    assert_true(next_operation(s) == OperationId(13))
    assert_equal(queued_len(s), 1)
    assert_equal(len(feed(s, 0, _submit(99, request(3)))), 0)
    var ws = waiters(s, OperationId(12)).value().copy()
    assert_equal(len(ws), 2)
    assert_true(ws[0] == WaiterId(12))
    assert_true(ws[1] == WaiterId(99))
    assert_true(next_operation(s) == OperationId(13))
    skip_to(s, OperationId(20))
    assert_true(next_operation(s) == OperationId(20))
    skip_to(s, OperationId(15))
    assert_true(next_operation(s) == OperationId(20))


def test_an_operation_the_scheduler_holds_is_not_taken_in_again() raises:
    var s = recovered(_list(leased(12, request(3), 5, "node-a")))
    up(s, 0, "node-a")
    var running = List[LeaseId]()
    running.append(LeaseId.new(TERM, 5))
    heartbeat(s, 1, "node-a", running^)
    var done = Event.Committed(
        ControlRecord.Result(
            ResultRecord(LeaseId.new(TERM, 5), OperationId(12), Outcome.Failed(Failure.Invalid()))
        )
    )
    var effects = feed(s, 2, done^)
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_answer())
    var finished = op_state(s, OperationId(12)).value().copy()
    assert_true(finished.is_done())
    assert_false(Bool(twin(s, request(3))))
    assert_false(take_in(s, queued(12, request(3))))
    assert_true(op_state(s, OperationId(12)).value() == finished)
    assert_equal(queued_len(s), 0)
    var ws = waiters(s, OperationId(12)).value().copy()
    assert_equal(len(ws), 1)
    assert_true(ws[0] == WaiterId(12))
    assert_false(Bool(twin(s, request(3))))
    assert_true(take_in(s, queued(13, request(4))))


def main() raises:
    test_a_recovered_queue_is_placed_under_the_new_term_and_ids_continue()
    test_a_recovered_queue_keeps_its_urgency_and_arrival_order()
    test_a_recovered_operation_is_joined_only_where_a_submission_would_join()
    test_a_recovered_lease_is_kept_until_its_worker_returns()
    test_a_worker_that_does_not_return_in_the_grace_loses_the_lease()
    test_a_returning_worker_that_lists_the_lease_keeps_the_run()
    test_a_returning_worker_that_leaves_the_lease_out_gets_it_requeued_at_once()
    test_only_the_returning_workers_leases_are_booked()
    test_an_exclusive_recovered_lease_keeps_its_node_to_itself()
    test_a_recovered_whole_worker_lease_books_its_whole_node()
    test_a_fate_restores_the_booking_and_the_memory_runs()
    test_a_fate_restores_the_budgets()
    test_a_fate_is_empty_only_when_every_part_is()
    test_a_fate_without_runs_raises_the_booking_and_holds_no_kills()
    test_an_operation_taken_in_while_running_is_joined_and_the_ids_move_past_it()
    test_an_operation_the_scheduler_holds_is_not_taken_in_again()
    print("test_recover: PASS")
