# =============================================================================
# test_duties_alerts.mojo: the alerts as the sink hears them, and the heartbeat.
#
# The port of the tests 17 to 20 of crates/js-lease-server/tests/scaler/duties.rs
# over the recording fake of `js_scaler_shell.testing` and `js_alert.FakeSink`:
# an alert reaches the sink once however many ticks it holds for and again after
# it clears and returns, one the sink refuses is sent again after a wait, one that
# keeps holding is said again after the repeat period, a sink that is never
# delivered to does not delay the tick, and the heartbeat the status page serves.
#
# Mojo has no detached thread (komira offers none), so delivery is the caller's:
# `Scaler.set_sink[K](repeat)` makes the notifier, a tick hands it the alerts, and
# `Scaler.flush_alerts(sink)` delivers what waits and returns once the sink has
# answered each. `a_sink_that_never_answers` is not a timing test here: a sink that
# is never flushed holds every alert in the notifier and the tick returns all the
# same, which `Scaler.alerts_pending` counts.
#
# Catches: a sink that is flooded every tick, one that hears nothing, one that goes
# quiet for good after the first alert, an alert lost for good because the receiver
# was down at the moment it first held, a retry on every tick against a receiver
# that is down, a second sink that replaces the first, a leak announced only once
# (which one lost message would turn into a host billing unseen), delivery on the
# tick (where a hung receiver would hold up every launch and release decision
# behind it and stop the heartbeat), a heartbeat read from the wrong clock and one
# that is not none before anything ran.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import FakeSink
from js_registry import HostView
from js_scaler import HOUR_NS, Millis, Phase, Record, Records
from js_scaler_shell.testing import (
    START,
    StdRig,
    live,
    record,
    records_of,
    rig,
    secs,
    view,
)
from js_types import HostState

# How long the tests let an alert hold before the sink hears it again.
comptime REPEAT: UInt64 = HOUR_NS


def _registered(name: String, cloud: String) raises -> Record:
    var made = record(name, Phase.Registered)
    made.cloud_id = Optional[String](cloud.copy())
    return made^


def _lost(name: String) raises -> HostView:
    """A host the registry has lost, as the registry's view shows it."""
    var host = view(name)
    host.state = HostState.Lost
    return host^


def _tick_and_flush(r: StdRig, mut sink: FakeSink) raises:
    """Ticks once and waits for the alerts that tick handed to the sink to be
    answered."""
    r.tick()
    r.scaler.flush_alerts(sink)


def _refusing(name: String) raises -> StdRig:
    """A rig whose one machine is gone from the provider and whose host the
    registry refuses to remove: one alert holds."""
    var r = rig(records_of(_registered(name, "i-gone")), live())
    r.world[].hosts = [_lost(name)]
    r.world[].gone = ["i-gone"]
    r.world[].remove_ok = False
    return r^


def test_an_alert_reaches_the_sink_once_and_again_after_it_clears_and_returns() raises:
    """(ported) An alert reaches the sink exactly as it reaches the log and the
    status: once however many ticks it holds for, with the text `alerts()` shows,
    nothing when it clears, and once more when it clears and returns. The alert is
    a host the registry will not remove; it clears when the registry takes the host
    and returns when the host is queued again and refused again."""
    var sink = FakeSink()
    var r = rig(records_of(_registered("js-sink-alert", "i-gone")), live())
    r.scaler.set_sink[FakeSink](REPEAT)
    r.world[].hosts = [_lost("js-sink-alert")]
    r.world[].gone = ["i-gone"]
    r.world[].remove_ok = False
    for _ in range(3):
        _tick_and_flush(r, sink)
    var keys = sink.keys()
    assert_equal(len(keys), 1)
    assert_equal(keys[0], "remove:js-sink-alert")
    assert_equal(sink.sent()[0].text, r.scaler.alerts()[0])

    r.world[].remove_ok = True
    for _ in range(2):
        _tick_and_flush(r, sink)
    assert_equal(len(r.scaler.alerts()), 0)
    assert_equal(len(sink.keys()), 1)

    r.world[].hosts = [_lost("js-sink-alert")]
    r.world[].remove_ok = False
    r.scaler.retry_removals(["js-sink-alert"])
    for _ in range(2):
        _tick_and_flush(r, sink)
    keys = sink.keys()
    assert_equal(len(keys), 2)
    assert_equal(keys[0], "remove:js-sink-alert")
    assert_equal(keys[1], "remove:js-sink-alert")


def test_a_refused_alert_is_sent_again_after_a_wait_and_the_first_sink_stays() raises:
    """(ported) An alert the sink refuses is not sent again before its wait is
    over and is sent after it, exactly once more; and a sink set twice keeps the
    first (the second set, with a repeat of a second, does not bring the repeat
    forward)."""
    var sink = FakeSink()
    var r = _refusing("js-refused-sink")
    r.scaler.set_sink[FakeSink](REPEAT)
    r.scaler.set_sink[FakeSink](secs(1))
    sink.refuse_next(1)
    _tick_and_flush(r, sink)
    # The refusal is read at the next tick, which starts the wait of 5 seconds.
    _tick_and_flush(r, sink)
    r.advance(secs(4))
    _tick_and_flush(r, sink)
    assert_equal(len(sink.sent()), 0)
    r.advance(secs(1))
    _tick_and_flush(r, sink)
    _tick_and_flush(r, sink)
    var keys = sink.keys()
    assert_equal(len(keys), 1)
    assert_equal(keys[0], "remove:js-refused-sink")
    r.advance(secs(30))
    _tick_and_flush(r, sink)
    assert_equal(len(sink.keys()), 1)


def test_a_holding_alert_is_said_again_after_the_repeat_period() raises:
    """(ported) An alert that keeps holding is said again after the repeat
    period, at exactly that time on the injected clock and not before."""
    var sink = FakeSink()
    var r = _refusing("js-repeat-sink")
    r.scaler.set_sink[FakeSink](REPEAT)
    _tick_and_flush(r, sink)
    _tick_and_flush(r, sink)
    r.advance(REPEAT - secs(1))
    _tick_and_flush(r, sink)
    assert_equal(len(sink.keys()), 1)
    r.advance(secs(1))
    _tick_and_flush(r, sink)
    assert_equal(len(sink.keys()), 2)


def test_a_sink_that_is_never_delivered_to_does_not_delay_the_tick() raises:
    """(ported, without a thread) A sink that is never delivered to does not delay
    a tick: ticks still finish, the heartbeat moves with the clock, the status
    shows the alert and the notifier holds it; when the caller delivers, the alert
    reaches the sink once."""
    var sink = FakeSink()
    var r = _refusing("js-held-sink")
    r.scaler.set_sink[FakeSink](REPEAT)
    for step in range(1, 4):
        r.advance(secs(5))
        r.tick()
        assert_equal(
            r.scaler.last_tick().value().as_millis(), START + UInt64(5000 * step)
        )
        assert_equal(len(r.scaler.alerts()), 1)
    assert_equal(len(sink.sent()), 0)
    assert_equal(r.scaler.alerts_pending(), 1)
    r.scaler.flush_alerts(sink)
    var keys = sink.keys()
    assert_equal(len(keys), 1)
    assert_equal(keys[0], "remove:js-held-sink")
    assert_equal(r.scaler.alerts_pending(), 0)


def test_the_last_tick_is_the_servers_time_at_the_end_of_a_tick() raises:
    """(ported) The heartbeat the status page serves: nothing before the first
    tick, and after a tick the server's time of that tick; and flushing alerts with
    no sink set is harmless."""
    var sink = FakeSink()
    var r = rig(Records(), live())
    r.scaler.flush_alerts(sink)
    assert_false(Bool(r.scaler.last_tick()))
    r.tick()
    assert_true(r.scaler.last_tick().value() == Millis.new(START))
    r.advance(secs(5))
    r.tick()
    assert_true(r.scaler.last_tick().value() == Millis.new(START + 5000))
    assert_equal(len(sink.sent()), 0)


def main() raises:
    test_an_alert_reaches_the_sink_once_and_again_after_it_clears_and_returns()
    print("test_an_alert_reaches_the_sink_once_and_again_after_it_clears_and_returns: PASS")
    test_a_refused_alert_is_sent_again_after_a_wait_and_the_first_sink_stays()
    print("test_a_refused_alert_is_sent_again_after_a_wait_and_the_first_sink_stays: PASS")
    test_a_holding_alert_is_said_again_after_the_repeat_period()
    print("test_a_holding_alert_is_said_again_after_the_repeat_period: PASS")
    test_a_sink_that_is_never_delivered_to_does_not_delay_the_tick()
    print("test_a_sink_that_is_never_delivered_to_does_not_delay_the_tick: PASS")
    test_the_last_tick_is_the_servers_time_at_the_end_of_a_tick()
    print("test_the_last_tick_is_the_servers_time_at_the_end_of_a_tick: PASS")
