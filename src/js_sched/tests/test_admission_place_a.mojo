# =============================================================================
# test_admission_place_a.mojo: admission by load where it meets placement: the
# ranking of workers by what they are charged, the off setting, the hold a
# blocked head of the queue keeps, and the workers a whole-machine lease or a
# drain is emptying.
#
# The port of the first fourteen tests of crates/js-sched/tests/admission_place.rs
# under their Rust names: workers_are_ranked_by_what_they_are_charged,
# a_worker_booked_past_the_pack_limit_loses_to_one_within_it,
# off_places_by_the_booked_rule_and_on_sums_predicted_memory,
# a_scheduler_built_with_new_places_by_load,
# the_off_switch_places_by_the_booked_rule,
# a_blocked_head_holds_a_worker_and_starts_when_it_empties,
# work_ahead_of_the_head_is_never_held_back,
# one_hold_per_pool_and_the_second_head_waits_its_turn,
# a_blocked_head_does_not_delay_another_pool,
# the_hold_follows_the_smallest_ratio_every_round,
# a_head_blocked_by_the_cold_cap_holds_nothing,
# a_worker_reserved_for_a_whole_machine_lease_takes_no_small_work,
# a_whole_machine_lease_is_not_scored_under_on and
# a_draining_worker_takes_no_small_work. The rest are in test_admission_place_b.
#
# Differences from the Rust tests: the helpers are those of `testing_place`; a
# worker is held to by `assert_hold` and not held by `assert_no_hold`.
#
# Catches: ranking by what is booked when the load is read, and the load rank
# leaking into `Off`; the charge ranking overriding the pack limit; `off`
# reading the load and `on` not applying the sum of predicted memory;
# `Scheduler(term)` keeping the booked rule; a rollback switch that does not
# restore the booked rule; a stream of small actions refilling the node a large
# one waits for; work ahead of the head held back; one hold per request instead
# of per pool; a head holding a worker of another pool; a hold that is sticky or
# does not follow the pick; a head blocked by the cold cap holding a worker; a
# worker reserved for a whole-machine lease or draining taking small work; a
# whole-machine lease scored.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import LoadCounters
from js_sched.harness import feed
from js_sched.input import Event, Input
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import load_counters, reservation, set_cost
from js_sched.testing import needs_os, request_kind
from js_sched.testing_load import GIB, Rig, caps, cold, leases, warm, w
from js_sched.testing_place import (
    Blocked,
    NineBig,
    assert_hold,
    assert_no_hold,
    assert_on,
    assert_on_n,
    config,
    hint,
    names,
    node,
    on_workers,
    place_on,
    where_one_more_goes,
    worker_up,
)
from js_sched.testing_rig import entry
from js_types.sched import (
    FarmTime,
    LeaseKind,
    OperationId,
    Resources,
    WaiterId,
    WorkKey,
)


def test_workers_are_ranked_by_what_they_are_charged() raises:
    # The pack limit is lifted to 1.0x: `b` is booked four of eight cores, so one
    # more lease takes it past the default 0.5x, and this test is about ranking by
    # charge, not about the limit.
    assert_equal(where_one_more_goes(PlacementLoad.On, 4 * GIB, 1_000), "b")
    assert_equal(where_one_more_goes(PlacementLoad.Off, 4 * GIB, 1_000), "a")


def test_a_worker_booked_past_the_pack_limit_loses_to_one_within_it() raises:
    assert_equal(
        where_one_more_goes(
            PlacementLoad.On, 8 * GIB, LoadConfig().pack_limit_permille
        ),
        "a",
    )


def test_off_places_by_the_booked_rule_and_on_sums_predicted_memory() raises:
    var off = NineBig(PlacementLoad.Off)
    var on = NineBig(PlacementLoad.On)
    assert_equal(len(off.workers), 9)
    assert_equal(len(on.workers), 8)
    for i in range(8):
        assert_true(on.operations[i] == off.operations[i])
        assert_true(on.leases[i] == off.leases[i])
        assert_equal(on.workers[i], off.workers[i])
    assert_true(off.counters == LoadCounters())
    assert_equal(on.counters.admitted, 8)
    assert_equal(on.counters.blocked, 1)


def test_a_scheduler_built_with_new_places_by_load() raises:
    var r = Rig.on()
    r.s = Scheduler(1)
    r.up("a", node())
    r.baseline("a")
    for _ in range(12):
        _ = r.action(1_000, GIB, hint(warm(250, 0)))
    assert_equal(len(r.tick()), 12)
    assert_equal(load_counters(r.s).admitted, 12)


def test_the_off_switch_places_by_the_booked_rule() raises:
    var s = Scheduler(1)
    with_load_config(s, config(PlacementLoad.Off))
    worker_up(s, 0, "a", node())
    for n in range(12):
        var request = request_kind(
            WorkKey.new("load", String(n)), LeaseKind.Action, Resources.new(1_000, GIB)
        )
        _ = apply(
            s,
            Input.new(
                FarmTime.from_millis(0),
                Event.Submit(WaiterId(value=UInt64(n)), request^),
            ),
        )
        set_cost(s, OperationId(value=UInt64(n)), warm(250, 0))
    var placed = 0
    for e in feed(s, FarmTime.from_millis(1), Event.Tick()):
        if e.is_start():
            placed += 1
    assert_equal(placed, 8)
    assert_true(load_counters(s) == LoadCounters())


def test_a_blocked_head_holds_a_worker_and_starts_when_it_empties() raises:
    var f = Blocked()
    var head = f.head()
    var starts = f.smalls(4)
    # Nothing is placed on the held worker.
    assert_on(starts, "b", "b", "b", "b")
    assert_hold(f.r, head, "a")
    assert_equal(load_counters(f.r.s).reservations, 1)
    # The next round keeps the hold and counts nothing new.
    starts = f.smalls(2)
    assert_on(starts, "b", "b")
    assert_hold(f.r, head, "a")
    assert_equal(load_counters(f.r.s).reservations, 1)
    # Its leases end: the head starts there, and the hold is gone.
    var held_a = f.held_a.copy()
    f.end(held_a)
    starts = f.r.round(1_000)
    assert_on(starts, "a")
    assert_true(starts[0].operation == head)
    assert_no_hold(f.r, head)
    assert_equal(len(f.held_b), 4)


def test_work_ahead_of_the_head_is_never_held_back() raises:
    var f = Blocked()
    _ = f.smalls(0)
    _ = f.r.action(500, 4 * GIB, hint(warm(500, 0)))
    var head = f.head()
    var starts = f.r.round(1_000)
    # Ahead of the head, on the worker it then holds.
    assert_on(starts, "a")
    assert_hold(f.r, head, "b")


def test_one_hold_per_pool_and_the_second_head_waits_its_turn() raises:
    var f = Blocked()
    var first = f.head()
    var second = f.head()
    var starts = f.smalls(1)
    assert_on(starts, "b")
    assert_hold(f.r, first, "a")
    assert_no_hold(f.r, second)
    assert_equal(load_counters(f.r.s).reservations, 1)
    var held_a = f.held_a.copy()
    f.end(held_a)
    starts = f.r.round(1_000)
    assert_true(starts[0].operation == first)
    # Now it is the head.
    assert_hold(f.r, second, "b")
    assert_equal(load_counters(f.r.s).reservations, 2)


def test_a_blocked_head_does_not_delay_another_pool() raises:
    var f = Blocked()
    var report = List[CapEntry]()
    report.append(entry("arch", "arm64"))
    report.append(entry("os", "macos"))
    var drivers = List[String]()
    drivers.append("container")
    var mac_caps = node_caps_from_report(report).with_drivers(drivers)
    f.r.up_with("m", node(), mac_caps^)
    var mac = needs_os("macos")
    for _ in range(4):
        var q = f.r.request(LeaseKind.Action, 1_000, 4 * GIB)
        q.needs = mac.copy()
        var op = f.r.submit(q^)
        set_cost(f.r.s, op, warm(1_000, 0))
    assert_on(f.r.round(1_000), "m", "m", "m", "m")
    var linux_head = f.head()
    var q = f.r.request(LeaseKind.Action, 6_000, 4 * GIB)
    q.needs = mac^
    var mac_head = f.r.submit(q^)
    set_cost(f.r.s, mac_head, warm(6_000, 0))
    _ = f.r.round(1_000)
    assert_hold(f.r, linux_head, "a")
    assert_hold(f.r, mac_head, "m")
    assert_equal(load_counters(f.r.s).reservations, 2)


def test_the_hold_follows_the_smallest_ratio_every_round() raises:
    var f = Blocked()
    var held_a = f.held_a.copy()
    var held_b = f.held_b.copy()
    f.r.window("a", 6_000, 0, held_a)
    f.r.window("a", 6_000, 0, held_a)
    f.r.window("b", 6_000, 0, held_b)
    f.r.window("b", 6_000, 0, held_b)
    var head = f.head()
    _ = f.r.round(0)
    # A tie: the first name.
    assert_hold(f.r, head, "a")
    assert_equal(load_counters(f.r.s).reservations, 1)
    for _ in range(2):
        f.r.window("a", 6_000, 0, held_a)
        f.r.window("b", 5_500, 0, held_b)
    _ = f.r.round(0)
    # 4% better moves: the hold is not sticky.
    assert_hold(f.r, head, "b")
    assert_equal(load_counters(f.r.s).reservations, 2)
    for _ in range(2):
        f.r.window("a", 6_000, 0, held_a)
        f.r.window("b", 4_500, 0, held_b)
    _ = f.r.round(0)
    # 14% better stays.
    assert_hold(f.r, head, "b")
    assert_equal(load_counters(f.r.s).reservations, 2)


def test_a_head_blocked_by_the_cold_cap_holds_nothing() raises:
    var r = Rig.on()
    r.up("a", node())
    for _ in range(3):
        _ = r.action(1_000, 4 * GIB, hint(cold(1_000, 0)))
    var starts = r.tick()
    # One cold lease per window on 8 cores.
    assert_equal(len(starts), 1)
    var small = r.action(500, 4 * GIB, hint(warm(500, 0)))
    _ = r.tick()
    assert_no_hold(r, small)
    assert_equal(load_counters(r.s).reservations, 0)


def _whole_caps() raises -> NodeCaps:
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    return caps("container").with_drivers(drivers)


def test_a_worker_reserved_for_a_whole_machine_lease_takes_no_small_work() raises:
    var r = Rig.on()
    r.up_with("b", node(), _whole_caps())
    r.baseline("b")
    for _ in range(4):
        _ = r.action(1_000, 4 * GIB, hint(warm(250, 0)))
    _ = r.tick()
    r.up_with("a", node(), _whole_caps())
    _ = r.feed(Event.Cordon(w("b")))
    _ = r.action(250, 4 * GIB, hint(warm(250, 0)))
    var light = r.tick()
    assert_on(light, "a")
    _ = r.feed(Event.Uncordon(w("b")))
    var q = r.request(LeaseKind.WholeMachine, 8_000, 32 * GIB)
    q.resources = node()
    var head = r.submit(q^)
    _ = r.round(1_000)
    var held = reservation(r.s, head)
    assert_true(Bool(held))
    assert_equal(held.value().as_str(), "a")
    for _ in range(6):
        _ = r.action(250, 4 * GIB, hint(warm(250, 0)))
    var starts = r.round(1_000)
    # The emptier worker is the reserved one.
    assert_on_n(starts, "b", 6)
    r.finish(light[0])
    starts = r.round(1_000)
    assert_true(starts[0].operation == head)


def test_a_whole_machine_lease_is_not_scored_under_on() raises:
    var r = Rig(config(PlacementLoad.On))
    r.up_with("a", node(), _whole_caps())
    r.up_with("b", node(), _whole_caps())
    _ = r.feed(Event.Cordon(w("a")))
    _ = r.action(250, 4 * GIB, hint(warm(250, 0)))
    assert_on(r.tick(), "b")
    _ = r.feed(Event.Uncordon(w("a")))
    var before = load_counters(r.s)
    var q = r.request(LeaseKind.WholeMachine, 8_000, 32 * GIB)
    q.resources = node()
    var head = r.submit(q^)
    var starts = r.round(1_000)
    assert_equal(len(starts), 1)
    assert_true(starts[0].operation == head)
    assert_equal(starts[0].worker.as_str(), "a")
    var after = load_counters(r.s)
    assert_equal(after.scored, before.scored)
    assert_equal(after.score_evaluations, before.score_evaluations)


def test_a_draining_worker_takes_no_small_work() raises:
    var r = Rig.on()
    r.up("a", node())
    r.up("b", node())
    _ = r.action(250, 4 * GIB, hint(warm(250, 0)))
    var first = r.tick()
    assert_on(first, "a")
    _ = r.feed(Event.Drain(w("a"), FarmTime.from_millis(3_600_000)))
    for _ in range(5):
        _ = r.action(250, 4 * GIB, hint(warm(250, 0)))
    assert_on_n(r.round(1_000), "b", 5)


def main() raises:
    test_workers_are_ranked_by_what_they_are_charged()
    test_a_worker_booked_past_the_pack_limit_loses_to_one_within_it()
    test_off_places_by_the_booked_rule_and_on_sums_predicted_memory()
    test_a_scheduler_built_with_new_places_by_load()
    test_the_off_switch_places_by_the_booked_rule()
    test_a_blocked_head_holds_a_worker_and_starts_when_it_empties()
    test_work_ahead_of_the_head_is_never_held_back()
    test_one_hold_per_pool_and_the_second_head_waits_its_turn()
    test_a_blocked_head_does_not_delay_another_pool()
    test_the_hold_follows_the_smallest_ratio_every_round()
    test_a_head_blocked_by_the_cold_cap_holds_nothing()
    test_a_worker_reserved_for_a_whole_machine_lease_takes_no_small_work()
    test_a_whole_machine_lease_is_not_scored_under_on()
    test_a_draining_worker_takes_no_small_work()
    print("test_admission_place_a: PASS")
