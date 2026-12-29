# =============================================================================
# test_periodic.mojo: while a silent or missing time is pending, the scaler
# writes its records now and then even when nothing else changed, so a restart
# loses a bounded part of the time it observed. With nothing pending it writes
# nothing.
#
# The port of crates/js-scaler/tests/periodic.rs: all five tests.
#
# Catches: a pending hold saved at every step or never, a restart that loses
# more than one interval of what was observed, a restarting scaler that never
# reaches the hold, and a write when nothing is pending.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_scaler import Millis
from js_scaler.fixtures import HOUR, MINUTE, SECOND, at, settings
from js_scaler.input import HostFacts
from js_scaler.millis import NS_PER_MS
from js_scaler.testing import Registered, count, kind_text, registered, restart
from js_types import HostState

# The most observed time a restart may lose with the default settings: the
# interval between saves, a sixth of `unknown_hold` (30 minutes) capped at five
# minutes.
comptime INTERVAL: UInt64 = 5 * MINUTE


def _silent_since_start() raises -> Registered:
    """A rig whose registered host went silent, its leases given up, at the
    first step."""
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    made.rig.input.hosts[0].lease_given_up = True
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    return made^


# (ported)
def test_a_pending_hold_is_saved_once_every_interval() raises:
    var made = _silent_since_start()
    assert_equal(len(made.rig.tick(at(3 * SECOND + INTERVAL - 1))), 0)
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND + INTERVAL))), "Save")
    assert_true(made.rig.state.records.last_step.value() == at(3 * SECOND + INTERVAL))
    for minute in range(1, 5):
        var now = 3 * SECOND + INTERVAL + UInt64(minute) * MINUTE
        assert_equal(len(made.rig.tick(at(now))), 0, String("minute ", minute))
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND + 2 * INTERVAL))), "Save")


# (ported)
def test_a_pending_missing_hold_is_saved_once_every_interval() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts = List[HostFacts]()
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    assert_equal(len(made.rig.tick(at(3 * SECOND + INTERVAL - 1))), 0)
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND + INTERVAL))), "Save")


# (ported)
def test_a_restart_after_quiet_minutes_keeps_all_but_one_interval() raises:
    var made = _silent_since_start()
    for minute in range(1, 26):
        _ = made.rig.tick(at(3 * SECOND + UInt64(minute) * MINUTE))
    var again = restart(made.rig, settings("gpu"))
    var back = 3 * HOUR
    _ = again.tick(at(back))
    assert_equal(len(again.state.silent), 1)
    var age = at(back).since(again.state.silent.value_at(0)) // NS_PER_MS
    assert_true(age >= 25 * MINUTE - INTERVAL, String(age))
    assert_true(age <= 25 * MINUTE, String(age))


# (ported)
def test_restarts_every_ten_minutes_still_reach_the_hold() raises:
    var made = _silent_since_start()
    var now = 3 * SECOND
    var released = 0
    for run in range(1, 9):
        for _ in range(10):
            now += MINUTE
            if count(made.rig.tick(at(now)), "Drain") > 0:
                released = run
            if released > 0:
                break
        if released > 0:
            break
        var next = restart(made.rig, settings("gpu"))
        made.rig = next^
        now += HOUR
        _ = made.rig.tick(at(now))
    assert_true(released > 0, "the host is released")
    assert_true(released >= 3 and released <= 6, String("released in run ", released))


# (ported)
def test_nothing_pending_writes_nothing() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    var written = made.rig.state.records.last_step.copy()
    for minute in range(1, 61):
        var actions = made.rig.tick(at(2 * SECOND + UInt64(minute) * MINUTE))
        assert_equal(len(actions), 0, String("minute ", minute, ": ", kind_text(actions)))
    assert_true(made.rig.state.records.last_step.value() == written.value())


def main() raises:
    test_a_pending_hold_is_saved_once_every_interval()
    test_a_pending_missing_hold_is_saved_once_every_interval()
    test_a_restart_after_quiet_minutes_keeps_all_but_one_interval()
    test_restarts_every_ten_minutes_still_reach_the_hold()
    test_nothing_pending_writes_nothing()
    print("test_periodic: PASS")
