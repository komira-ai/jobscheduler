# =============================================================================
# test_whole_node_pick.mojo: which worker a whole-machine request, or an action
# that owns its worker, holds while it waits for the worker to empty: the one
# that empties first by the lease bounds, with and without whole-node settings,
# the per-pool limit of holds, marks that move or stay as the tails cross, and
# the workers a hold never takes. Every time is farm time fed to the scheduler.
#
# The port of crates/js-sched/tests/whole_node_pick.rs: the tests
# `without_settings_the_worker_that_empties_first_is_held`,
# `with_no_wall_times_known_the_fewest_leases_is_held`,
# `without_settings_an_owner_action_holds_the_worker_that_empties_first`,
# `without_settings_the_hold_moves_to_the_worker_that_empties_first`,
# `without_settings_four_owner_actions_in_one_pool_hold_one_worker`,
# `without_settings_two_whole_machine_requests_in_one_pool_hold_one_worker`,
# `with_settings_an_owner_action_holds_the_worker_that_empties_first`,
# `with_settings_an_owner_action_does_not_take_a_worker_whose_lease_is_late`,
# `with_settings_four_owner_actions_in_one_pool_hold_one_worker`,
# `an_owner_action_is_outside_the_whole_node_caps`,
# `a_mark_moves_to_the_worker_whose_tail_becomes_shorter_and_keeps_made`,
# `on_a_tie_the_mark_stays_where_it_is`,
# `at_max_draining_one_a_mark_moves_when_the_tails_cross_and_is_never_dropped`,
# `a_more_urgent_request_does_not_take_a_mark`,
# `a_marked_worker_that_empties_goes_to_its_own_request`,
# `an_owner_action_does_not_take_a_mark`, `a_tie_stays_on_the_lower_name`,
# `at_max_draining_one_the_hold_survives_every_round`,
# `a_worker_a_whole_machine_lease_holds_is_never_marked` and
# `a_worker_a_whole_machine_request_was_placed_on_this_round_is_not_marked`.
#
# Differences from the Rust tests: the rig is `js_sched.testing_whole`; a mark is
# compared field by field (`WholeMark` compares with `==`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.view import next_operation
from js_sched.scheduler.whole_api import whole_mark, whole_wait
from js_sched.testing_whole import Farm, booked, request, secs, t, w
from js_types.sched import LeaseGrant, LeaseKind, OperationId, Qos, WorkerId
from js_whole import WholeNodeConfig


def _plain() -> Farm:
    var s = Scheduler(1)
    with_load_config(s, booked())
    return Farm(s^)


def _with_settings(max_draining: UInt64) -> Farm:
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    cfg.max_draining = max_draining
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, cfg^)
    return Farm(s^)


def _owner(mut f: Farm) raises -> OperationId:
    """Submits an action that owns its worker, and ticks: the operation."""
    f.next_n += 1
    var operation = next_operation(f.s)
    var r = request(f.next_n, LeaseKind.Action)
    r.whole_worker = True
    r.pin = Optional[WorkerId]()
    f.submit(r^)
    assert_equal(len(f.grants()), 0, "no worker is empty")
    return operation


def _one_long_two_short(mut f: Farm) raises:
    """`a` holds two leases that end within a minute, `b` one that runs an hour."""
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    _ = f.lease_on("b", secs(3_600))


def _held(f: Farm, op: OperationId, name: String) -> Bool:
    var held = f.held_for(op)
    return Bool(held) and held.value() == w(name)


def _is_held(f: Farm, op: OperationId) -> Bool:
    return Bool(f.held_for(op))


def test_without_settings_the_worker_that_empties_first_is_held() raises:
    var f = _plain()
    _one_long_two_short(f)
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def test_with_no_wall_times_known_the_fewest_leases_is_held() raises:
    var f = _plain()
    f.worker("a")
    _ = f.place_on("a", Optional[UInt64]())
    _ = f.place_on("a", Optional[UInt64]())
    f.worker("b")
    _ = f.place_on("b", Optional[UInt64]())
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def test_without_settings_an_owner_action_holds_the_worker_that_empties_first() raises:
    var f = _plain()
    _one_long_two_short(f)
    var op = _owner(f)
    assert_true(_held(f, op, "a"))


def test_without_settings_the_hold_moves_to_the_worker_that_empties_first() raises:
    var f = _plain()
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    var long = f.lease_on("a", secs(3_600))
    f.worker("b")
    _ = f.lease_on("b", secs(600))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))
    f.finish(long)
    assert_equal(len(f.grants()), 0)
    assert_true(_held(f, whole, "a"))


def _four_owners(mut f: Farm) raises:
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    names.append("d")
    for name in names:
        f.worker(name)
        _ = f.lease_on(name, secs(600))
    var ops = List[OperationId]()
    for _ in range(4):
        ops.append(_owner(f))
    assert_true(_is_held(f, ops[0]))
    assert_false(_is_held(f, ops[1]))
    assert_false(_is_held(f, ops[2]))
    assert_false(_is_held(f, ops[3]))


def test_without_settings_four_owner_actions_in_one_pool_hold_one_worker() raises:
    var f = _plain()
    _four_owners(f)


def test_without_settings_two_whole_machine_requests_in_one_pool_hold_one_worker() raises:
    var f = _plain()
    f.worker("a")
    var short = f.lease_on("a", secs(300))
    f.worker("b")
    _ = f.lease_on("b", secs(600))
    var first = f.whole()
    var second = f.whole()
    assert_true(_held(f, first, "a"))
    assert_false(_is_held(f, second))
    f.finish(short)
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == first and grants[0].worker == w("a"))
    assert_true(_held(f, second, "b"))


def test_with_settings_an_owner_action_holds_the_worker_that_empties_first() raises:
    var f = _with_settings(4)
    _one_long_two_short(f)
    var op = _owner(f)
    assert_true(_held(f, op, "a"))


def test_with_settings_an_owner_action_does_not_take_a_worker_whose_lease_is_late() raises:
    var f = _with_settings(4)
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    assert_equal(len(f.advance(100_000)), 0)
    _ = f.lease_on("b", secs(30))
    var op = _owner(f)
    assert_true(_held(f, op, "b"))


def test_with_settings_four_owner_actions_in_one_pool_hold_one_worker() raises:
    var f = _with_settings(4)
    _four_owners(f)


def test_an_owner_action_is_outside_the_whole_node_caps() raises:
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(1))))
    var f = Farm(s^)
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    f.worker("b")
    _ = f.lease_on("b", secs(600))
    var whole = f.whole()
    var made = whole_mark(f.s, whole).value().copy()
    assert_true(made.worker == w("a"))
    var op = _owner(f)
    var times = List[UInt64]()
    times.append(10_000)
    times.append(20_000)
    times.append(30_000)
    for ms in times:
        f.at(ms)
        f.beat()
        assert_equal(len(f.grants()), 0)
        assert_true(_held(f, op, "b"))
        assert_true(whole_mark(f.s, whole).value() == made)


def _crossing(mut f: Farm) raises -> LeaseGrant:
    """`a` holds two leases of a minute, `b` an hour-long one and one of 30 s, all
    from farm time zero: the long lease, which makes `b` the dearer to drain until
    it ends."""
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    var long = f.lease_on("b", secs(3_600))
    _ = f.lease_on("b", secs(30))
    return long^


def test_a_mark_moves_to_the_worker_whose_tail_becomes_shorter_and_keeps_made() raises:
    var f = _with_settings(4)
    var long = _crossing(f)
    f.at(5_000)
    f.beat()
    var whole = f.whole()
    var made = whole_mark(f.s, whole).value().copy()
    assert_true(made.worker == w("a"))
    assert_true(made.made == t(5_000))
    assert_true(made.tail_end.value() == t(60_000))
    f.finish(long)
    f.at(10_000)
    f.beat()
    assert_equal(len(f.grants()), 0)
    assert_true(_held(f, whole, "b"))
    var moved = whole_mark(f.s, whole).value().copy()
    assert_true(moved.worker == w("b"))
    assert_true(moved.made == made.made)
    assert_true(moved.tail_end.value() == t(30_000))


def test_on_a_tie_the_mark_stays_where_it_is() raises:
    var f = _with_settings(4)
    f.worker("a")
    var long = f.lease_on("a", secs(600))
    _ = f.lease_on("a", secs(300))
    f.worker("b")
    _ = f.lease_on("b", secs(300))
    _ = f.lease_on("b", secs(300))
    var whole = f.whole()
    var made = whole_mark(f.s, whole).value().copy()
    assert_true(made.worker == w("b"))
    f.finish(long)
    var times = List[UInt64]()
    times.append(10_000)
    times.append(20_000)
    times.append(30_000)
    for ms in times:
        f.at(ms)
        f.beat()
        assert_equal(len(f.grants()), 0)
        assert_true(_held(f, whole, "b"))
        assert_true(whole_mark(f.s, whole).value() == made)


def test_at_max_draining_one_a_mark_moves_when_the_tails_cross_and_is_never_dropped() raises:
    var f = _with_settings(1)
    var long = _crossing(f)
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))
    f.finish(long)
    var times = List[UInt64]()
    times.append(10_000)
    times.append(15_000)
    times.append(20_000)
    times.append(25_000)
    for ms in times:
        f.at(ms)
        f.beat()
        assert_equal(len(f.grants()), 0)
        assert_true(_held(f, whole, "b"))
        var mark = whole_mark(f.s, whole).value().copy()
        assert_true(mark.worker == w("b"))
        assert_false(Bool(whole_wait(f.s, whole)))


def _urgent_whole(mut f: Farm) raises -> OperationId:
    """Submits a whole-machine request at `Interactive`, ahead of every `Ci`
    request in queue order, and ticks: the operation."""
    f.next_n += 1
    var operation = next_operation(f.s)
    var r = request(f.next_n, LeaseKind.WholeMachine)
    r.qos = Qos.Interactive()
    f.submit(r^)
    assert_equal(len(f.grants()), 0, "no worker is empty")
    return operation


def _short_and_long(mut f: Farm) raises -> LeaseGrant:
    """`a` holds a lease of a minute, `b` one of ten."""
    f.worker("a")
    var short = f.lease_on("a", secs(60))
    f.worker("b")
    _ = f.lease_on("b", secs(600))
    return short^


def test_a_more_urgent_request_does_not_take_a_mark() raises:
    var f = _with_settings(2)
    _ = _short_and_long(f)
    var first = f.whole()
    var made = whole_mark(f.s, first).value().copy()
    var urgent = _urgent_whole(f)
    assert_true(_held(f, urgent, "b"))
    assert_true(_held(f, first, "a"))
    assert_true(whole_mark(f.s, first).value() == made)


def test_a_marked_worker_that_empties_goes_to_its_own_request() raises:
    var f = _with_settings(2)
    var short = _short_and_long(f)
    var first = f.whole()
    assert_true(_held(f, first, "a"))
    f.finish(short)
    f.next_n += 1
    var urgent = next_operation(f.s)
    var r = request(f.next_n, LeaseKind.WholeMachine)
    r.qos = Qos.Interactive()
    f.submit(r^)
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == first and grants[0].worker == w("a"))
    assert_true(_held(f, urgent, "b"))


def test_an_owner_action_does_not_take_a_mark() raises:
    var f = _with_settings(2)
    _ = _short_and_long(f)
    var whole = f.whole()
    f.next_n += 1
    var action = next_operation(f.s)
    var r = request(f.next_n, LeaseKind.Action)
    r.qos = Qos.Interactive()
    r.whole_worker = True
    r.pin = Optional[WorkerId]()
    f.submit(r^)
    assert_equal(len(f.grants()), 0, "no worker is empty")
    assert_true(_held(f, action, "b"))
    assert_true(_held(f, whole, "a"))


def test_a_tie_stays_on_the_lower_name() raises:
    var f = _with_settings(1)
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    f.worker("b")
    _ = f.lease_on("b", secs(600))
    var whole = f.whole()
    var times = List[UInt64]()
    times.append(10_000)
    times.append(20_000)
    times.append(30_000)
    for ms in times:
        f.at(ms)
        f.beat()
        assert_equal(len(f.grants()), 0)
        assert_true(_held(f, whole, "a"))


def test_at_max_draining_one_the_hold_survives_every_round() raises:
    var f = _with_settings(1)
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    var whole = f.whole()
    var times = List[UInt64]()
    times.append(10_000)
    times.append(20_000)
    times.append(30_000)
    times.append(40_000)
    for ms in times:
        f.at(ms)
        f.beat()
        assert_equal(len(f.grants()), 0)
        assert_true(_held(f, whole, "a"))
        assert_true(Bool(whole_mark(f.s, whole)))


def test_a_worker_a_whole_machine_lease_holds_is_never_marked() raises:
    var f = _with_settings(2)
    f.worker("a")
    var first = f.submit_whole(Optional[UInt64](secs(60)))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == first and grants[0].worker == w("a"))
    f.start(grants[0])
    f.worker("b")
    _ = f.lease_on("b", secs(3_600))
    var second = f.whole()
    assert_true(_held(f, second, "b"))


def test_a_worker_a_whole_machine_request_was_placed_on_this_round_is_not_marked() raises:
    var f = _with_settings(2)
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("b", secs(3_600))
    var first = f.submit_whole(Optional[UInt64](secs(60)))
    var second = f.submit_whole(Optional[UInt64](secs(60)))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == first and grants[0].worker == w("a"))
    assert_true(_held(f, second, "b"))


def main() raises:
    test_without_settings_the_worker_that_empties_first_is_held()
    test_with_no_wall_times_known_the_fewest_leases_is_held()
    test_without_settings_an_owner_action_holds_the_worker_that_empties_first()
    test_without_settings_the_hold_moves_to_the_worker_that_empties_first()
    test_without_settings_four_owner_actions_in_one_pool_hold_one_worker()
    test_without_settings_two_whole_machine_requests_in_one_pool_hold_one_worker()
    test_with_settings_an_owner_action_holds_the_worker_that_empties_first()
    test_with_settings_an_owner_action_does_not_take_a_worker_whose_lease_is_late()
    test_with_settings_four_owner_actions_in_one_pool_hold_one_worker()
    test_an_owner_action_is_outside_the_whole_node_caps()
    test_a_mark_moves_to_the_worker_whose_tail_becomes_shorter_and_keeps_made()
    test_on_a_tie_the_mark_stays_where_it_is()
    test_at_max_draining_one_a_mark_moves_when_the_tails_cross_and_is_never_dropped()
    test_a_more_urgent_request_does_not_take_a_mark()
    test_a_marked_worker_that_empties_goes_to_its_own_request()
    test_an_owner_action_does_not_take_a_mark()
    test_a_tie_stays_on_the_lower_name()
    test_at_max_draining_one_the_hold_survives_every_round()
    test_a_worker_a_whole_machine_lease_holds_is_never_marked()
    test_a_worker_a_whole_machine_request_was_placed_on_this_round_is_not_marked()
    print("test_whole_node_pick: PASS")
