# =============================================================================
# test_hardening_hold.mojo: what the shell's duties lean on: a booting machine is
# not given up on at the first view after a restart, a stale run does not keep a
# given-up host from being released, and a host with no known shape is not
# judged.
#
# The port of the first seven tests of crates/js-scaler/tests/hardening.rs. The
# price of zero and the silent and missing times that survive a restart are in
# test_hardening_times.mojo.
#
# Catches: a booting machine given up on at the first complete view after a
# restart, a hold that an incomplete view resets, a silent host with stale runs
# that is never released or one that is released while its lease is booked or it
# is set aside, and a host with no known shape that is condemned or covers a
# request.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_scaler import Blocked, CooldownReason, Phase, Records, State
from js_scaler.fixtures import (
    DAY,
    HOUR,
    MINUTE,
    SECOND,
    at,
    host,
    record,
    request,
    settings,
)
from js_scaler.input import Waiting
from js_scaler.testing import (
    Registered,
    Rig,
    acquires,
    booting,
    count,
    kind_text,
    only_saves,
    registered,
)
from js_types import HostMark, HostState

# The name of the machine `record(Phase.Booting, 60, 0)` describes.
comptime BOOTER = "js-made-0-60"

# The boot hold of the default settings: a third of `boot_timeout`.
comptime BOOT_HOLD: UInt64 = 5 * MINUTE


def _restarted_booting() raises -> Rig:
    """A scaler that has just started with a booting machine launched at the
    start of the tests on its records and nothing shown by the registry."""
    var rig = Rig(settings("gpu"))
    var records = Records()
    records.instances.append(record(Phase.Booting, 60, 0))
    rig.state = State.new(records^)
    return rig^


def _assert_kept(mut rig: Rig, now: UInt64) raises:
    """Asserts that the step to `now` releases nothing and starts no cooldown."""
    var actions = rig.tick(at(now))
    assert_equal(len(actions), 0, kind_text(actions))
    assert_equal(rig.phase(0), Phase.Booting)
    assert_equal(len(rig.state.records.cooldowns), 0)


# (ported)
def test_a_booting_machine_is_not_given_up_on_at_the_first_view_after_a_restart() raises:
    var rig = _restarted_booting()
    _assert_kept(rig, 20 * MINUTE)
    _assert_kept(rig, 20 * MINUTE + BOOT_HOLD - 1)
    var actions = rig.tick(at(20 * MINUTE + BOOT_HOLD))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(rig.phase(0), Phase.Releasing)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.BootFailed)
    assert_true(
        rig.state.records.cooldowns.get("gpu").value().reason
        == CooldownReason.BootFailed
    )


# (ported)
def test_a_hello_inside_the_boot_hold_keeps_the_machine() raises:
    var rig = _restarted_booting()
    _assert_kept(rig, 20 * MINUTE)
    rig.input.hosts.append(host(BOOTER, "gpu"))
    var actions = rig.tick(at(20 * MINUTE + 2 * MINUTE))
    assert_equal(count(actions, "Release"), 0)
    assert_equal(rig.phase(0), Phase.Registered)
    assert_equal(len(rig.state.records.cooldowns), 0)

    rig.input.hosts.clear()
    var later = rig.tick(at(20 * MINUTE + 3 * MINUTE))
    assert_equal(count(later, "Release"), 0)


# (ported)
def test_the_boot_hold_counts_complete_views_and_an_incomplete_one_does_not_reset_it() raises:
    var rig = _restarted_booting()
    rig.input.registry_complete = False
    _assert_kept(rig, 20 * MINUTE)
    _assert_kept(rig, 30 * MINUTE)

    rig.input.registry_complete = True
    _assert_kept(rig, 31 * MINUTE)
    rig.input.registry_complete = False
    _assert_kept(rig, 33 * MINUTE)
    rig.input.registry_complete = True
    _assert_kept(rig, 31 * MINUTE + BOOT_HOLD - 1)
    var actions = rig.tick(at(31 * MINUTE + BOOT_HOLD))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(rig.phase(0), Phase.Releasing)


def _lost_mid_job(state: HostState, lease_given_up: Bool) raises -> Registered:
    """A rig whose registered host is silent with `busy` set, as a host that
    went lost in the middle of a job is shown, in `state`."""
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = state
    made.rig.input.hosts[0].busy = True
    made.rig.input.hosts[0].lease_given_up = lease_given_up
    return made^


def _given_up(state: HostState) raises:
    var made = _lost_mid_job(state, True)
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    assert_true(only_saves(made.rig.tick(at(3 * SECOND + 30 * MINUTE - 1))))
    var actions = made.rig.tick(at(3 * SECOND + 30 * MINUTE))
    assert_equal(kind_text(actions), "Save,Drain,ReleaseHost")
    assert_equal(made.rig.phase(0), Phase.Draining)

    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
    var then = made.rig.tick(at(3 * SECOND + 31 * MINUTE))
    assert_equal(kind_text(then), "Save,Release")
    assert_equal(len(made.rig.state.silent_released), 1)
    assert_equal(made.rig.state.silent_released[0], made.plan.name)


# (ported)
def test_a_silent_host_with_stale_runs_is_released_once_its_lease_is_given_up() raises:
    _given_up(HostState.Lost)
    _given_up(HostState.Awaiting)


def _held_whatever_the_time(change: Int) raises:
    """`change`: 0 the registry still books the lease, 1 the host is marked
    held, 2 it is marked reserved."""
    var made = _lost_mid_job(HostState.Lost, True)
    if change == 0:
        made.rig.input.hosts[0].lease_given_up = False
    elif change == 1:
        made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Held)
    else:
        made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Reserved)
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    var times = List[UInt64]()
    times.append(3 * SECOND + 30 * MINUTE)
    times.append(2 * HOUR)
    times.append(2 * DAY)
    for later in times:
        var actions = made.rig.tick(at(later))
        assert_true(only_saves(actions), kind_text(actions))
        assert_equal(made.rig.phase(0), Phase.Registered)


# (ported)
def test_a_silent_host_that_still_books_a_lease_or_is_set_aside_is_held() raises:
    for change in range(3):
        _held_whatever_the_time(change)


def _no_shape(state: HostState) raises:
    var made = booting(settings("gpu"), "i-1")
    var unknown = host(made.plan.name, "gpu")
    unknown.state = state
    unknown.shape = Optional[Offer]()
    unknown.busy = True
    made.rig.input.hosts.append(unknown^)
    var actions = made.rig.tick(at(made.last + SECOND))
    assert_equal(count(actions, "Drain") + count(actions, "ReleaseHost"), 0)
    assert_equal(made.rig.phase(0), Phase.Registered)
    assert_true(made.rig.record(0).registered)
    assert_false(made.rig.record(0).condemned)
    assert_equal(len(made.rig.state.records.cooldowns), 0)
    assert_equal(len(made.rig.state.blocked), 0)


# (ported)
def test_a_host_with_no_known_shape_is_not_condemned() raises:
    _no_shape(HostState.Awaiting)
    _no_shape(HostState.Live)


# (ported)
def test_a_host_with_no_known_shape_covers_nothing() raises:
    var rig = Rig(settings("gpu"))
    var unknown = host("h1", "gpu")
    unknown.shape = Optional[Offer]()
    rig.input.hosts.append(unknown^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    assert_equal(len(acquires(rig.tick(at(0)))), 1)


def main() raises:
    test_a_booting_machine_is_not_given_up_on_at_the_first_view_after_a_restart()
    print("test_a_booting_machine_is_not_given_up_on_at_the_first_view_after_a_restart: PASS")
    test_a_hello_inside_the_boot_hold_keeps_the_machine()
    print("test_a_hello_inside_the_boot_hold_keeps_the_machine: PASS")
    test_the_boot_hold_counts_complete_views_and_an_incomplete_one_does_not_reset_it()
    print("test_the_boot_hold_counts_complete_views_and_an_incomplete_one_does_not_reset_it: PASS")
    test_a_silent_host_with_stale_runs_is_released_once_its_lease_is_given_up()
    print("test_a_silent_host_with_stale_runs_is_released_once_its_lease_is_given_up: PASS")
    test_a_silent_host_that_still_books_a_lease_or_is_set_aside_is_held()
    print("test_a_silent_host_that_still_books_a_lease_or_is_set_aside_is_held: PASS")
    test_a_host_with_no_known_shape_is_not_condemned()
    print("test_a_host_with_no_known_shape_is_not_condemned: PASS")
    test_a_host_with_no_known_shape_covers_nothing()
    print("test_a_host_with_no_known_shape_covers_nothing: PASS")
