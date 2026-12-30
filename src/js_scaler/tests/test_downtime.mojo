# =============================================================================
# test_downtime.mojo: what a scaler does with the times in its records when it
# was down for longer than `unknown_hold`. The hosts could not say hello while it
# was down, so the downtime proves nothing about them.
#
# The port of crates/js-scaler/tests/downtime.rs: all four tests.
#
# Catches: a missing host released at the first view after a long downtime, a
# silent host drained at once when its lease is given up after one, records with
# no last step that give no span to take away, and a step that changes nothing
# but writes the time.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_scaler import Phase, Millis
from js_scaler.fixtures import HOUR, MINUTE, SECOND, at, settings
from js_scaler.input import HostFacts
from js_scaler.testing import count, kind_text, only_saves, registered, restart
from js_types import HostState


# (ported)
def test_a_missing_host_is_not_released_at_the_first_view_after_a_long_downtime() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts = List[HostFacts]()
    assert_equal(kind_text(made.rig.tick(at(10 * SECOND))), "Save")

    var again = restart(made.rig, settings("gpu"))
    var back = 40 * MINUTE
    var actions = again.tick(at(back))
    assert_equal(count(actions, "Release"), 0)
    assert_equal(again.phase(0), Phase.Registered)

    var almost = again.tick(at(back + 30 * MINUTE - 1))
    assert_equal(count(almost, "Release"), 0)
    var released = again.tick(at(back + 30 * MINUTE))
    assert_equal(count(released, "Release"), 1)


# (ported)
def test_a_silent_host_is_not_drained_when_its_lease_is_given_up_after_a_long_downtime() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    made.rig.input.hosts[0].busy = True
    assert_equal(kind_text(made.rig.tick(at(10 * SECOND))), "Save")

    var again = restart(made.rig, settings("gpu"))
    again.input.hosts[0].state = HostState.Awaiting
    var back = 40 * MINUTE
    var actions = again.tick(at(back))
    assert_equal(count(actions, "Drain") + count(actions, "ReleaseHost"), 0)

    again.input.hosts[0].busy = False
    again.input.hosts[0].lease_given_up = True
    var later = again.tick(at(back + MINUTE))
    assert_equal(count(later, "Drain") + count(later, "ReleaseHost"), 0)
    assert_equal(again.phase(0), Phase.Registered)

    var drained = again.tick(at(back + 30 * MINUTE))
    assert_equal(count(drained, "Drain"), 1)


# (ported)
def test_records_without_a_last_step_begin_the_count_at_the_first_step() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    made.rig.input.hosts[0].lease_given_up = True
    assert_equal(kind_text(made.rig.tick(at(10 * SECOND))), "Save")
    made.rig.state.records.last_step = Optional[Millis]()

    var again = restart(made.rig, settings("gpu"))
    var back = 3 * HOUR
    assert_equal(count(again.tick(at(back)), "Drain"), 0)
    assert_equal(len(again.state.silent), 1)
    assert_true(again.state.silent.value_at(0) == at(back))
    assert_true(only_saves(again.tick(at(back + 30 * MINUTE - 1))))
    var actions = again.tick(at(back + 30 * MINUTE))
    assert_equal(count(actions, "Drain"), 1)


# (ported)
def test_a_step_that_changes_nothing_writes_nothing() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    made.rig.input.hosts[0].lease_given_up = True
    assert_equal(kind_text(made.rig.tick(at(10 * SECOND))), "Save")
    assert_equal(len(made.rig.tick(at(20 * SECOND))), 0)
    assert_true(made.rig.state.records.last_step.value() == at(10 * SECOND))


def main() raises:
    test_a_missing_host_is_not_released_at_the_first_view_after_a_long_downtime()
    test_a_silent_host_is_not_drained_when_its_lease_is_given_up_after_a_long_downtime()
    test_records_without_a_last_step_begin_the_count_at_the_first_step()
    test_a_step_that_changes_nothing_writes_nothing()
    print("test_downtime: PASS")
