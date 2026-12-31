# =============================================================================
# test_place_only_on.mojo: holding an operation to a set of workers
# (`place_only_on`) and ending a hold put on a worker from outside
# (`release_outside`): the two ways a caller that decides which hosts a start may
# use keeps a long-lived scheduler's choice inside that decision.
#
# The port of crates/js-sched/tests/place_only_on.rs: the tests
# an_operation_held_to_workers_is_placed_on_none_but_them,
# an_empty_set_places_nowhere_and_a_second_call_replaces_the_first,
# the_set_goes_with_the_operation,
# a_worker_held_outside_takes_work_again_once_released,
# an_operation_held_to_no_worker_holds_none_for_itself,
# an_operation_held_to_a_busy_worker_holds_no_other_as_a_blocked_head,
# only_an_idle_worker_is_forgotten_and_takes_no_work_after and
# a_worker_a_recovered_lease_waits_for_is_not_forgotten.
#
# Differences from the Rust tests: a set of workers is a sorted list of
# `WorkerId`; the scheduler's methods are free functions of `js_sched.scheduler.*`.
#
# Catches: the set not read by placement, or read as the workers to avoid; an empty
# set read as no set; a second call that adds to the first; a set that leaks to
# another operation or outlives its operation; a hold from outside that cannot be
# ended or a release that ends other workers' holds; an operation held to no
# worker that holds one for itself, or holds another as a blocked head; a worker
# forgotten while it holds a lease or while a recovered lease waits for it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.ordered import set_insert
from js_sched.scheduler.gate_ops import place_only_on, release_outside, reserve_outside
from js_sched.scheduler.handoff import forget_queued, forget_worker
from js_sched.scheduler.recover import Recovered, RecoveredLease, recover
from js_sched.scheduler.view import capacity, leases_on, queued_len, state
from js_sched.testing import is_leased
from js_sched.testing_load import GIB, Rig, w
from js_types.sched import LeaseId, LeaseKind, OperationId, Resources, WaiterId, WorkerId


def _rig(*names: String) raises -> Rig:
    """A rig with the equal workers `names`, each of 8 cores and 16 GiB."""
    var r = Rig.on()
    for name in names:
        r.up(name, Resources.new(8_000, 16 * GIB))
    return r^


def _set(*names: String) -> List[WorkerId]:
    """The workers `names`, as a sorted set."""
    var out = List[WorkerId]()
    for name in names:
        _ = set_insert(out, w(name))
    return out^


def _placed(mut r: Rig) -> List[String]:
    """The worker each lease the round started is on."""
    var out = List[String]()
    for start in r.tick():
        out.append(start.worker.as_str())
    return out^


def _leased(r: Rig, op: OperationId) -> Bool:
    """Whether `op` holds a lease."""
    var got = state(r.s, op)
    return is_leased(got, True) or is_leased(got, False)


def _action(mut r: Rig) -> OperationId:
    """A one-core action of a key of its own."""
    return r.action(1_000, GIB)


def test_an_operation_held_to_workers_is_placed_on_none_but_them() raises:
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    for only in names:
        var r = _rig("a", "b", "c")
        var op = _action(r)
        place_only_on(r.s, op, _set(only))
        var on = _placed(r)
        assert_equal(len(on), 1)
        assert_equal(on[0], only)
    var r = _rig("a", "b", "c")
    var op = _action(r)
    place_only_on(r.s, op, _set("a", "c"))
    var on = _placed(r)
    assert_equal(len(on), 1)
    assert_true(on[0] != "b")


def test_an_empty_set_places_nowhere_and_a_second_call_replaces_the_first() raises:
    var r = _rig("a", "b")
    var held = _action(r)
    place_only_on(r.s, held, List[WorkerId]())
    assert_equal(len(_placed(r)), 0)
    assert_equal(len(r.round(5_000)), 0)
    assert_equal(queued_len(r.s), 1)
    var free = _action(r)
    assert_equal(len(_placed(r)), 1)
    assert_true(_leased(r, free))
    place_only_on(r.s, held, _set("a"))
    place_only_on(r.s, held, _set("b"))
    var on = _placed(r)
    assert_equal(len(on), 1)
    assert_equal(on[0], "b")
    assert_equal(queued_len(r.s), 0)


def test_the_set_goes_with_the_operation() raises:
    var r = _rig("a")
    var held = _action(r)
    place_only_on(r.s, held, List[WorkerId]())
    assert_equal(len(_placed(r)), 0)
    assert_true(Bool(forget_queued(r.s, held)))
    var next = _action(r)
    var on = _placed(r)
    assert_equal(len(on), 1)
    assert_equal(on[0], "a")
    assert_true(_leased(r, next))


def test_a_worker_held_outside_takes_work_again_once_released() raises:
    var r = _rig("a", "b")
    reserve_outside(r.s, w("a"), None)
    var op = _action(r)
    place_only_on(r.s, op, _set("a", "b"))
    var on = _placed(r)
    assert_equal(len(on), 1)
    assert_equal(on[0], "b")
    var r2 = _rig("a", "b")
    reserve_outside(r2.s, w("a"), None)
    reserve_outside(r2.s, w("b"), None)
    var op2 = _action(r2)
    assert_equal(len(_placed(r2)), 0)
    release_outside(r2.s, w("c"))
    assert_equal(len(_placed(r2)), 0)
    release_outside(r2.s, w("a"))
    var again = _placed(r2)
    assert_equal(len(again), 1)
    assert_equal(again[0], "a")
    assert_true(_leased(r2, op2))


def test_an_operation_held_to_no_worker_holds_none_for_itself() raises:
    var r = _rig("a")
    var request = r.request(LeaseKind.Action, 1_000, GIB)
    request.whole_worker = True
    var owner = r.submit(request^)
    place_only_on(r.s, owner, List[WorkerId]())
    var after = _action(r)
    var on = _placed(r)
    assert_equal(len(on), 1)
    assert_equal(on[0], "a")
    assert_true(_leased(r, after))
    assert_false(_leased(r, owner))


def test_an_operation_held_to_a_busy_worker_holds_no_other_as_a_blocked_head() raises:
    var r = Rig.on()
    r.up("a", Resources.new(1_000, 16 * GIB))
    r.up("b", Resources.new(8_000, 16 * GIB))
    var first = _action(r)
    place_only_on(r.s, first, _set("a"))
    var on = _placed(r)
    assert_equal(len(on), 1)
    assert_equal(on[0], "a")
    var held = _action(r)
    place_only_on(r.s, held, _set("a"))
    assert_equal(len(_placed(r)), 0)
    var after = _action(r)
    var then = _placed(r)
    assert_equal(len(then), 1)
    assert_equal(then[0], "b")
    assert_true(_leased(r, after))
    assert_false(_leased(r, held))


def test_only_an_idle_worker_is_forgotten_and_takes_no_work_after() raises:
    var r = _rig("a", "b")
    var first = _action(r)
    place_only_on(r.s, first, _set("a"))
    var on = _placed(r)
    assert_equal(len(on), 1)
    assert_equal(on[0], "a")
    assert_false(forget_worker(r.s, w("a")))
    assert_true(Bool(capacity(r.s, w("a"))))
    reserve_outside(r.s, w("b"), None)
    assert_true(forget_worker(r.s, w("b")))
    assert_false(Bool(capacity(r.s, w("b"))))
    assert_false(forget_worker(r.s, w("b")))
    assert_false(forget_worker(r.s, w("z")))
    var next = _action(r)
    place_only_on(r.s, next, _set("b"))
    assert_equal(len(_placed(r)), 0)


def test_a_worker_a_recovered_lease_waits_for_is_not_forgotten() raises:
    var r = Rig.on()
    var request = r.request(LeaseKind.Action, 1_000, GIB)
    var lease = LeaseId.new(1, 7)
    var waiting = Recovered(
        OperationId(value=0),
        request^,
        WaiterId(value=0),
        Optional[RecoveredLease](RecoveredLease(lease, w("late"), None)),
        0,
        None,
    )
    var operations = List[Recovered]()
    operations.append(waiting^)
    recover(r.s, 1, OperationId(value=1), 10, operations^)
    assert_false(forget_worker(r.s, w("late")))
    r.up("late", Resources.new(8_000, 16 * GIB))
    var held = leases_on(r.s, w("late"))
    assert_equal(len(held), 1)
    assert_true(held[0] == lease)


def main() raises:
    test_an_operation_held_to_workers_is_placed_on_none_but_them()
    test_an_empty_set_places_nowhere_and_a_second_call_replaces_the_first()
    test_the_set_goes_with_the_operation()
    test_a_worker_held_outside_takes_work_again_once_released()
    test_an_operation_held_to_no_worker_holds_none_for_itself()
    test_an_operation_held_to_a_busy_worker_holds_no_other_as_a_blocked_head()
    test_only_an_idle_worker_is_forgotten_and_takes_no_work_after()
    test_a_worker_a_recovered_lease_waits_for_is_not_forgotten()
    print("test_place_only_on: PASS")
