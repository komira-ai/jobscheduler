# =============================================================================
# test_scaler_api.mojo: the read-only and operator calls of the scaler that the
# server and the status page use: the brake reset's answer, the acquires in flight,
# the count of failed saves, and the settings and state it hands out.
#
# New tests (the Rust scaler's own tests reach these calls only through other
# behaviour) over the recording fake of `js_scaler_shell.testing`. The fake records,
# at each of its `list` and `acquire` calls, what the scaler hands out at that
# moment (`world.probes`, with `world.probe` set), which is how a test sees a value
# that exists only for the time of a provider call without a second thread.
#
# Catches: a reset accepted for a name that is neither a pool of the server nor a
# pool holding a brake (which an operator's typo would turn into a silent no-op
# reported as done), an in-flight acquire that is never listed (the status page
# would show no machine on its way while a launch is in the cloud) or stays listed
# after the call returns, a failed save that is not counted, and settings or state
# that are not the ones the scaler runs on.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import Brake, Millis, Phase, Records
from js_scaler_shell.testing import (
    START,
    count_prefix,
    job,
    mins,
    live,
    record,
    records_of,
    rig,
    secs,
)


def test_reset_brake_names_a_server_pool_or_a_pool_with_a_brake_and_nothing_else() raises:
    """The answer of a reset: true for a pool of the server (here `gpu`, with no
    brake to reset), true for a pool the records hold a brake for though the server
    no longer has the pool, and false for any other name, the empty one included."""
    var records = Records()
    records.brake.insert(
        String("retired"),
        Brake(failures=3, tripped_at=Optional[Millis](Millis.new(START))),
    )
    var r = rig(records^, live())
    assert_true(r.scaler.reset_brake("gpu"))
    assert_true(r.scaler.reset_brake("retired"))
    assert_false(r.scaler.reset_brake("nowhere"))
    assert_false(r.scaler.reset_brake(""))


def test_in_flight_is_listed_only_during_the_acquire_call() raises:
    """An acquire is listed by `in_flight` while the provider's call is out, with
    the pool, the host's name, the offer and the zone, and not before it or after it
    returns."""
    var r = rig(Records(), live())
    assert_equal(len(r.scaler.in_flight()), 0)
    r.world[].probe = True
    r.world[].queued = [job("r1")]
    r.tick()
    var probes = r.world[].probes.copy()
    var at = -1
    for i in range(len(probes)):
        if probes[i].call == "acquire":
            at = i
    assert_true(at >= 0)
    assert_equal(len(probes[at].in_flight), 1)
    assert_equal(probes[at].in_flight[0].pool, "gpu")
    assert_equal(probes[at].in_flight[0].offer, "a10")
    assert_equal(probes[at].in_flight[0].zone.value(), "z1")
    assert_equal(probes[at].in_flight[0].host, r.scaler.state().records.instances[0].name)
    assert_equal(len(r.scaler.in_flight()), 0)


def test_save_errors_count() raises:
    """Each tick whose save fails adds one to `save_errors`, a tick whose save
    succeeds adds nothing, and the count starts at none."""
    var r = rig(records_of(record("js-save", Phase.Booting)), live())
    assert_equal(r.scaler.save_errors(), 0)
    # A machine past its boot timeout is given up on once its host has been unheard
    # from on complete views for the boot hold, which changes the records and so is
    # written: the first tick starts that count, the second decides.
    r.advance(mins(16))
    r.tick()
    r.advance(mins(5))
    r.world[].save_ok = False
    for _ in range(3):
        r.tick()
        r.advance(secs(5))
    assert_equal(r.scaler.save_errors(), 3)
    r.world[].save_ok = True
    r.tick()
    assert_equal(r.scaler.save_errors(), 3)


def test_settings_and_state_accessors() raises:
    """`settings` is what the scaler was built with and `state` is its records as
    the last tick left them, and nothing is written by reading them."""
    var settings = live()
    settings.max_step = 7
    var r = rig(records_of(record("js-state", Phase.Registered)), settings^)
    assert_equal(Int(r.scaler.settings().max_step), 7)
    assert_equal(len(r.scaler.state().records.instances), 1)
    assert_equal(r.scaler.state().records.instances[0].name, "js-state")
    assert_equal(count_prefix(r.log(), "save"), 0)
    r.tick()
    assert_equal(r.scaler.state().records.instances[0].name, "js-state")


def test_a_scaler_with_no_sink_has_no_alerts_pending() raises:
    """(new) A scaler that was given no alert sink holds no alert for one: none
    is pending."""
    var r = rig(Records(), live())
    assert_equal(r.scaler.alerts_pending(), 0)


def main() raises:
    test_reset_brake_names_a_server_pool_or_a_pool_with_a_brake_and_nothing_else()
    print("test_reset_brake_names_a_server_pool_or_a_pool_with_a_brake_and_nothing_else: PASS")
    test_in_flight_is_listed_only_during_the_acquire_call()
    print("test_in_flight_is_listed_only_during_the_acquire_call: PASS")
    test_save_errors_count()
    print("test_save_errors_count: PASS")
    test_settings_and_state_accessors()
    print("test_settings_and_state_accessors: PASS")
    test_a_scaler_with_no_sink_has_no_alerts_pending()
    print("test_a_scaler_with_no_sink_has_no_alerts_pending: PASS")
