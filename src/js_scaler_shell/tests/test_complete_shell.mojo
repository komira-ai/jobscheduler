# =============================================================================
# test_complete_shell.mojo: when the shell vouches for the registry's view of its
# hosts after a restart of the server: not before every host it knows of has had
# the time to say hello again, and never later than the quiet time.
#
# The port of crates/js-lease-server/tests/scaler/complete.rs (five tests; its herd
# test is not ported, see the return notes) over the recording fake of
# `js_scaler_shell.testing`. Each test starts a scaler at the current time, as a
# restarted server does (`restart`), and ticks it every 5 seconds (`run_for`). Time
# is a `ManualClock`; nothing sleeps. (`test_complete.mojo` is the unit tests of the
# rule; this file is the shell's use of it.)
#
# Catches: the release of a healthy machine whose agent was still in its longest
# backoff when the view began to count, a view that never completes (a dead machine
# would be paid for for ever), one that completes at the floor with the host
# unheard, a release at the first complete view, a heard set that outlives the
# restart or a roster that leaves out the scaler's own records, a start taken once
# for the process or from the first scaler, and a wall-clock correction at boot that
# completes the view at once and lets a booting machine be released.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import Phase, Records
from js_scaler_shell.complete import REGISTRY_FLOOR_NS, REGISTRY_QUIET_NS
from js_scaler_shell.testing import (
    StdRig,
    TestScaler,
    count_prefix,
    joined,
    live,
    mins,
    record,
    records_of,
    restart,
    restart_capped,
    rig,
    run_for,
    secs,
    view,
)

comptime STEP: UInt64 = 5_000_000_000
"""The time between two ticks."""

comptime BOOT_HOLD: UInt64 = 5 * 60 * 1_000_000_000
"""The boot hold of the test pool: a third of its boot timeout of 15 minutes."""


def _until_complete(r: StdRig, scaler: TestScaler) raises -> UInt64:
    """Ticks `scaler` every `STEP` until it vouches for the view, and says how
    long that took from its first tick. Fails if it never does."""
    scaler.tick()
    var elapsed = UInt64(0)
    while not scaler.registry_complete():
        assert_true(elapsed < 2 * REGISTRY_QUIET_NS, "the view never completes")
        run_for(r, scaler, STEP)
        elapsed += STEP
    return elapsed


def _overdue() raises -> Records:
    """A pool of one machine that was launched before the restart, is past its boot
    timeout and whose host the registry does not show."""
    return records_of(record("js-boot", Phase.Booting))


def _first_phase(scaler: TestScaler) -> Phase:
    return scaler.state().records.instances[0].phase


def test_a_hello_just_before_the_floor_registers_a_machine_past_its_boot_timeout() raises:
    """(ported) The host says hello late: a machine launched 16 minutes before the
    restart, whose host is not shown, is held while the view is incomplete, and its
    hello one tick before the floor registers it: no release, no cooldown."""
    var r = rig(Records(), live())
    r.advance(mins(16))
    var scaler = restart(r, _overdue())
    scaler.tick()
    run_for(r, scaler, REGISTRY_FLOOR_NS - 2 * STEP)
    assert_false(scaler.registry_complete())
    assert_true(_first_phase(scaler) == Phase.Booting)

    r.world[].hosts = [view("js-boot")]
    run_for(r, scaler, STEP)
    assert_false(scaler.registry_complete())
    run_for(r, scaler, STEP)
    assert_true(scaler.registry_complete())
    assert_true(_first_phase(scaler) == Phase.Registered)
    assert_equal(len(scaler.state().records.cooldowns), 0)
    assert_equal(count_prefix(r.log(), "release:"), 0, joined(r.log()))


def test_a_machine_nobody_hears_from_is_released_once_the_quiet_time_has_passed() raises:
    """(ported) With no hello at all the same machine is not released before the
    quiet time, and then only once its host has also been missing from complete
    views for the boot hold (a third of the boot timeout, five minutes), counted
    from the first complete view."""
    var r = rig(Records(), live())
    r.advance(mins(16))
    var scaler = restart(r, _overdue())
    scaler.tick()
    run_for(r, scaler, REGISTRY_QUIET_NS - STEP)
    assert_false(scaler.registry_complete())
    assert_true(_first_phase(scaler) == Phase.Booting)

    run_for(r, scaler, STEP)
    assert_true(scaler.registry_complete())
    assert_true(_first_phase(scaler) == Phase.Booting)

    run_for(r, scaler, BOOT_HOLD - STEP)
    assert_true(_first_phase(scaler) == Phase.Booting)
    run_for(r, scaler, STEP)
    assert_true(_first_phase(scaler) == Phase.Releasing)


def test_a_restarted_scaler_waits_for_a_host_the_old_one_had_heard() raises:
    """(ported) A host the old process heard does not count as heard by the new one:
    a registered machine whose host said hello to the first scaler holds the
    second's view open past the floor, and the view completes at the tick that shows
    the host live; and when the host stays silent the quiet time completes it."""
    var r = rig(Records(), live())
    r.world[].hosts = [view("js-a")]
    var before = restart(r, records_of(record("js-a", Phase.Registered)))
    assert_equal(_until_complete(r, before), REGISTRY_FLOOR_NS)

    r.world[].hosts.clear()
    var after = restart(r, records_of(record("js-a", Phase.Registered)))
    after.tick()
    run_for(r, after, REGISTRY_FLOOR_NS)
    assert_false(after.registry_complete())
    r.world[].hosts = [view("js-a")]
    run_for(r, after, STEP)
    assert_true(after.registry_complete())

    r.world[].hosts.clear()
    var silent = restart(r, records_of(record("js-a", Phase.Registered)))
    assert_equal(_until_complete(r, silent), REGISTRY_QUIET_NS)


def test_a_second_restart_a_minute_later_counts_from_its_own_start() raises:
    """(ported) A server restarted twice a minute apart counts the second time from
    its own start: with nothing to wait for, the first completes at the floor, and
    the second is incomplete at the floor less a tick after the minute the first had
    already run."""
    var r = rig(Records(), live())
    var first = restart(r, Records())
    assert_equal(_until_complete(r, first), REGISTRY_FLOOR_NS)

    r.advance(secs(60))
    var second = restart(r, Records())
    second.tick()
    assert_false(second.registry_complete())
    run_for(r, second, REGISTRY_FLOOR_NS - STEP)
    assert_false(second.registry_complete())
    run_for(r, second, STEP)
    assert_true(second.registry_complete())


def test_a_leap_of_the_wall_clock_is_not_counted_as_uptime() raises:
    """(ported) A forward leap of the wall clock is not uptime: the server is told
    to cap what a tick adds at twice its tick interval, and an hour's leap right
    after the bind counts as the cap. The view is incomplete until the floor of
    counted time has passed, the first counted cap included."""
    var cap = 2 * STEP
    var r = rig(Records(), live())
    var scaler = restart_capped(r, Records(), Optional[UInt64](cap))
    r.advance(mins(60))
    scaler.tick()
    assert_false(scaler.registry_complete())
    assert_equal(_until_complete(r, scaler), REGISTRY_FLOOR_NS - cap)


def main() raises:
    test_a_hello_just_before_the_floor_registers_a_machine_past_its_boot_timeout()
    print("test_a_hello_just_before_the_floor_registers_a_machine_past_its_boot_timeout: PASS")
    test_a_machine_nobody_hears_from_is_released_once_the_quiet_time_has_passed()
    print("test_a_machine_nobody_hears_from_is_released_once_the_quiet_time_has_passed: PASS")
    test_a_restarted_scaler_waits_for_a_host_the_old_one_had_heard()
    print("test_a_restarted_scaler_waits_for_a_host_the_old_one_had_heard: PASS")
    test_a_second_restart_a_minute_later_counts_from_its_own_start()
    print("test_a_second_restart_a_minute_later_counts_from_its_own_start: PASS")
    test_a_leap_of_the_wall_clock_is_not_counted_as_uptime()
    print("test_a_leap_of_the_wall_clock_is_not_counted_as_uptime: PASS")
