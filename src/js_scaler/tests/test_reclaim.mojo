# =============================================================================
# test_reclaim.mojo: a machine the provider says it reclaimed, by a notice of
# its own (`Input.reclaimed`) rather than in a list: it takes the route of a
# machine a list shows preempted, whatever the list says, and is released and
# counted once however many times it is named.
#
# The port of crates/js-scaler/tests/reclaim.rs: all five tests.
#
# Catches: a notice the step ignores, a notice that waits for the list, a notice
# and a list that count one reclaim twice, a notice read only alongside a list,
# a notice that handles registered machines only, a notice that acts on the
# wrong record, and a duplicate notice that strikes twice.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Held, HostStatus
from js_scaler import Blocked, Brake, Phase
from js_scaler.fixtures import SECOND, MINUTE, at, settings
from js_scaler.testing import booting, count, kind_text, listed, registered
from js_types import HostMark


def _failures(brake_of: Optional[Brake]) -> UInt32:
    if brake_of:
        return brake_of.value().failures
    return 0


def _held_of(var one: Held) -> Optional[List[Held]]:
    var all = List[Held]()
    all.append(one^)
    return Optional[List[Held]](all^)


def _notice(*ids: String) -> List[String]:
    var out = List[String]()
    for each in ids:
        out.append(each)
    return out^


# (ported)
def test_a_reclaimed_registered_machine_is_released_at_once_and_counted_once() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.pools[0].held = _held_of(listed(made.plan, "i-1", HostStatus.Active()))
    made.rig.input.reclaimed = _notice("i-1")
    var actions = made.rig.tick(at(3 * SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 1)
    assert_equal(len(made.rig.state.records.cooldowns), 0)

    made.rig.input.pools[0].held = _held_of(listed(made.plan, "i-1", HostStatus.Preempted()))
    made.rig.input.reclaimed = _notice("i-1")
    var again = made.rig.tick(at(4 * SECOND))
    assert_equal(kind_text(again), "Release")
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 1)


# (ported)
def test_a_notice_is_acted_on_when_the_list_failed() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.pools[0].held = Optional[List[Held]]()
    made.rig.input.reclaimed = _notice("i-1")
    var actions = made.rig.tick(at(3 * SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 1)


# (ported)
def test_a_reclaimed_booting_or_draining_machine_takes_the_list_route() raises:
    var booted = booting(settings("gpu"), "i-1")
    booted.rig.input.pools[0].held = _held_of(listed(booted.plan, "i-1", HostStatus.Booting()))
    booted.rig.input.reclaimed = _notice("i-1")
    var actions = booted.rig.tick(at(booted.last + SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(booted.rig.phase(0), Phase.Releasing)
    assert_equal(booted.rig.state.blocked.get("gpu").value(), Blocked.BootFailed)

    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    var now = 2 * SECOND + 10 * MINUTE
    _ = made.rig.tick(at(now))
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    _ = made.rig.tick(at(now + SECOND))
    assert_equal(made.rig.phase(0), Phase.Draining)
    made.rig.input.reclaimed = _notice("i-1")
    var released = made.rig.tick(at(now + 2 * SECOND))
    assert_equal(count(released, "Release"), 1)
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 1)


# (ported)
def test_a_notice_for_an_unknown_or_ending_machine_changes_nothing() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.pools[0].held = _held_of(listed(made.plan, "i-1", HostStatus.Active()))
    made.rig.input.reclaimed = _notice("i-9")
    var actions = made.rig.tick(at(3 * SECOND))
    assert_equal(count(actions, "Release"), 0)
    assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 0)

    made.rig.input.reclaimed = _notice("i-1")
    _ = made.rig.tick(at(4 * SECOND))
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 1)
    made.rig.input.reclaimed = _notice("i-1")
    var again = made.rig.tick(at(5 * SECOND))
    assert_equal(kind_text(again), "Release")
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 1)


# (ported)
def test_a_machine_named_twice_in_one_step_is_released_once() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.pools[0].held = _held_of(listed(made.plan, "i-1", HostStatus.Preempted()))
    made.rig.input.reclaimed = _notice("i-1", "i-1")
    var actions = made.rig.tick(at(3 * SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(_failures(made.rig.state.records.brake.get("gpu")), 1)


def main() raises:
    test_a_reclaimed_registered_machine_is_released_at_once_and_counted_once()
    test_a_notice_is_acted_on_when_the_list_failed()
    test_a_reclaimed_booting_or_draining_machine_takes_the_list_route()
    test_a_notice_for_an_unknown_or_ending_machine_changes_nothing()
    test_a_machine_named_twice_in_one_step_is_released_once()
    print("test_reclaim: PASS")
