# =============================================================================
# test_accounting_day.mojo: what a launch costs while it waits and how long a
# machine is billed against the day cap.
#
# The port of the first seven tests of crates/js-scaler/tests/accounting.rs: a
# planned launch counts at its least cost, and a running, orphaned or ended
# machine counts the part of its run inside the last 24 hours. The tests of the
# launches the provider told to wait are in test_accounting_planned.mojo.
#
# Catches: a deferred launch that does not count against the day cap, a machine
# billed for its whole run and not for the window's part of it, and a record
# that stays in the window after it ended a day ago.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held
from js_scaler import Blocked, LaunchMode, Millis, Phase, launchable
from js_scaler.fixtures import DAY, HOUR, MINUTE, SECOND, at, demand, record, request, settings
from js_scaler.record import Record
from js_scaler.testing import Rig, acquires, answered, deferred, launched, small_host, stray


# (ported)
def test_a_planned_retry_is_not_sent_in_plan_mode() raises:
    var made = launched(settings("gpu"))
    made.rig.input.acquired.append(answered(made.plan, deferred(10)))
    _ = made.rig.tick(at(SECOND))
    assert_equal(made.rig.phase(0), Phase.Planned)
    made.rig.input.pools[0].settings.launch = LaunchMode.Plan
    var actions = made.rig.tick(at(20 * SECOND))
    assert_equal(len(acquires(actions)), 0)
    assert_equal(made.rig.phase(0), Phase.Planned)


# (ported)
def test_a_deferred_launch_still_counts_against_the_day_cap() raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = 20
    limits.max_step = 5
    var made = launched(limits^)
    made.rig.input.acquired.append(answered(made.plan, deferred(600)))
    made.rig.input.waiting.append(request("r2"))
    var second = acquires(made.rig.tick(at(5 * SECOND)))
    var retry = acquires(made.rig.tick(at(5 * SECOND + 600 * SECOND)))
    var ids = List[String]()
    ids.append(made.plan.acquire.as_str())
    for plan in second:
        if plan.acquire.as_str() not in ids:
            ids.append(plan.acquire.as_str())
    for plan in retry:
        if plan.acquire.as_str() not in ids:
            ids.append(plan.acquire.as_str())
    assert_equal(len(ids), 1, "machines acquired against a cap of one")


# (ported)
def test_a_planned_launch_counts_at_its_least_cost() raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = 20
    var rig = Rig(limits^)
    assert_true(launchable(rig.state, rig.input, at(0), demand()))
    var waiting = record(Phase.Planned, 60, 0)
    waiting.retry_at = Optional[Millis](at(HOUR))
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(waiting^)
    assert_false(launchable(rig.state, rig.input, at(0), demand()))


# (ported)
def test_a_long_running_machine_counts_for_its_day_inside_the_window() raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = 2000
    var rig = Rig(limits^)
    var a = record(Phase.Registered, 60, 0)
    var b = record(Phase.Registered, 60, 2 * HOUR)
    a.registered = True
    a.offer.cpu_millis = 1000
    b.registered = True
    b.offer.cpu_millis = 1000
    rig.input.hosts.append(small_host(a.name))
    rig.input.hosts.append(small_host(b.name))
    rig.state.records.instances.append(a^)
    rig.state.records.instances.append(b^)
    rig.input.waiting.append(request("r1"))
    assert_equal(len(acquires(rig.tick(at(25 * HOUR)))), 0)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.MaxSpendDay)


# (ported)
def test_an_orphan_counts_for_its_day_inside_the_window() raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = 1000
    var rig = Rig(limits^)
    var found = record(Phase.Orphan, 60, 0)
    var held = List[Held]()
    held.append(stray(found.cloud_id.value()))
    rig.input.pools[0].held = Optional[List[Held]](held^)
    rig.state.records.instances.append(found^)
    rig.input.waiting.append(request("r1"))
    assert_equal(len(acquires(rig.tick(at(25 * HOUR)))), 0)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.MaxSpendDay)


def _leaves_window(gone: UInt64, expected: Int) raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = 15
    var old = record(Phase.Gone, 60, 0)
    old.launched_at = at(DAY - HOUR)
    old.registered = True
    old.gone_at = Optional[Millis](at(gone))
    var rig = Rig(limits^)
    rig.state.records.instances.append(old^)
    rig.input.waiting.append(request("r1"))
    assert_equal(len(acquires(rig.tick(at(2 * DAY)))), expected, String("gone ", gone))


# (ported)
def test_a_record_leaves_the_window_when_it_ended_a_day_ago() raises:
    _leaves_window(DAY, 1)
    _leaves_window(DAY + 1, 0)


def _only_last_day(cap: UInt64, expected: Int) raises:
    var limits = settings("gpu")
    limits.max_spend_per_day = cap
    var rig = Rig(limits^)
    var old = record(Phase.Registered, 60, 0)
    old.registered = True
    old.offer.cpu_millis = 1000
    rig.input.hosts.append(small_host(old.name))
    rig.state.records.instances.append(old^)
    rig.input.waiting.append(request("r1"))
    assert_equal(len(acquires(rig.tick(at(30 * HOUR)))), expected, String(cap))


# (ported)
def test_a_running_machine_counts_only_its_last_24_hours() raises:
    _only_last_day(1455, 1)
    _only_last_day(1454, 0)


def main() raises:
    test_a_planned_retry_is_not_sent_in_plan_mode()
    print("test_a_planned_retry_is_not_sent_in_plan_mode: PASS")
    test_a_deferred_launch_still_counts_against_the_day_cap()
    print("test_a_deferred_launch_still_counts_against_the_day_cap: PASS")
    test_a_planned_launch_counts_at_its_least_cost()
    print("test_a_planned_launch_counts_at_its_least_cost: PASS")
    test_a_long_running_machine_counts_for_its_day_inside_the_window()
    print("test_a_long_running_machine_counts_for_its_day_inside_the_window: PASS")
    test_an_orphan_counts_for_its_day_inside_the_window()
    print("test_an_orphan_counts_for_its_day_inside_the_window: PASS")
    test_a_record_leaves_the_window_when_it_ended_a_day_ago()
    print("test_a_record_leaves_the_window_when_it_ended_a_day_ago: PASS")
    test_a_running_machine_counts_only_its_last_24_hours()
    print("test_a_running_machine_counts_only_its_last_24_hours: PASS")
