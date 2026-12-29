# =============================================================================
# test_safety.mojo: what the scaler never releases: a machine whose host may be
# holding work, and, among the silent ones, only the machines whose host books
# nothing.
#
# The port of crates/js-scaler/tests/safety.rs: all seven tests. The Rust
# `silent_given_up` takes a closure; here a numbered change is applied to the
# host.
#
# Catches: a booting machine given up on an incomplete view, a booting machine
# never given up on a complete one, and a silent host that shows work, is held,
# is set aside or is marked releasing with work released or left alone wrongly.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_scaler import Phase
from js_scaler.fixtures import MINUTE, HOUR, SECOND, at, settings
from js_scaler.testing import (
    Registered,
    Rig,
    booting,
    count,
    kind_text,
    only_saves,
    registered,
)
from js_types import HostMark, HostState


# (ported)
def test_a_booting_machine_is_held_by_the_boot_timeout_on_an_incomplete_view() raises:
    var made = booting(settings("gpu"), "i-1")
    made.rig.input.registry_complete = False
    var actions = made.rig.tick(at(15 * MINUTE))
    assert_equal(count(actions, "Release"), 0, kind_text(actions))
    assert_equal(made.rig.phase(0), Phase.Booting)


# (ported)
def test_a_booting_machine_is_given_up_once_the_view_is_complete() raises:
    var made = booting(settings("gpu"), "i-1")
    made.rig.input.registry_complete = False
    _ = made.rig.tick(at(15 * MINUTE))
    made.rig.input.registry_complete = True
    var actions = made.rig.tick(at(15 * MINUTE + SECOND))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_equal(len(made.rig.state.records.cooldowns), 1)


def _silent_given_up(change: Int) raises -> Registered:
    """A rig whose registered host is silent, with the registry's lease flag
    set, and which is then changed by `change`: 0 none, 1 busy with the lease
    held, 2 marked held, 3 busy and marked releasing with the lease held, 4
    marked reserved, 5 marked releasing with the lease held."""
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    made.rig.input.hosts[0].lease_given_up = True
    if change == 1:
        made.rig.input.hosts[0].busy = True
        made.rig.input.hosts[0].lease_given_up = False
    elif change == 2:
        made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Held)
    elif change == 3:
        made.rig.input.hosts[0].busy = True
        made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
        made.rig.input.hosts[0].lease_given_up = False
    elif change == 4:
        made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Reserved)
    elif change == 5:
        made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
        made.rig.input.hosts[0].lease_given_up = False
    return made^


def _assert_left_alone(mut made: Registered) raises:
    """A step sends nothing at all toward a silent host that shows work or is
    held, and leaves its record registered, however long it has been silent.
    The only thing it does is write the time the host was first seen silent."""
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    var laters: List[UInt64] = [3 * SECOND + 30 * MINUTE, 2 * HOUR]
    for later in laters:
        var actions = made.rig.tick(at(later))
        assert_true(only_saves(actions), kind_text(actions))
        assert_equal(made.rig.phase(0), Phase.Registered)


# (ported)
def test_a_silent_host_that_shows_work_is_not_released() raises:
    var made = _silent_given_up(1)
    _assert_left_alone(made)


# (ported)
def test_a_silent_host_marked_held_is_not_released() raises:
    var made = _silent_given_up(2)
    _assert_left_alone(made)


# (ported)
def test_a_silent_host_that_shows_work_is_not_released_although_marked_releasing() raises:
    var made = _silent_given_up(3)
    _assert_left_alone(made)


# (ported)
def test_a_silent_host_marked_reserved_is_left_alone() raises:
    var made = _silent_given_up(4)
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    var laters: List[UInt64] = [3 * SECOND + 30 * MINUTE, 2 * HOUR]
    for later in laters:
        assert_true(only_saves(made.rig.tick(at(later))))
    assert_equal(made.rig.phase(0), Phase.Registered)


# (ported)
def test_a_silent_host_marked_releasing_is_released() raises:
    var made = _silent_given_up(5)
    assert_equal(count(made.rig.tick(at(3 * SECOND)), "Release"), 0)
    assert_equal(count(made.rig.tick(at(3 * SECOND + 30 * MINUTE - 1)), "Release"), 0)
    var actions = made.rig.tick(at(3 * SECOND + 30 * MINUTE))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(made.rig.phase(0), Phase.Releasing)


def main() raises:
    test_a_booting_machine_is_held_by_the_boot_timeout_on_an_incomplete_view()
    test_a_booting_machine_is_given_up_once_the_view_is_complete()
    test_a_silent_host_that_shows_work_is_not_released()
    test_a_silent_host_marked_held_is_not_released()
    test_a_silent_host_that_shows_work_is_not_released_although_marked_releasing()
    test_a_silent_host_marked_reserved_is_left_alone()
    test_a_silent_host_marked_releasing_is_released()
    print("test_safety: PASS")
