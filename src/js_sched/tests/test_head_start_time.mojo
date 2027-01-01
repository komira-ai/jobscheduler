# =============================================================================
# test_head_start_time.mojo: which worker a blocked head of the queue holds: the
# one it can start on first. The start time of a partial request is the first
# instant at which its charge fits against the predicate once the leases on the
# worker are released at their ends (the lesser of the estimate and the max wall
# time, or a minute from now for a lease already at or past that end); the
# measured load stays as it is. Every time is farm time fed to the scheduler.
#
# The port of crates/js-sched/tests/head_start_time.rs under the Rust names of
# its fifteen tests (`a_blocked_heads_hold_does_not_take_a_whole_machine_requests_mark`
# to `with_settings_a_head_needing_24_of_32_cores_starts_when_they_free_up`).
#
# Differences from the Rust tests: the rig is `js_sched.testing_head_start` on
# `js_sched.testing_load`; the curves of a test are the scheduler's own
# `CurveBook`, set through the rig; an `Option<&WorkerId>` is an
# `Optional[WorkerId]` read by `_assert_hold`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.input import Event
from js_sched.scheduler.view import head_hold, reservation, set_cost
from js_sched.scheduler.whole_api import whole_mark
from js_sched.testing_head_start import (
    configured,
    eight_on,
    four,
    head,
    lives_of,
    no_lives,
    node,
    one_of,
    owner,
    place_four,
    same_four,
    two_loaded,
    two_loaded_off,
    two_whole_loaded,
    walls,
)
from js_sched.testing_load import GIB, Rig, w, warm
from js_types.sched import LeaseKind, Qos, Resources, WorkerId
from js_types.sched.usage import NodeLoad


def _assert_hold(got: Optional[WorkerId], name: String, msg: String = "") raises:
    assert_true(Bool(got), msg)
    assert_true(got.value() == w(name), msg)


def _assert_no(got: Optional[WorkerId], msg: String = "") raises:
    assert_true(not Bool(got), msg)


def test_a_blocked_heads_hold_does_not_take_a_whole_machine_requests_mark() raises:
    var r = two_whole_loaded()
    var asked = r.request(LeaseKind.WholeMachine, 8_000, 32 * GIB)
    asked.resources = node()
    var whole = r.submit(asked^)
    _ = r.round(1_000)
    _assert_hold(reservation(r.s, whole), "a")
    var marked = whole_mark(r.s, whole)
    assert_true(Bool(marked), "marked")
    var made = marked.take()
    var urgent = r.request(LeaseKind.Action, 6_000, 4 * GIB)
    urgent.qos = Qos.Interactive()
    var hd = r.submit(urgent^)
    set_cost(r.s, hd, warm(6_000, 0))
    for _ in range(2):
        var started = r.round(1_000)
        for s in started:
            assert_true(s.operation != hd and s.operation != whole)
        _assert_hold(head_hold(r.s, hd), "b")
        _assert_hold(reservation(r.s, whole), "a")
        var now = whole_mark(r.s, whole)
        assert_true(Bool(now))
        assert_true(now.value() == made)


def test_the_head_holds_the_worker_where_its_cores_free_up_first() raises:
    var r = two_loaded(no_lives(), 1_000, 1_000)
    walls(r, 0, same_four(200))
    walls(r, 4, four(100, 100, 900, 900))
    var op = head(r, 6_000)
    _ = r.round(1_000)
    _assert_hold(head_hold(r.s, op), "b")


def test_the_start_time_follows_what_is_charged_not_what_is_booked() raises:
    var r = two_loaded(no_lives(), 250, 2_000)
    walls(r, 0, four(100, 900, 900, 900))
    walls(r, 4, same_four(500))
    var op = head(r, 3_000)
    _ = r.round(1_000)
    _assert_hold(head_hold(r.s, op), "b")


def test_a_worker_whose_release_is_unknown_ranks_last() raises:
    var r = two_loaded(no_lives(), 1_000, 1_000)
    walls(r, 4, four(100, 100, 900, 900))
    var op = head(r, 6_000)
    _ = r.round(1_000)
    _assert_hold(head_hold(r.s, op), "b")


def test_with_no_end_known_the_hold_falls_back_to_the_load_order() raises:
    var r = two_loaded(no_lives(), 1_000, 1_000)
    var op = head(r, 6_000)
    _ = r.round(1_000)
    _assert_hold(head_hold(r.s, op), "a")


def test_an_overdue_lease_counts_as_released_a_minute_from_now() raises:
    var r = two_loaded(lives_of(4, 8), 1_000, 1_000)
    walls(r, 0, same_four(700))
    walls(r, 4, same_four(900))
    var op = head(r, 6_000)
    r.ms = 600_000
    _ = r.beat("a", Optional[NodeLoad]())
    _ = r.beat("b", Optional[NodeLoad]())
    _ = r.tick()
    _assert_hold(head_hold(r.s, op), "b")


def test_an_overdue_lease_does_not_start_the_head_before_a_lease_that_ends_in_the_margin() raises:
    var r = two_loaded(lives_of(4, 8), 1_000, 1_000)
    walls(r, 0, same_four(630))
    walls(r, 4, same_four(900))
    var op = head(r, 6_000)
    r.ms = 600_000
    _ = r.beat("a", Optional[NodeLoad]())
    _ = r.beat("b", Optional[NodeLoad]())
    _ = r.tick()
    _assert_hold(head_hold(r.s, op), "a")


def test_the_start_time_uses_the_estimate_when_it_is_earlier_than_the_bound() raises:
    var r = two_loaded(lives_of(4, 6), 1_000, 1_000)
    walls(r, 0, same_four(200))
    walls(r, 4, same_four(900))
    var op = head(r, 6_000)
    _ = r.round(1_000)
    _assert_hold(head_hold(r.s, op), "b")


def test_a_worker_bound_by_measured_load_has_no_start_time() raises:
    var r = Rig.on()
    configured(r)
    r.up("a", node())
    r.up("b", node())
    r.baseline("a")
    r.baseline("b")
    place_four(r, "a", one_of("b"), 1_000, 250)
    place_four(r, "b", one_of("a"), 1_000, 2_000)
    var held_a = r.held("a")
    for _ in range(2):
        r.window("a", 7_000, 0, held_a)
    walls(r, 0, same_four(100))
    walls(r, 4, four(100, 100, 900, 900))
    var op = head(r, 3_000)
    _ = r.round(0)
    _assert_hold(head_hold(r.s, op), "b")


def test_with_settings_an_owner_action_ahead_of_a_head_takes_the_pools_hold() raises:
    var r = two_loaded(no_lives(), 1_000, 1_000)
    var own = owner(r)
    var op = head(r, 6_000)
    _ = r.round(1_000)
    assert_true(Bool(reservation(r.s, own)))
    _assert_no(head_hold(r.s, op))


def test_with_settings_a_head_ahead_of_an_owner_action_takes_the_pools_hold() raises:
    var r = two_loaded(no_lives(), 1_000, 1_000)
    var op = head(r, 6_000)
    var own = owner(r)
    _ = r.round(1_000)
    assert_true(Bool(head_hold(r.s, op)))
    assert_true(not Bool(reservation(r.s, own)))


def test_without_settings_an_owner_action_ahead_of_a_head_takes_the_pools_hold() raises:
    var r = two_loaded_off(1_000, 1_000)
    var own = owner(r)
    var op = head(r, 6_000)
    _ = r.round(1_000)
    assert_true(Bool(reservation(r.s, own)))
    _assert_no(head_hold(r.s, op))


def test_without_settings_a_head_ahead_of_an_owner_action_takes_the_pools_hold() raises:
    var r = two_loaded_off(1_000, 1_000)
    var op = head(r, 6_000)
    var own = owner(r)
    _ = r.round(1_000)
    assert_true(Bool(head_hold(r.s, op)))
    assert_true(not Bool(reservation(r.s, own)))


def test_without_settings_the_head_holds_the_worker_where_its_cores_free_up_first() raises:
    var r = two_loaded_off(1_000, 1_000)
    walls(r, 0, same_four(200))
    walls(r, 4, four(100, 100, 900, 900))
    var op = head(r, 6_000)
    _ = r.round(1_000)
    _assert_hold(head_hold(r.s, op), "b")


def test_with_settings_a_head_needing_24_of_32_cores_starts_when_they_free_up() raises:
    var r = Rig.on()
    configured(r)
    var big = Resources.new(32_000, 128 * GIB)
    r.up("a", big.copy())
    r.up("b", big.copy())
    r.baseline("a")
    r.baseline("b")
    var on_a = eight_on(r, "a", one_of("b"))
    var on_b = eight_on(r, "b", one_of("a"))
    assert_equal(len(on_a) + len(on_b), 16)
    walls(r, 0, same_four(200))
    walls(r, 4, same_four(200))
    walls(r, 8, same_four(100))
    walls(r, 12, four(100, 100, 900, 900))
    var op = head(r, 24_000)
    _ = r.round(1_000)
    _assert_hold(head_hold(r.s, op), "b")
    # At 100 s six of `b`'s leases end.
    r.ms = 100_000
    _ = r.beat("a", Optional[NodeLoad]())
    _ = r.beat("b", Optional[NodeLoad]())
    for i in range(6):
        r.finish(on_b[i])
    var starts = r.tick()
    var found = False
    for s in starts:
        if s.operation == op:
            found = True
            assert_true(s.worker == w("b"))
    assert_true(found)


def main() raises:
    test_a_blocked_heads_hold_does_not_take_a_whole_machine_requests_mark()
    test_the_head_holds_the_worker_where_its_cores_free_up_first()
    test_the_start_time_follows_what_is_charged_not_what_is_booked()
    test_a_worker_whose_release_is_unknown_ranks_last()
    test_with_no_end_known_the_hold_falls_back_to_the_load_order()
    test_an_overdue_lease_counts_as_released_a_minute_from_now()
    test_an_overdue_lease_does_not_start_the_head_before_a_lease_that_ends_in_the_margin()
    test_the_start_time_uses_the_estimate_when_it_is_earlier_than_the_bound()
    test_a_worker_bound_by_measured_load_has_no_start_time()
    test_with_settings_an_owner_action_ahead_of_a_head_takes_the_pools_hold()
    test_with_settings_a_head_ahead_of_an_owner_action_takes_the_pools_hold()
    test_without_settings_an_owner_action_ahead_of_a_head_takes_the_pools_hold()
    test_without_settings_a_head_ahead_of_an_owner_action_takes_the_pools_hold()
    test_without_settings_the_head_holds_the_worker_where_its_cores_free_up_first()
    test_with_settings_a_head_needing_24_of_32_cores_starts_when_they_free_up()
    print("test_head_start_time: PASS")
