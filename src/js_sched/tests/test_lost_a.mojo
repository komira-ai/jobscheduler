# =============================================================================
# test_lost_a.mojo: runs the farm lost: a daemon that restarted while its lease
# ran (proven by its successor, or not), a run reported lost or one the farm
# could not do, and a node that went silent. Each runs again, preferring a node
# it was not lost on, from one budget (`FARM_RERUNS`); a run past it finishes
# the operation.
#
# The port of eight tests of crates/js-sched/tests/lost.rs:
# `a_proven_restart_reruns_at_once_on_another_node`,
# `a_restart_without_proof_waits_for_the_handover_grace`,
# `three_lost_runs_use_up_the_budget_and_two_do_not`,
# `a_restart_past_the_budget_answers_the_operation`,
# `three_infra_results_use_up_the_budget_and_two_do_not`,
# `silent_nodes_use_up_the_budget_and_the_operation_is_answered`,
# `a_replacement_past_the_budget_answers_the_operation` and
# `lost_infra_and_silence_share_one_budget`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; the farm is
# `js_sched.testing_memory.Farm`; runs are compared one by one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.fence import HANDOVER_GRACE_NS, LEASE_GRACE_NS
from js_sched.input import DaemonInstance, Event
from js_sched.requeue import RequeueReason
from js_sched.scheduler.memory_ladder import FARM_RERUNS
from js_sched.scheduler.view import farm_runs, state
from js_sched.testing_memory import GIB, Farm, linux, ok, request
from js_sched.testing_whole import is_booked, rules, w
from js_types.sched.usage import NodeLoad
from js_types.sched import (
    Effect,
    Failure,
    FarmFault,
    FarmRun,
    FarmTime,
    LeaseId,
    LostWhy,
    Outcome,
    Resources,
    StartLease,
)

comptime _MS: UInt64 = 1_000_000


def _fenced() -> Outcome:
    return Outcome.Failed(Failure.Lost(LostWhy.Fenced))


def _restarted() -> Outcome:
    return Outcome.Failed(Failure.Lost(LostWhy.DaemonRestarted))


def _infra() -> Outcome:
    return Outcome.Failed(Failure.Infra())


def _lost(worker: String, why: LostWhy) -> FarmRun:
    return FarmRun(w(worker), FarmFault.Lost(why))


def _infra_run(worker: String) -> FarmRun:
    return FarmRun(w(worker), FarmFault.Infra())


def _node(mut f: Farm, name: String) raises:
    """Registers `name`, its daemon process `name`, serving actions."""
    f.node(name, 16, linux())


def _up(mut f: Farm, name: String, instance: String, stopped: Bool) raises:
    """Registers `name` as daemon process `instance`, saying whether its
    predecessor was proven stopped."""
    var event = Event.WorkerUp(
        w(name),
        DaemonInstance.new(instance),
        stopped,
        Resources.new(8_000, 16 * GIB),
        linux(),
    )
    assert_equal(len(f.feed(event^)), 0)


def _beat(mut f: Farm, name: String) -> List[Effect]:
    """`name`'s heartbeat listing nothing; the effects it led to."""
    return f.feed(Event.Heartbeat(w(name), List[LeaseId](), Optional[NodeLoad]()))


def _go_silent(mut f: Farm, holder: String, nodes: List[String]) raises -> List[Effect]:
    """`holder` goes silent while the other `nodes` keep heartbeating, and a
    placement round runs after the lease grace: the effects."""
    f.now = f.now.saturating_add(LEASE_GRACE_NS + 1_000 * _MS)
    for name in nodes:
        if name != holder:
            assert_equal(len(_beat(f, name)), 0)
    return f.feed(Event.Tick())


def _answers(effects: List[Effect]) -> List[Effect]:
    var out = List[Effect]()
    for e in effects:
        if e.is_answer():
            out.append(e.copy())
    return out^


def _starts(effects: List[Effect]) -> Int:
    var n = 0
    for e in effects:
        if e.is_start():
            n += 1
    return n


def _running_on_a(mut f: Farm) raises -> StartLease:
    """Two nodes, `a` and `b`, with action 1 started on `a`."""
    _node(f, "a")
    _node(f, "b")
    _ = f.submit(1, request(1, GIB))
    _ = f.feed(Event.Cordon(w("b")))
    var start = f.start()
    _ = f.feed(Event.Uncordon(w("b")))
    assert_true(start.worker == w("a"))
    return start^


def _farm_runs_are(f: Farm, start: StartLease, want: List[FarmRun]) raises:
    var got = farm_runs(f.s, start.operation)
    assert_true(Bool(got))
    assert_equal(len(got.value()), len(want))
    for i in range(len(want)):
        assert_true(got.value()[i] == want[i])


def _each_node_once(rule: LoadConfig, nodes: List[String]) raises:
    """The nodes the runs were on, when each rerun avoids the nodes it was lost
    on: the first by name each time under the booked rule, each node once
    under the other."""
    for want in ["a", "b", "c"]:
        var seen = 0
        for n in nodes:
            if n == want:
                seen += 1
        assert_equal(seen, 1, "each rerun on a new node")
    if is_booked(rule):
        assert_equal(nodes[0], "a")
        assert_equal(nodes[1], "b")
        assert_equal(nodes[2], "c")


def _requeues_are(mut f: Farm, want: List[RequeueReason]) raises:
    var got = f.requeues()
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_true(got[i] == want[i])


def test_a_proven_restart_reruns_at_once_on_another_node() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        var start = _running_on_a(f)
        f.at_secs(1)
        _up(f, "a", "a2", True)
        var effects = _beat(f, "a")
        assert_equal(len(_answers(effects)), 0)
        var want = List[RequeueReason]()
        want.append(RequeueReason.Restarted)
        _requeues_are(f, want)
        var next = f.start()
        assert_true(next.operation == start.operation)
        assert_true(next.worker == w("b"), "rerun on the node it was lost on")
        var runs = List[FarmRun]()
        runs.append(_lost("a", LostWhy.DaemonRestarted))
        _farm_runs_are(f, start, runs)


def test_a_restart_without_proof_waits_for_the_handover_grace() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        var start = _running_on_a(f)
        f.at_secs(1)
        _up(f, "a", "a2", False)
        assert_equal(len(_beat(f, "a")), 0)
        assert_equal(len(f.requeues()), 0, "given up before the grace")
        f.now = FarmTime.from_millis(HANDOVER_GRACE_NS // _MS)
        assert_equal(len(_beat(f, "a")), 0)
        var want = List[RequeueReason]()
        want.append(RequeueReason.Replaced)
        _requeues_are(f, want)
        var runs = List[FarmRun]()
        runs.append(_lost("a", LostWhy.Fenced))
        _farm_runs_are(f, start, runs)


def test_three_lost_runs_use_up_the_budget_and_two_do_not() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        for name in ["a", "b", "c"]:
            _node(f, name)
        _ = f.submit(1, request(1, GIB))
        var start = f.start()
        var nodes = List[String]()
        for _ in range(Int(FARM_RERUNS)):
            nodes.append(start.worker.as_str())
            start = f.killed(start, _fenced())
        nodes.append(start.worker.as_str())
        _each_node_once(rule, nodes)
        var effects = f.end(start, _fenced())
        var answers = _answers(effects)
        assert_equal(len(answers), 1, "answered once the budget was used")
        var answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == _fenced())
        assert_equal(len(answer.farm_runs), 3)
        for i in range(3):
            assert_true(answer.farm_runs[i] == _lost(nodes[i], LostWhy.Fenced))
        assert_equal(_starts(effects), 0)
        assert_equal(len(f.requeues()), 2)

        _ = f.submit(2, request(2, GIB))
        start = f.start()
        nodes = List[String]()
        nodes.append(start.worker.as_str())
        for _ in range(Int(FARM_RERUNS)):
            start = f.killed(start, _restarted())
            nodes.append(start.worker.as_str())
        effects = f.end(start, ok())
        answers = _answers(effects)
        assert_equal(len(answers), 1)
        answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == ok())
        assert_equal(len(answer.farm_runs), 2)
        assert_true(answer.farm_runs[0] == _lost(nodes[0], LostWhy.DaemonRestarted))
        assert_true(answer.farm_runs[1] == _lost(nodes[1], LostWhy.DaemonRestarted))
        assert_true(nodes[0] != nodes[1], "the rerun avoids the node it was lost on")


def test_a_restart_past_the_budget_answers_the_operation() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        var start = _running_on_a(f)
        start = f.killed(start, _fenced())
        start = f.killed(start, _fenced())
        var node = start.worker.as_str()
        if is_booked(rule):
            assert_equal(node, "a", "both avoided: the first that fits")
        f.at_secs(1)
        _up(f, node, node + "2", True)
        var effects = _beat(f, node)
        var answers = _answers(effects)
        assert_equal(len(answers), 1, "the give-up answered nobody")
        var answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == _restarted())
        assert_true(answer.lease == start.lease)
        assert_equal(len(answer.farm_runs), 3)
        assert_true(answer.farm_runs[2] == _lost(node, LostWhy.DaemonRestarted))
        assert_equal(_starts(effects), 0)
        assert_equal(len(f.requeues()), 2)
        var held = state(f.s, start.operation)
        assert_true(Bool(held) and held.value().is_done())


def test_three_infra_results_use_up_the_budget_and_two_do_not() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        for name in ["a", "b", "c"]:
            _node(f, name)
        _ = f.submit(1, request(1, GIB))
        var start = f.start()
        var nodes = List[String]()
        for _ in range(Int(FARM_RERUNS)):
            nodes.append(start.worker.as_str())
            start = f.killed(start, _infra())
        nodes.append(start.worker.as_str())
        _each_node_once(rule, nodes)
        var effects = f.end(start, _infra())
        var answers = _answers(effects)
        assert_equal(len(answers), 1, "answered once the budget was used")
        var answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == _infra())
        assert_equal(len(answer.farm_runs), 3)
        for i in range(3):
            assert_true(answer.farm_runs[i] == _infra_run(nodes[i]))
        assert_equal(_starts(effects), 0)
        assert_equal(len(f.requeues()), 2)

        _ = f.submit(2, request(2, GIB))
        start = f.start()
        nodes = List[String]()
        nodes.append(start.worker.as_str())
        for _ in range(Int(FARM_RERUNS)):
            start = f.killed(start, _infra())
            nodes.append(start.worker.as_str())
        effects = f.end(start, ok())
        answers = _answers(effects)
        assert_equal(len(answers), 1)
        answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == ok())
        assert_equal(len(answer.farm_runs), 2)
        assert_true(answer.farm_runs[0] == _infra_run(nodes[0]))
        assert_true(answer.farm_runs[1] == _infra_run(nodes[1]))


def test_silent_nodes_use_up_the_budget_and_the_operation_is_answered() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        var nodes = List[String]()
        nodes.append("a")
        nodes.append("b")
        nodes.append("c")
        for name in nodes:
            _node(f, name)
        _ = f.submit(1, request(1, GIB))
        var start = f.start()
        var ran_on = List[String]()
        for _ in range(Int(FARM_RERUNS)):
            ran_on.append(start.worker.as_str())
            var effects = _go_silent(f, start.worker.as_str(), nodes)
            assert_equal(len(_answers(effects)), 0)
            var next = _only_start(effects)
            assert_true(next.worker != start.worker, "rerun on the silent node")
            start = next^
        ran_on.append(start.worker.as_str())
        var effects = _go_silent(f, start.worker.as_str(), nodes)
        var answers = _answers(effects)
        assert_equal(len(answers), 1, "a silent node held the operation for ever")
        var answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == _fenced())
        assert_true(answer.lease == start.lease)
        assert_equal(len(answer.farm_runs), 3)
        for i in range(3):
            assert_true(answer.farm_runs[i] == _lost(ran_on[i], LostWhy.Fenced))
        _each_node_once(rule, ran_on)
        assert_equal(_starts(effects), 0)
        var want = List[RequeueReason]()
        want.append(RequeueReason.Silent)
        want.append(RequeueReason.Silent)
        _requeues_are(f, want)
        var held = state(f.s, start.operation)
        assert_true(Bool(held) and held.value().is_done())


def _only_start(effects: List[Effect]) raises -> StartLease:
    var found = List[StartLease]()
    for e in effects:
        if e.is_start():
            found.append(e.start.value().copy())
    assert_equal(len(found), 1)
    return found[0].copy()


def test_a_replacement_past_the_budget_answers_the_operation() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        var start = _running_on_a(f)
        start = f.killed(start, _fenced())
        start = f.killed(start, _infra())
        var node = start.worker.as_str()
        if is_booked(rule):
            assert_equal(node, "a", "both avoided: the first that fits")
        f.at_secs(1)
        _up(f, node, node + "2", False)
        f.now = FarmTime.from_millis(1_000 + HANDOVER_GRACE_NS // _MS)
        var effects = _beat(f, node)
        var answers = _answers(effects)
        assert_equal(len(answers), 1, "the replacement answered nobody")
        var answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == _fenced())
        assert_true(answer.lease == start.lease)
        assert_equal(len(answer.farm_runs), 3)
        assert_true(answer.farm_runs[0] == _lost("a", LostWhy.Fenced))
        assert_true(answer.farm_runs[1] == _infra_run("b"))
        assert_true(answer.farm_runs[2] == _lost(node, LostWhy.Fenced))
        assert_equal(_starts(effects), 0)


def test_lost_infra_and_silence_share_one_budget() raises:
    for rule in rules():
        var f = Farm(rule.copy())
        var nodes = List[String]()
        nodes.append("a")
        nodes.append("b")
        nodes.append("c")
        for name in nodes:
            _node(f, name)
        _ = f.submit(1, request(1, GIB))
        var first = f.start()
        var second = f.killed(first, _fenced())
        var third = f.killed(second, _infra())
        var effects = _go_silent(f, third.worker.as_str(), nodes)
        var answers = _answers(effects)
        assert_equal(len(answers), 1, "answered after 3 mixed runs")
        var answer = answers[0].answer.value().copy()
        assert_true(answer.outcome == _fenced())
        assert_equal(len(answer.farm_runs), 3)
        assert_true(answer.farm_runs[0] == _lost(first.worker.as_str(), LostWhy.Fenced))
        assert_true(answer.farm_runs[1] == _infra_run(second.worker.as_str()))
        assert_true(answer.farm_runs[2] == _lost(third.worker.as_str(), LostWhy.Fenced))


def main() raises:
    test_a_proven_restart_reruns_at_once_on_another_node()
    test_a_restart_without_proof_waits_for_the_handover_grace()
    test_three_lost_runs_use_up_the_budget_and_two_do_not()
    test_a_restart_past_the_budget_answers_the_operation()
    test_three_infra_results_use_up_the_budget_and_two_do_not()
    test_silent_nodes_use_up_the_budget_and_the_operation_is_answered()
    test_a_replacement_past_the_budget_answers_the_operation()
    test_lost_infra_and_silence_share_one_budget()
    print("test_lost_a: PASS")
