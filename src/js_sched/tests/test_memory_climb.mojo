# =============================================================================
# test_memory_climb.mojo: memory kills (failure classes, 6.1), one scenario each,
# through the scheduler's public inputs: the ladder after the action passes its
# own limit, its cap at the largest node that could run it, the floor its action
# key keeps, and a busy node's kill, which reruns at the same booking and counts
# against the node.
#
# The port of the first nine tests of crates/js-sched/tests/memory.rs:
# `an_unsized_action_climbs_4_16_32_gib_then_a_whole_host`,
# `an_explicit_ask_books_as_asked_and_climbs_from_there`,
# `the_scheduler_climbs_the_rungs_it_is_given`,
# `the_cap_is_the_largest_live_node_that_fits_cordoned_or_not`,
# `the_cap_counts_only_nodes_that_hold_the_whole_request`,
# `a_later_submission_of_the_key_starts_at_the_remembered_ask`,
# `two_instances_with_the_same_action_keep_separate_floors`,
# `a_busy_node_kill_reruns_with_the_same_ask_and_records_node_pressure` and
# `neither_budget_starves_the_other`. The other eight are in
# test_memory_kills.mojo. The rig is `js_sched.testing_memory`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; `is_booked(rule)` is
# `booked::is_booked()`; an own-limit run is `own(worker, booked, cap)` and a busy
# node's `busy_run(worker, booked)`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import DaemonInstance, Event
from js_sched.requeue import RequeueReason
from js_sched.scheduler.core import set_memory_ladder
from js_sched.scheduler.memory import memory_floor, memory_pressure, memory_runs
from js_sched.scheduler.memory_ladder import FARM_RERUNS, MemoryLadder
from js_sched.scheduler.view import state
from js_sched.state import OpState
from js_sched.testing_memory import (
    GIB,
    Farm,
    busy_run,
    is_floor,
    key,
    linux,
    mac,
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
    whole_only,
)
from js_sched.testing_whole import is_booked, rules, w
from js_types.sched import Failure, Resources, StartLease, WorkerId
from js_types.sched import Effect, OperationId
from js_types.sched import Waiting


def _an_unsized_action_climbs_4_16_32_gib_then_a_whole_host(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("a-small", 8, linux())
    f.node("b-large", 64, linux())
    assert_equal(len(f.submit(1, request(1, 4 * GIB))), 0)
    var first = f.start()
    assert_equal(first.resources.memory_bytes, 4 * GIB)
    assert_true(first.worker == w("a-small"))

    var second = f.killed(first, oom())
    assert_equal(second.resources.memory_bytes, 16 * GIB)
    assert_true(second.worker == w("b-large"), "only the large node holds 16")
    var third = f.killed(second, oom())
    assert_equal(third.resources.memory_bytes, 32 * GIB)
    var fourth = f.killed(third, oom())
    assert_equal(
        fourth.resources.memory_bytes, 64 * GIB, "a whole host: the largest node's memory"
    )
    assert_true(
        same_reasons(
            f.requeues(),
            reasons_of(oom_reason(4, 16), oom_reason(16, 32), oom_reason(32, 64)),
        )
    )

    f.finishes(fourth, oom())
    assert_equal(len(f.requeues()), 0, "a kill at the cap was run again")
    var op = first.operation
    assert_true(state(f.s, op).value() == OpState.Failed(fourth.lease, Failure.OutOfMemory()))
    assert_true(
        same_runs(
            memory_runs(f.s, op),
            runs_of(
                own("a-small", 4, 64), own("b-large", 16, 64), own("b-large", 32, 64), own("b-large", 64, 64)
            ),
        )
    )
    assert_true(is_floor(memory_floor(f.s, key(1)), Optional[UInt64](64 * GIB)))


def _an_explicit_ask_books_as_asked_and_climbs_from_there(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("large", 64, linux())
    _ = f.submit(1, request(1, GIB))
    var one = f.start()
    assert_equal(one.resources.memory_bytes, GIB, "a 1 GiB ask books 1 GiB")
    var rerun = f.killed(one, oom())
    assert_equal(rerun.resources.memory_bytes, 4 * GIB)
    f.finishes(rerun, ok())

    _ = f.submit(2, request(2, 6 * GIB))
    var six = f.start()
    assert_equal(six.resources.memory_bytes, 6 * GIB)
    rerun = f.killed(six, oom())
    assert_equal(rerun.resources.memory_bytes, 16 * GIB)
    # A whole host waits for an empty node.
    f.finishes(rerun, ok())

    _ = f.submit(3, request(3, 40 * GIB))
    var forty = f.start()
    assert_equal(forty.resources.memory_bytes, 40 * GIB)
    assert_equal(f.killed(forty, oom()).resources.memory_bytes, 64 * GIB)


def _the_scheduler_climbs_the_rungs_it_is_given(rule: LoadConfig) raises:
    var f = Farm(rule)
    var rungs = List[UInt64]()
    rungs.append(2)
    rungs.append(8)
    set_memory_ladder(f.s, MemoryLadder.from_gib(rungs))
    f.node("n", 64, linux())
    _ = f.submit(1, request(1, 2 * GIB))
    var first = f.start()
    var second = f.killed(first, oom())
    assert_equal(second.resources.memory_bytes, 8 * GIB)
    var third = f.killed(second, oom())
    assert_equal(third.resources.memory_bytes, 64 * GIB, "after the last rung")


def _the_cap_is_the_largest_live_node_that_fits_cordoned_or_not(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("small", 4, linux())
    f.node("cordoned", 16, linux())
    f.node("mac", 64, mac())
    f.node("silent", 32, linux())
    _ = f.feed(Event.Cordon(w("cordoned")))
    f.at_secs(60)
    f.heartbeat("small", List[StartLease]())
    f.heartbeat("cordoned", List[StartLease]())
    f.heartbeat("mac", List[StartLease]())
    assert_equal(len(f.submit(1, request(1, 4 * GIB))), 0)
    var first = f.start()
    assert_true(first.worker == w("small"))
    var running = List[StartLease]()
    running.append(first.copy())
    f.heartbeat("small", running)

    var effects = f.end(first, oom())
    assert_true(
        same_reasons(f.requeues(), reasons_of(oom_reason(4, 16))),
        "the 16 GiB cordoned node counts",
    )
    assert_equal(len(effects), 1)
    assert_true(
        effects[0]
        == Effect.Waiting(
            Waiting(
                first.operation,
                Optional[String]("every live worker that can run it is cordoned: cordoned"),
            )
        )
    )
    assert_true(same_runs(memory_runs(f.s, first.operation), runs_of(own("small", 4, 16))))

    # A node of 6 GiB and a little: the cap is its exact memory.
    var g = Farm(rule)
    _ = g.feed(
        Event.WorkerUp(
            w("odd"), DaemonInstance.new("odd"), False, Resources.new(8_000, 6 * GIB + 4096), linux()
        )
    )
    _ = g.submit(1, request(1, 4 * GIB))
    var again = g.start()
    var second = g.killed(again, oom())
    assert_equal(second.resources.memory_bytes, 6 * GIB + 4096)
    g.finishes(second, oom())


def _gpu(cpus: UInt64, gib: UInt64, gpus: UInt64) -> Resources:
    return Resources.new(cpus * 1_000, gib * GIB).with_gpus(gpus)


def _the_cap_counts_only_nodes_that_hold_the_whole_request(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.up("fits", _gpu(8, 4, 1), linux())
    f.up("no-gpu", _gpu(8, 64, 0), linux())
    f.up("one-core", _gpu(1, 64, 1), linux())
    f.up("whole-only", _gpu(8, 64, 1), whole_only())
    var wide = request(1, 4 * GIB)
    wide.resources = _gpu(2, 4, 1)
    _ = f.submit(1, wide^)
    var start = f.start()
    assert_true(start.worker == w("fits"))
    f.finishes(start, oom())
    assert_true(same_runs(memory_runs(f.s, start.operation), runs_of(own("fits", 4, 4))))


def _a_later_submission_of_the_key_starts_at_the_remembered_ask(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("large", 64, linux())
    _ = f.submit(1, request(1, 4 * GIB))
    var first = f.start()
    var second = f.killed(first, oom())
    assert_equal(second.resources.memory_bytes, 16 * GIB)
    f.finishes(second, ok())
    assert_true(is_floor(memory_floor(f.s, key(1)), Optional[UInt64](16 * GIB)))

    _ = f.submit(2, request(1, 4 * GIB))
    var again = f.start()
    assert_false(again.operation == first.operation)
    assert_equal(again.resources.memory_bytes, 16 * GIB, "the floor")
    f.finishes(again, ok())

    _ = f.submit(3, request(2, 4 * GIB))
    var other = f.start()
    assert_equal(other.resources.memory_bytes, 4 * GIB, "another key's floor")
    f.finishes(other, ok())

    _ = f.submit(4, request(1, 32 * GIB))
    var larger = f.start()
    assert_equal(larger.resources.memory_bytes, 32 * GIB, "lowered to the floor")


def _two_instances_with_the_same_action_keep_separate_floors(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("large", 16, linux())
    _ = f.submit(1, request(1, GIB))
    var first = f.start()
    var second = f.killed(first, oom())
    assert_equal(second.resources.memory_bytes, 4 * GIB)
    f.finishes(second, ok())
    assert_true(is_floor(memory_floor(f.s, key(1)), Optional[UInt64](4 * GIB)))

    var other = request(1, GIB)
    other.key.class_ = "other"
    assert_equal(other.key.dedup, key(1).dedup)
    assert_false(Bool(memory_floor(f.s, other.key)), "a floor from another instance")
    var other_key = other.key.copy()
    _ = f.submit(2, other^)
    var elsewhere = f.start()
    assert_false(elsewhere.operation == first.operation)
    assert_equal(
        elsewhere.resources.memory_bytes, GIB, "booked at another instance's floor"
    )
    var raised = f.killed(elsewhere, oom())
    raised = f.killed(raised, oom())
    assert_equal(raised.resources.memory_bytes, 16 * GIB)
    f.finishes(raised, ok())
    assert_true(is_floor(memory_floor(f.s, other_key), Optional[UInt64](16 * GIB)))
    assert_true(
        is_floor(memory_floor(f.s, key(1)), Optional[UInt64](4 * GIB)), "raised by another instance"
    )


def _count(all: List[WorkerId], worker: WorkerId) -> UInt64:
    var n = UInt64(0)
    for r in all:
        if r == worker:
            n += 1
    return n


def _a_busy_node_kill_reruns_with_the_same_ask_and_records_node_pressure(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("busy", 16, linux())
    f.node("other", 16, linux())
    _ = f.submit(1, request(1, 2 * GIB))
    var start = f.start()
    # Which node the first run lands on is placement's choice; the test follows it.
    var first = start.worker.copy()
    var second = w("other") if first == w("busy") else w("busy")
    var seen_first = List[UInt64]()
    var seen_second = List[UInt64]()
    var runs = List[WorkerId]()
    runs.append(first.copy())
    for n in range(1, Int(FARM_RERUNS) + 1):
        var next = f.killed(start, pressure())
        runs.append(next.worker.copy())
        assert_true(next.resources == start.resources, "rerun changed the booking")
        seen_first.append(memory_pressure(f.s, first))
        seen_second.append(memory_pressure(f.s, second))
        start = next^
    assert_equal(len(seen_first), 2)
    assert_true(seen_first[0] == 1 and seen_second[0] == 0)
    assert_true(seen_first[1] == 1 and seen_second[1] == 1)
    # The rerun avoids the node that killed the run; with both avoided the third
    # run goes to one that fits, which of the two is placement's choice.
    assert_true(runs[0] == first and runs[1] == second)
    var third = start.worker.copy()
    if is_booked(rule):
        # The booked rule: first by name among equals, and the first by name that
        # fits once both are avoided.
        assert_true(first == w("busy") and third == w("busy"))
    assert_true(third == first or third == second)
    var all = List[WorkerId]()
    all.append(runs[0].copy())
    all.append(runs[1].copy())
    all.append(third.copy())
    assert_true(
        same_reasons(
            f.requeues(),
            reasons_of(RequeueReason.NodeMemoryPressure, RequeueReason.NodeMemoryPressure),
        )
    )
    assert_false(Bool(memory_floor(f.s, key(1))), "a floor from a busy node")

    f.finishes(start, pressure())
    assert_equal(memory_pressure(f.s, first), _count(all, first))
    assert_equal(memory_pressure(f.s, second), _count(all, second))
    assert_equal(memory_pressure(f.s, w("unknown")), 0)
    assert_true(
        same_runs(
            memory_runs(f.s, start.operation),
            runs_of(
                busy_run(String(first.as_str()), 2),
                busy_run(String(second.as_str()), 2),
                busy_run(String(third.as_str()), 2),
            ),
        )
    )
    assert_false(Bool(memory_runs(f.s, OperationId(99))))


def _neither_budget_starves_the_other(rule: LoadConfig) raises:
    var f = Farm(rule)
    f.node("large", 16, linux())
    _ = f.submit(1, request(1, GIB))
    var start = f.start()
    for _ in range(Int(FARM_RERUNS)):
        start = f.killed(start, pressure())
    start = f.killed(start, oom())
    start = f.killed(start, oom())
    assert_equal(start.resources.memory_bytes, 16 * GIB)
    f.finishes(start, oom())

    _ = f.submit(2, request(2, GIB))
    start = f.start()
    start = f.killed(start, oom())
    start = f.killed(start, oom())
    assert_equal(start.resources.memory_bytes, 16 * GIB)
    for _ in range(Int(FARM_RERUNS)):
        start = f.killed(start, pressure())
        assert_equal(start.resources.memory_bytes, 16 * GIB)
    f.finishes(start, pressure())
    assert_true(
        same_runs(
            memory_runs(f.s, start.operation),
            runs_of(
                own("large", 1, 16),
                own("large", 4, 16),
                busy_run("large", 16),
                busy_run("large", 16),
                busy_run("large", 16),
            ),
        )
    )


def test_an_unsized_action_climbs_4_16_32_gib_then_a_whole_host() raises:
    for rule in rules():
        _an_unsized_action_climbs_4_16_32_gib_then_a_whole_host(rule)


def test_an_explicit_ask_books_as_asked_and_climbs_from_there() raises:
    for rule in rules():
        _an_explicit_ask_books_as_asked_and_climbs_from_there(rule)


def test_the_scheduler_climbs_the_rungs_it_is_given() raises:
    for rule in rules():
        _the_scheduler_climbs_the_rungs_it_is_given(rule)


def test_the_cap_is_the_largest_live_node_that_fits_cordoned_or_not() raises:
    for rule in rules():
        _the_cap_is_the_largest_live_node_that_fits_cordoned_or_not(rule)


def test_the_cap_counts_only_nodes_that_hold_the_whole_request() raises:
    for rule in rules():
        _the_cap_counts_only_nodes_that_hold_the_whole_request(rule)


def test_a_later_submission_of_the_key_starts_at_the_remembered_ask() raises:
    for rule in rules():
        _a_later_submission_of_the_key_starts_at_the_remembered_ask(rule)


def test_two_instances_with_the_same_action_keep_separate_floors() raises:
    for rule in rules():
        _two_instances_with_the_same_action_keep_separate_floors(rule)


def test_a_busy_node_kill_reruns_with_the_same_ask_and_records_node_pressure() raises:
    for rule in rules():
        _a_busy_node_kill_reruns_with_the_same_ask_and_records_node_pressure(rule)


def test_neither_budget_starves_the_other() raises:
    for rule in rules():
        _neither_budget_starves_the_other(rule)


def main() raises:
    test_an_unsized_action_climbs_4_16_32_gib_then_a_whole_host()
    test_an_explicit_ask_books_as_asked_and_climbs_from_there()
    test_the_scheduler_climbs_the_rungs_it_is_given()
    test_the_cap_is_the_largest_live_node_that_fits_cordoned_or_not()
    test_the_cap_counts_only_nodes_that_hold_the_whole_request()
    test_a_later_submission_of_the_key_starts_at_the_remembered_ask()
    test_two_instances_with_the_same_action_keep_separate_floors()
    test_a_busy_node_kill_reruns_with_the_same_ask_and_records_node_pressure()
    test_neither_budget_starves_the_other()
    print("test_memory_climb: PASS")
