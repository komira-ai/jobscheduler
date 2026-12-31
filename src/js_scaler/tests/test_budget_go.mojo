# =============================================================================
# test_budget_go.mojo: the go of a pool and `live_until`: when a go begins and
# ends, that the step writes it only when it changes, that a pool past
# `live_until` launches nothing and drains nothing, and that the go and its
# expiry hold across a restart.
#
# The port of crates/js-scaler/tests/budget_go.rs: all eight tests. Each test
# drives the pure `step` on a time it names; none reads a clock.
#
# Catches: a go written on every tick, a go that moves, a go for a pool that
# launched nothing, a go that outlives a switch to plan, an expiry one step late,
# an expiry that cuts work, a go begun again at every restart, an expiry the
# restart forgets, a go lost in the file or written into every file, and a retry
# that begins a go on its own.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import (
    Action,
    Blocked,
    Go,
    LaunchMode,
    Millis,
    Phase,
    Record,
    Records,
    Settings,
    decode_records,
    encode_records,
    launchable,
)
from js_scaler.fixtures import DAY, HOUR, MINUTE, SECOND, at, demand, record, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import (
    Registered,
    Rig,
    acquires,
    kind_text,
    registered,
    restart,
)


def _until_an_hour() -> Settings:
    """Live settings whose go ends an hour in."""
    var made = settings("gpu")
    made.live_until = Optional[Millis](at(HOUR))
    return made^


def _waiting(*ids: String) raises -> List[Waiting]:
    var out = List[Waiting]()
    for id in ids:
        out.append(request(id))
    return out^


def _go_is(rig: Rig, want: Go) -> Bool:
    var held = rig.state.records.go.get("gpu")
    return Bool(held) and held.value() == want


# (ported)
def test_the_first_launch_writes_the_go_and_quiet_steps_write_nothing() raises:
    var rig = Rig(settings("gpu"))
    assert_equal(len(rig.tick(at(0))), 0)
    assert_equal(len(rig.state.records.go), 0)
    rig.input.waiting = _waiting("r1")
    assert_equal(kind_text(rig.tick(at(MINUTE))), "Save,Acquire")
    var go = Go(at(MINUTE), 0)
    assert_true(_go_is(rig, go))
    rig.input.waiting = _waiting("r1", "r2")
    _ = rig.tick(at(HOUR))
    assert_true(_go_is(rig, go))

    var in_plan = settings("gpu")
    in_plan.launch = LaunchMode.Plan
    var plan = Rig(in_plan^)
    plan.input.waiting = _waiting("r1")
    assert_equal(len(plan.tick(at(MINUTE))), 0)
    assert_equal(len(plan.state.records.go), 0)


# (ported)
def test_a_pool_switched_to_plan_loses_its_go_and_the_next_go_begins_again() raises:
    var rig = Rig(settings("gpu"))
    rig.input.waiting = _waiting("r1")
    _ = rig.tick(at(0))
    var held = rig.state.records.go.get("gpu").value()
    held.settled = 500
    rig.state.records.go.insert(String("gpu"), held)
    rig.input.pools[0].settings.launch = LaunchMode.Plan
    assert_true(rig.tick(at(HOUR))[0].is_kind(Action.SAVE))
    assert_equal(len(rig.state.records.go), 0)
    rig.input.pools[0].settings.launch = LaunchMode.Live
    rig.input.waiting = _waiting("r1", "r2")
    _ = rig.tick(at(2 * HOUR))
    assert_true(_go_is(rig, Go(at(2 * HOUR), 0)))


# (ported)
def test_a_pool_past_live_until_launches_nothing() raises:
    for which in range(3):
        var now = HOUR - 1
        var launches = 1
        var mode = LaunchMode.Live
        if which == 1:
            now = HOUR
            launches = 0
            mode = LaunchMode.Plan
        elif which == 2:
            now = HOUR + DAY
            launches = 0
            mode = LaunchMode.Plan
        var limits = _until_an_hour()
        assert_equal(limits.mode(at(now)), mode, String(now))
        var rig = Rig(limits^)
        rig.input.waiting = _waiting("r1")
        var allowed = launchable(rig.state, rig.input, at(now), demand())
        assert_equal(allowed, launches == 1, String("launchable at ", now))
        var actions = rig.tick(at(now))
        assert_equal(len(acquires(actions)), launches, String("launches at ", now))
        if launches == 0:
            assert_equal(rig.state.blocked.get("gpu").value(), Blocked.Plan)
            assert_equal(len(rig.state.plan), 1)
            assert_equal(len(rig.state.records.go), 0)


# (ported)
def test_the_end_of_a_go_drains_and_releases_nothing() raises:
    var made = registered(_until_an_hour(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    assert_true(made.rig.state.records.go.contains("gpu"))
    var actions = made.rig.tick(at(2 * HOUR))
    assert_equal(kind_text(actions), "Save")
    assert_equal(len(made.rig.state.records.go), 0)
    assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(len(made.rig.tick(at(3 * HOUR))), 0)


# (ported)
def test_the_go_and_its_end_hold_across_a_restart() raises:
    var rig = Rig(_until_an_hour())
    rig.input.waiting = _waiting("r1")
    assert_equal(len(acquires(rig.tick(at(MINUTE)))), 1)

    var back = restart(rig, _until_an_hour())
    back.input.waiting = _waiting("r1", "r2")
    var launched = acquires(back.tick(at(HOUR - MINUTE)))
    assert_equal(len(launched), 1)
    assert_true(back.state.records.go.get("gpu").value().at == at(MINUTE))

    var late = restart(back, _until_an_hour())
    late.input.waiting = _waiting("r1", "r2", "r3")
    var actions = late.tick(at(HOUR + MINUTE))
    assert_equal(len(acquires(actions)), 0)
    assert_equal(late.state.blocked.get("gpu").value(), Blocked.Plan)
    assert_equal(len(late.state.records.go), 0)


# (ported)
def test_the_go_is_in_the_records_file_only_when_there_is_one() raises:
    var records = Records()
    assert_false(encode_records(records).find("\"go\"").or_else(-1) >= 0)
    records.go.insert(String("gpu"), Go(at(5), 7))
    var text = encode_records(records)
    assert_true(text.find("\"go\"").or_else(-1) >= 0)
    assert_true(decode_records(text) == records)


# (ported)
def test_only_the_caps_have_a_name_on_the_status() raises:
    assert_equal(Blocked.MaxInstances.cap_name().value(), "max_instances")
    assert_equal(Blocked.MaxSpend.cap_name().value(), "max_spend")
    assert_equal(Blocked.MaxSpendDay.cap_name().value(), "max_spend_day")
    assert_equal(Blocked.MaxSpendTotal.cap_name().value(), "max_spend_total")
    assert_false(Bool(Blocked.Plan.cap_name()))
    assert_false(Bool(Blocked.BootFailed.cap_name()))
    assert_false(Bool(Blocked.Unpriced.cap_name()))


# (ported)
def test_a_retry_of_a_planned_launch_begins_no_go() raises:
    var rig = Rig(settings("gpu"))
    var waiting = record(Phase.Planned, 60, 0)
    waiting.retry_at = Optional[Millis](at(SECOND))
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(waiting^)
    rig.input.waiting = _waiting("r1")
    var actions = rig.tick(at(2 * SECOND))
    assert_equal(len(acquires(actions)), 1)
    assert_equal(len(rig.state.records.go), 0)


def main() raises:
    test_the_first_launch_writes_the_go_and_quiet_steps_write_nothing()
    test_a_pool_switched_to_plan_loses_its_go_and_the_next_go_begins_again()
    test_a_pool_past_live_until_launches_nothing()
    test_the_end_of_a_go_drains_and_releases_nothing()
    test_the_go_and_its_end_hold_across_a_restart()
    test_the_go_is_in_the_records_file_only_when_there_is_one()
    test_only_the_caps_have_a_name_on_the_status()
    test_a_retry_of_a_planned_launch_begins_no_go()
    print("test_budget_go: PASS")
