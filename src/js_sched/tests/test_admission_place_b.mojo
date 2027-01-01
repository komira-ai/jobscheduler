# =============================================================================
# test_admission_place_b.mojo: admission by load where it meets placement: the
# cost a lease keeps across a restart, the blocked heads that hold nothing, and
# how long a prediction is held.
#
# The port of the last eleven tests of crates/js-sched/tests/admission_place.rs
# under their Rust names: the_grant_record_carries_the_cost,
# a_restart_keeps_the_admitted_costs_and_sums,
# a_recovered_lease_with_no_cost_is_charged_its_request,
# a_lease_recovered_onto_a_registered_worker_is_charged,
# a_recovered_lease_keeps_its_retry_mark,
# a_worker_charged_by_prediction_alone_charges_a_key_with_a_curve_flat_and_counts_it,
# an_action_at_the_whole_hosts_memory_holds_no_worker,
# a_head_does_not_hold_the_worker_a_whole_machine_lease_holds,
# a_head_does_not_hold_a_worker_it_avoids,
# a_blocked_request_that_holds_nothing_leaves_the_pool_hold_to_the_next and
# a_prediction_is_held_until_its_finished_operation_is_retired. The first
# fourteen are in test_admission_place_a.
#
# Differences from the Rust tests: the curve source that knows a curve for every
# key is the scheduler's `CurveBook` with `set_all`, and the test that builds it
# does not assert that the scheduler's debug text names `Curves`, which the Mojo
# scheduler has no debug text to show.
#
# Catches: a grant record that does not carry the cost the lease was charged; a
# cost that is not the prediction, the request's limit, the cold flag and the
# hash of the lease's key; costs recomputed after a restart from the current
# estimator; a recovered lease not counted, or one with no cost charged by the
# estimator; the retry mark of a cost lost across a restart; a curve changing
# what a worker charged by prediction alone charges; an action at the whole
# host's memory holding a worker; a head holding the worker a whole-machine lease
# holds or one it avoids; a blocked request that holds nothing using up its
# pool's one hold; a prediction that outlives its operation or is dropped before
# the finished operation is retired.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.curve_book import CurveBook
from js_sched.harness import feed
from js_sched.input import Event, Input
from js_sched.scheduler.machine import apply
from js_sched.scheduler.recover import Fate
from js_sched.scheduler.core import FINISHED_RETENTION_NS, Scheduler, with_curves, with_load_config
from js_sched.scheduler.recover import Recovered, RecoveredLease, recover
from js_sched.scheduler.view import (
    has_cost,
    lease_cost,
    load_counters,
    load_view,
    request,
    reservation,
    set_cost,
    state,
)
from js_sched.testing import is_done
from js_sched.testing_load import GIB, Point, Rig, caps, make, w, warm
from js_sched.testing_place import (
    Placed,
    assert_hold,
    assert_no_hold,
    assert_on,
    hint,
    more_started,
    node,
    place_on,
    plain_request,
    restarted,
    worker_up,
)
from js_types.sched import (
    Failure,
    FarmTime,
    LeaseKind,
    LeaseId,
    OperationId,
    Outcome,
    WaiterId,
)
from js_types.sched.usage import LeaseCost, key_hash


def _cost_of(p: Placed, grant_at: Int) raises -> LeaseCost:
    """The cost the grant `grant_at` should carry: 500 m, 2 GiB predicted, an 8
    GiB limit, warm, not a retry, and the hash of its key."""
    var key = request(p.s, p.grants[grant_at].operation).value().key.copy()
    return LeaseCost(
        cpu_millis=500,
        memory_bytes=2 * GIB,
        limit_bytes=8 * GIB,
        cold=False,
        retry=False,
        key_hash=key_hash(key),
    )


def test_the_grant_record_carries_the_cost() raises:
    var p = Placed(3)
    assert_equal(len(p.grants), 3)
    for i in range(len(p.grants)):
        var want = _cost_of(p, i)
        assert_true(want.key_hash != 0)
        assert_true(p.grants[i].cost == want)
        var held = lease_cost(p.s, p.grants[i].lease)
        assert_true(Bool(held))
        assert_true(held.value() == want)


def test_a_restart_keeps_the_admitted_costs_and_sums() raises:
    var a = Placed(5)
    var b = restarted(a.s, a.grants, True)
    for g in a.grants:
        var from_b = lease_cost(b, g.lease)
        var from_a = lease_cost(a.s, g.lease)
        assert_true(Bool(from_b) and Bool(from_a))
        assert_true(from_b.value() == from_a.value())
        var key = request(a.s, g.operation).value().key.copy()
        # The key's hash is part of the cost a restart keeps.
        assert_equal(from_b.value().key_hash, key_hash(key))
    var before = load_view(a.s, w("a")).value().copy()
    var after = load_view(b, w("a")).value().copy()
    assert_true(before == after)
    assert_equal(after.predicted_cpu_millis, 2_500)
    assert_equal(after.predicted_memory_bytes, 10 * GIB)
    assert_true(after.fallback)
    # The same room. Neither worker has sent a reading, so each lease is charged
    # at least 1000 m: five leases and three more fill 8800 m.
    assert_equal(more_started(a.s, 5), 3)
    assert_equal(more_started(b, 5), 3)


def test_a_recovered_lease_with_no_cost_is_charged_its_request() raises:
    var a = Placed(2)
    var b = restarted(a.s, a.grants, False)
    var view = load_view(b, w("a")).value().copy()
    assert_equal(view.predicted_cpu_millis, 2_000)
    assert_equal(view.predicted_memory_bytes, 0)
    var key = request(a.s, a.grants[0].operation).value().key.copy()
    var got = lease_cost(b, a.grants[0].lease)
    assert_true(Bool(got))
    assert_true(
        got.value()
        == LeaseCost(
            cpu_millis=1_000,
            memory_bytes=0,
            limit_bytes=8 * GIB,
            cold=False,
            retry=False,
            key_hash=key_hash(key),
        )
    )


def test_a_lease_recovered_onto_a_registered_worker_is_charged() raises:
    var a = Placed(2)
    var b = Scheduler(2)
    with_load_config(b, LoadConfig())
    worker_up(b, 0, "a", node())
    var operations = List[Recovered]()
    for g in a.grants:
        operations.append(
            Recovered(
                g.operation,
                request(a.s, g.operation).value().copy(),
                WaiterId(value=0),
                Optional[RecoveredLease](
                    RecoveredLease(g.lease, g.worker.copy(), Optional[LeaseCost](g.cost))
                ),
                0,
                Optional[Fate](),
            )
        )
    recover(b, 2, OperationId(value=2), 0, operations^)
    assert_equal(load_view(b, w("a")).value().predicted_cpu_millis, 1_000)


def test_a_recovered_lease_keeps_its_retry_mark() raises:
    var a = Placed(2)
    var grants = a.grants.copy()
    grants[0].cost.retry = True
    var b = restarted(a.s, grants, True)
    var first = lease_cost(b, grants[0].lease)
    var second = lease_cost(b, grants[1].lease)
    assert_true(Bool(first) and Bool(second))
    assert_true(first.value() == grants[0].cost)
    assert_true(first.value().retry)
    assert_false(first.value().cold)
    assert_false(second.value().retry)


def test_a_worker_charged_by_prediction_alone_charges_a_key_with_a_curve_flat_and_counts_it() raises:
    var s = Scheduler(1)
    with_load_config(s, LoadConfig())
    # A curve source that knows a curve for every key.
    var every = CurveBook()
    var one = List[Point]()
    one.append(Point(0, 0))
    every.set_all(make(one, 5))
    with_curves(s, every^)
    var plain = load_view(Placed(3).s, w("a")).value().copy()
    var t = FarmTime.from_millis(0)
    worker_up(s, 0, "a", node())
    for i in range(3):
        var req = plain_request("load", UInt64(i), 8 * GIB)
        _ = apply(s, Input.new(t, Event.Submit(WaiterId(value=UInt64(i)), req^)))
        set_cost(s, OperationId(value=UInt64(i)), warm(500, 2 * GIB))
    _ = feed(s, t, Event.Tick())
    assert_true(load_view(s, w("a")).value() == plain)
    assert_equal(load_counters(s).curve_flat, 3)


def test_an_action_at_the_whole_hosts_memory_holds_no_worker() raises:
    var r = Rig.on()
    r.up("a", node())
    r.window("a", 8_000, 0, List[LeaseId]())
    r.window("a", 8_000, 0, List[LeaseId]())
    var big = r.action(8_000, 32 * GIB, hint(warm(8_000, 0)))
    assert_equal(len(r.tick()), 0)
    assert_no_hold(r, big)
    assert_equal(load_counters(r.s).blocked, 1)


def test_a_head_does_not_hold_the_worker_a_whole_machine_lease_holds() raises:
    var r = Rig.on()
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    r.up_with("a", node(), caps("container").with_drivers(drivers))
    r.up_with("b", node(), caps("container").with_drivers(drivers))
    var only_b = List[String]()
    only_b.append("b")
    var only_a = List[String]()
    only_a.append("a")
    place_on(r, "a", only_b, 4, 1_000)
    place_on(r, "b", only_a, 4, 1_000)
    var q = r.request(LeaseKind.WholeMachine, 8_000, 32 * GIB)
    q.resources = node()
    var whole_op = r.submit(q^)
    var head = r.action(6_000, 4 * GIB, hint(warm(6_000, 0)))
    _ = r.round(1_000)
    var held = reservation(r.s, whole_op)
    assert_true(Bool(held))
    assert_equal(held.value().as_str(), "a")
    assert_hold(r, head, "b")


def test_a_head_does_not_hold_a_worker_it_avoids() raises:
    var r = Rig.on()
    r.up("a", node())
    var head = r.action(6_000, 4 * GIB, hint(warm(6_000, 0)))
    var first = r.round(1_000)
    assert_on(first, "a")
    r.up("b", node())
    for _ in range(8):
        _ = r.action(1_000, 4 * GIB, hint(warm(1_000, 0)))
    var smalls = r.round(1_000)
    assert_equal(len(smalls), 8)
    var on_b = 0
    for s in smalls:
        if s.worker == w("b"):
            on_b += 1
    assert_true(on_b >= 5)
    r.end(first[0], Outcome.Failed(Failure.NodeMemoryPressure()))
    var starts = r.round(1_000)
    # It waits for `b`.
    for s in starts:
        assert_true(s.operation != head)
    # Not the worker it avoids.
    assert_hold(r, head, "b")


def test_a_blocked_request_that_holds_nothing_leaves_the_pool_hold_to_the_next() raises:
    var r = Rig.on()
    r.up("a", node())
    r.window("a", 8_000, 0, List[LeaseId]())
    r.window("a", 8_000, 0, List[LeaseId]())
    var big = r.action(8_000, 32 * GIB, hint(warm(8_000, 0)))
    var next = r.action(6_000, 4 * GIB, hint(warm(6_000, 0)))
    assert_equal(len(r.tick()), 0)
    assert_no_hold(r, big)
    assert_hold(r, next, "a")


def test_a_prediction_is_held_until_its_finished_operation_is_retired() raises:
    var r = Rig.on()
    r.up("a", node())
    r.baseline("a")
    var bare = r.action(1_000, GIB)
    var op = r.action(1_000, GIB, hint(warm(500, GIB)))
    assert_false(has_cost(r.s, bare))
    assert_true(has_cost(r.s, op))

    var starts = r.tick()
    var found = False
    var at = 0
    for i in range(len(starts)):
        if starts[i].operation == op:
            found = True
            at = i
    # The predicted action starts.
    assert_true(found)
    # Held while it runs.
    assert_true(has_cost(r.s, op))
    r.finish(starts[at])
    assert_true(is_done(state(r.s, op)))
    # Held while the finished operation is kept.
    assert_true(has_cost(r.s, op))

    var retention = FINISHED_RETENTION_NS // 1_000_000
    _ = r.round(retention - 1)
    # Held until the retention is up.
    assert_true(has_cost(r.s, op))
    _ = r.round(1)
    # Retired.
    assert_false(Bool(state(r.s, op)))
    # Gone with the retired operation.
    assert_false(has_cost(r.s, op))


def main() raises:
    test_the_grant_record_carries_the_cost()
    test_a_restart_keeps_the_admitted_costs_and_sums()
    test_a_recovered_lease_with_no_cost_is_charged_its_request()
    test_a_lease_recovered_onto_a_registered_worker_is_charged()
    test_a_recovered_lease_keeps_its_retry_mark()
    test_a_worker_charged_by_prediction_alone_charges_a_key_with_a_curve_flat_and_counts_it()
    test_an_action_at_the_whole_hosts_memory_holds_no_worker()
    test_a_head_does_not_hold_the_worker_a_whole_machine_lease_holds()
    test_a_head_does_not_hold_a_worker_it_avoids()
    test_a_blocked_request_that_holds_nothing_leaves_the_pool_hold_to_the_next()
    test_a_prediction_is_held_until_its_finished_operation_is_retired()
    print("test_admission_place_b: PASS")
