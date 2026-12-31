# =============================================================================
# test_complete.mojo: when the shell vouches for the registry's view of its
# hosts.
#
# The port of the unit tests of crates/js-lease-server/src/scaler/complete.rs:
# the_floor_is_built_from_the_limiters_defaults, and the rule of the module
# document ("complete = uptime >= floor && (every host of the roster heard ||
# uptime >= quiet)"), which the Rust tests reach through whole ticks
# (crates/js-lease-server/tests/scaler/complete.rs): the roster is the records in
# Booting, Registered or Draining; the view stays complete once it is; the uptime
# is counted again from the bind and a cap limits a leap of the clock.
#
# Not ported: a_herd_on_one_credential_keeps_the_view_open_until_the_last_hello,
# which runs the hello limiter (`HelloLimiter` of crates/js-lease-server/src/rate.rs,
# step J27) and has no Mojo counterpart yet.
#
# Catches: a floor that moved from its 300 seconds, a view completed before the
# floor or before the last known host said hello, one that waits for a host
# of no roster (a gone or launching machine), a view held open past the quiet
# time by a host that never came, a view that completes and then reopens, a
# clock leap that completes the view at once, and a clock that steps back and
# adds uptime.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.joined import DEFAULT_GRACE_MS
from js_config.numbers import DEFAULT_HELLO_BURST, DEFAULT_HELLO_INTERVAL_MS
from js_scaler import MINUTE_NS, NS_PER_MS, Phase, Records, SECOND_NS
from js_scaler.fixtures import at, record
from js_scaler_shell.complete import (
    CONNECT_MS,
    Gate,
    HERD,
    REGISTRY_FLOOR_NS,
    REGISTRY_QUIET_NS,
    hello_drain_ms,
)
from js_wire.defaults import RETRY_AFTER_CAP_MS

comptime FLOOR_MS: UInt64 = 300_000


def _roster(*names: String) raises -> Records:
    """Records of machines in `Booting`, one for each name."""
    var records = Records()
    for name in names:
        var made = record(Phase.Booting, 0, 0)
        made.name = name.copy()
        records.instances.append(made^)
    return records^


def _live(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def _started() -> Gate:
    var gate = Gate.starting(at(0))
    gate.bound(at(0), Optional[UInt64]())
    return gate^


def test_the_floor_is_built_from_the_limiters_defaults() raises:
    """(ported) The floor is built from the hello limiter's defaults (60 at once,
    then one a second), so the herd of 200 needs 140 seconds, and is the 5
    minutes its document states; it is below the quiet time, 10 minutes."""
    assert_equal(hello_drain_ms(HERD, DEFAULT_HELLO_BURST, DEFAULT_HELLO_INTERVAL_MS * NS_PER_MS), 140_000)
    assert_equal(DEFAULT_HELLO_BURST, 60)
    assert_equal(DEFAULT_HELLO_INTERVAL_MS, 1000)
    assert_equal(HERD, 200)
    assert_equal(CONNECT_MS, 25_000)
    assert_equal(RETRY_AFTER_CAP_MS, 120_000)
    assert_equal(DEFAULT_GRACE_MS, 15_000)
    assert_equal(REGISTRY_FLOOR_NS, 300 * SECOND_NS)
    assert_equal(REGISTRY_QUIET_NS, 10 * MINUTE_NS)
    assert_true(REGISTRY_FLOOR_NS < REGISTRY_QUIET_NS)
    assert_equal(hello_drain_ms(10, 60, SECOND_NS), 0)


def test_the_gate_stays_open_until_the_floor_and_every_known_host_has_said_hello() raises:
    """(ported) The view is not complete before the floor whoever has been heard,
    nor at the floor while a host of the roster has not been heard; a host heard
    at an earlier tick stays heard, and the view completes at the floor once the
    last has been."""
    var records = _roster("js-a", "js-b")
    var gate = _started()
    assert_false(gate.observe(at(FLOOR_MS - 1), records, _live("js-a", "js-b")))
    var second = _started()
    assert_false(second.observe(at(FLOOR_MS - 1000), records, _live("js-a")))
    assert_false(second.observe(at(FLOOR_MS), records, _live("js-a")))
    assert_false(second.observe(at(FLOOR_MS + 1000), records, List[String]()))
    assert_true(second.observe(at(FLOOR_MS + 2000), records, _live("js-b")))
    var exact = _started()
    assert_true(exact.observe(at(FLOOR_MS), records, _live("js-a", "js-b")))


def test_the_gate_opens_at_the_quiet_time_with_a_host_never_heard() raises:
    """(ported) A host of the roster that never says hello holds the view open
    past the floor but not past the quiet time: it completes at ten minutes, not
    a millisecond before."""
    var records = _roster("js-never")
    var gate = _started()
    assert_false(gate.observe(at(FLOOR_MS), records, List[String]()))
    assert_false(gate.observe(at(600_000 - 1), records, List[String]()))
    assert_true(gate.observe(at(600_000), records, List[String]()))


def test_a_gate_that_opened_stays_open() raises:
    """(ported) Once the view is complete it stays complete: a machine launched
    later, never heard, does not reopen it, and a tick that shows no host live
    does not either."""
    var gate = _started()
    assert_true(gate.observe(at(FLOOR_MS), Records(), List[String]()))
    var later = _roster("js-late")
    assert_true(gate.observe(at(FLOOR_MS + 1000), later, List[String]()))
    assert_true(gate.observe(at(FLOOR_MS + 2000), later, _live("js-other")))


def test_bound_restarts_the_uptime_and_a_cap_limits_a_leap() raises:
    """(ported) The uptime is counted again from the moment the listeners are
    bound, so the time spent in start-up is not part of it; with a cap no tick
    adds more than the cap, so a leap of the wall clock does not complete the
    view at once; and a clock that steps back adds nothing."""
    var restarted = Gate.starting(at(0))
    assert_false(restarted.observe(at(299_000), Records(), List[String]()))
    restarted.bound(at(299_000), Optional[UInt64]())
    assert_false(restarted.observe(at(299_000 + 299_000), Records(), List[String]()))
    assert_true(restarted.observe(at(299_000 + 300_000), Records(), List[String]()))

    var capped = Gate.starting(at(0))
    capped.bound(at(0), Optional[UInt64](2 * MINUTE_NS))
    var hour: UInt64 = 3_600_000
    assert_false(capped.observe(at(hour), Records(), List[String]()))
    assert_false(capped.observe(at(2 * hour), Records(), List[String]()))
    assert_true(capped.observe(at(3 * hour), Records(), List[String]()))

    var leaped = _started()
    assert_true(leaped.observe(at(hour), Records(), List[String]()))

    var back = _started()
    assert_false(back.observe(at(200_000), Records(), List[String]()))
    assert_false(back.observe(at(100_000), Records(), List[String]()))
    assert_false(back.observe(at(100_000 + 99_000), Records(), List[String]()))
    assert_true(back.observe(at(100_000 + 100_000), Records(), List[String]()))


def test_only_booting_registered_and_draining_records_are_waited_for() raises:
    """(ported) The roster is the records in `Booting`, `Registered` or
    `Draining`: a machine in any other phase that was never heard does not hold
    the view open at the floor, and each of those three does."""
    var others = List[Phase]()
    others.append(Phase.Planned)
    others.append(Phase.Launching)
    others.append(Phase.Unresolved)
    others.append(Phase.Releasing)
    others.append(Phase.Refused)
    others.append(Phase.Failed)
    others.append(Phase.Gone)
    others.append(Phase.Orphan)
    for phase in others:
        var records = Records()
        var made = record(phase, 0, 0)
        made.name = String("js-x")
        records.instances.append(made^)
        var gate = _started()
        assert_true(gate.observe(at(FLOOR_MS), records, List[String]()))
    var waited = List[Phase]()
    waited.append(Phase.Booting)
    waited.append(Phase.Registered)
    waited.append(Phase.Draining)
    for phase in waited:
        var records = Records()
        var made = record(phase, 0, 0)
        made.name = String("js-x")
        records.instances.append(made^)
        var gate = _started()
        assert_false(gate.observe(at(FLOOR_MS), records, List[String]()))
        assert_true(gate.observe(at(FLOOR_MS + 1000), records, _live("js-x")))


def main() raises:
    test_the_floor_is_built_from_the_limiters_defaults()
    print("test_the_floor_is_built_from_the_limiters_defaults: PASS")
    test_the_gate_stays_open_until_the_floor_and_every_known_host_has_said_hello()
    print("test_the_gate_stays_open_until_the_floor_and_every_known_host_has_said_hello: PASS")
    test_the_gate_opens_at_the_quiet_time_with_a_host_never_heard()
    print("test_the_gate_opens_at_the_quiet_time_with_a_host_never_heard: PASS")
    test_a_gate_that_opened_stays_open()
    print("test_a_gate_that_opened_stays_open: PASS")
    test_bound_restarts_the_uptime_and_a_cap_limits_a_leap()
    print("test_bound_restarts_the_uptime_and_a_cap_limits_a_leap: PASS")
    test_only_booting_registered_and_draining_records_are_waited_for()
    print("test_only_booting_registered_and_draining_records_are_waited_for: PASS")
