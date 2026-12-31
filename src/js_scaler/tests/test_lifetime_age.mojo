# =============================================================================
# test_lifetime_age.mojo: how long a machine may live: `max_age` retires a host
# whether or not it is busy and never cuts its work, and keeps counting across a
# restart.
#
# The port of the first ten tests of crates/js-scaler/tests/lifetime.rs. Each
# drives the pure `step` on a time it names; none reads a clock. The lifetime a
# launch carries is in test_lifetime_cloud.mojo and the churn of short idles in
# test_lifetime_churn.mojo.
#
# Catches: an age that waits for quiet, a retire undone by the busy check of the
# drain, a release of a busy host, an aged host that still claims work, a retire
# that a waiting request or the healing of a lost undrain undoes, a retire sent
# to a host the registry does not hear from, an age counted from the restart and
# not from the launch, and a retire lost in a crash that is not sent again.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import Phase
from js_scaler.fixtures import DAY, HOUR, MINUTE, SECOND, at, request, settings
from js_scaler.input import Waiting
from js_scaler.state import Action
from js_scaler.testing import acquires, count, kind_text, registered, restart
from js_scaler.testing_lifetime import bounded, contains
from js_types import HostMark, HostState


# (ported)
def test_a_host_that_never_goes_idle_is_retired_at_max_age_and_released_when_its_work_ends() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True

    var early = made.rig.tick(at(60 * MINUTE - 1))
    assert_equal(len(early), 0, kind_text(early))
    assert_equal(made.rig.phase(0), Phase.Registered)

    var actions = made.rig.tick(at(60 * MINUTE))
    assert_equal(kind_text(actions), "Save,Retire")
    assert_true(actions[1] == Action.Retire(made.plan.name))
    assert_equal(made.rig.phase(0), Phase.Draining)

    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    for step in range(1, 41):
        var quiet = made.rig.tick(at(60 * MINUTE + UInt64(step) * 10 * MINUTE))
        assert_equal(len(quiet), 0, kind_text(quiet))
        assert_equal(made.rig.phase(0), Phase.Draining)

    made.rig.input.hosts[0].busy = False
    var done = 60 * MINUTE + 41 * 10 * MINUTE
    var released = made.rig.tick(at(done))
    assert_equal(len(released), 1)
    assert_true(released[0] == Action.ReleaseHost(made.plan.name))

    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
    var last = made.rig.tick(at(done + SECOND))
    assert_equal(count(last, "Release"), 1)
    assert_equal(made.rig.phase(0), Phase.Releasing)


# (ported)
def test_without_max_age_a_busy_host_is_never_retired() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    var actions = made.rig.tick(at(5 * DAY))
    assert_equal(len(actions), 0, kind_text(actions))
    assert_equal(made.rig.phase(0), Phase.Registered)


# (ported)
def test_a_host_held_by_a_whole_node_lease_is_retired_at_max_age() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Held)
    var actions = made.rig.tick(at(60 * MINUTE))
    assert_true(actions[1] == Action.Retire(made.plan.name))


# (ported)
def test_an_aged_host_covers_no_request() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.waiting = List[Waiting]()
    made.rig.input.waiting.append(request("r2"))
    var young = made.rig.tick(at(30 * MINUTE))
    assert_equal(len(acquires(young)), 0)
    var actions = made.rig.tick(at(60 * MINUTE))
    assert_equal(count(actions, "Retire"), 1)
    assert_equal(len(acquires(actions)), 1)


# (ported)
def test_a_retiring_host_is_not_taken_back_for_a_request() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    _ = made.rig.tick(at(60 * MINUTE))
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    made.rig.input.waiting = List[Waiting]()
    made.rig.input.waiting.append(request("r2"))
    var actions = made.rig.tick(at(61 * MINUTE))
    assert_equal(count(actions, "Undrain"), 0)
    assert_equal(len(acquires(actions)), 1)
    assert_equal(made.rig.phase(0), Phase.Draining)


# (ported)
def test_an_aged_registered_host_shown_draining_is_retired_not_undrained() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    var actions = made.rig.tick(at(60 * MINUTE))
    assert_equal(count(actions, "Undrain"), 0)
    assert_equal(count(actions, "Retire"), 1)


# (ported)
def test_an_aged_host_the_registry_does_not_hear_from_is_left_to_the_silence_rules() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    var actions = made.rig.tick(at(60 * MINUTE))
    assert_equal(count(actions, "Retire"), 0)
    assert_equal(made.rig.phase(0), Phase.Registered)


# (ported)
def test_max_age_runs_on_across_a_restart() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    _ = made.rig.tick(at(30 * MINUTE))

    var again = restart(made.rig, bounded())
    assert_equal(count(again.tick(at(31 * MINUTE)), "Retire"), 0)
    assert_equal(count(again.tick(at(60 * MINUTE - 1)), "Retire"), 0)
    var actions = again.tick(at(60 * MINUTE))
    assert_true(contains(actions, Action.Retire(made.plan.name)))


# (ported)
def test_the_downtime_counts_toward_max_age() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    _ = made.rig.tick(at(30 * MINUTE))

    var again = restart(made.rig, bounded())
    var actions = again.tick(at(5 * HOUR))
    assert_true(contains(actions, Action.Retire(made.plan.name)))


# (ported)
def test_a_retire_lost_in_a_crash_is_sent_again() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    var first = made.rig.tick(at(60 * MINUTE))
    assert_equal(count(first, "Retire"), 1)

    var again = restart(made.rig, bounded())
    assert_equal(again.phase(0), Phase.Draining)
    # The registry kept no mark: the process died before the call.
    assert_false(Bool(again.input.hosts[0].mark))
    var actions = again.tick(at(60 * MINUTE + 5 * SECOND))
    assert_true(contains(actions, Action.Retire(made.plan.name)))
    assert_equal(again.phase(0), Phase.Draining)


def main() raises:
    test_a_host_that_never_goes_idle_is_retired_at_max_age_and_released_when_its_work_ends()
    print("test_a_host_that_never_goes_idle_is_retired_at_max_age_and_released_when_its_work_ends: PASS")
    test_without_max_age_a_busy_host_is_never_retired()
    print("test_without_max_age_a_busy_host_is_never_retired: PASS")
    test_a_host_held_by_a_whole_node_lease_is_retired_at_max_age()
    print("test_a_host_held_by_a_whole_node_lease_is_retired_at_max_age: PASS")
    test_an_aged_host_covers_no_request()
    print("test_an_aged_host_covers_no_request: PASS")
    test_a_retiring_host_is_not_taken_back_for_a_request()
    print("test_a_retiring_host_is_not_taken_back_for_a_request: PASS")
    test_an_aged_registered_host_shown_draining_is_retired_not_undrained()
    print("test_an_aged_registered_host_shown_draining_is_retired_not_undrained: PASS")
    test_an_aged_host_the_registry_does_not_hear_from_is_left_to_the_silence_rules()
    print("test_an_aged_host_the_registry_does_not_hear_from_is_left_to_the_silence_rules: PASS")
    test_max_age_runs_on_across_a_restart()
    print("test_max_age_runs_on_across_a_restart: PASS")
    test_the_downtime_counts_toward_max_age()
    print("test_the_downtime_counts_toward_max_age: PASS")
    test_a_retire_lost_in_a_crash_is_sent_again()
    print("test_a_retire_lost_in_a_crash_is_sent_again: PASS")
