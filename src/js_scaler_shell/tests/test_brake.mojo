# =============================================================================
# test_brake.mojo: the failure brake through the scaler's shell over a fake world:
# a tripped pool launches nothing and raises one alert, the operator's reset is
# applied at the next tick with its records written first, a reset whose records
# cannot be written is asked again, and asking twice is one reset.
#
# The port of crates/js-lease-server/tests/scaler/brake.rs (five tests) over the
# recording fake of `js_scaler_shell.testing`. Time is a `ManualClock`; nothing
# sleeps.
#
# Catches: a trip that the shell does not honour, an alert that is never raised, a
# reset that is not written before the launch it allows, one that needs a second
# ask, a request that is dropped when its write fails, a reset that costs a write
# per ask, and a trip that nobody can end after its pool is taken out of the file
# (which would alert for ever).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import Blocked, Brake, Millis, Records
from js_scaler_shell.testing import (
    START,
    assert_log,
    count_of,
    count_prefix,
    job,
    joined,
    live,
    rig,
    secs,
    texts,
)


def _tripped() -> Records:
    var records = Records()
    records.brake.insert(
        String("gpu"),
        Brake(failures=3, tripped_at=Optional[Millis](Millis.new(START))),
    )
    return records^


def test_a_tripped_pool_launches_nothing_and_raises_one_alert() raises:
    """(ported) A tripped pool with a request waiting makes no call at all, says
    why in `blocked`, and raises one alert that names the pool and the reset."""
    var r = rig(_tripped(), live())
    r.world[].queued = [job("r1")]
    for _ in range(3):
        r.tick()
        r.advance(secs(60))
    assert_equal(len(r.log()), 0)
    assert_true(r.scaler.state().blocked.get("gpu").value() == Blocked.Tripped)
    var alerts = r.scaler.alerts()
    assert_equal(len(alerts), 1)
    assert_true('pool "gpu" is in plan' in alerts[0], alerts[0])
    assert_true("/v1/pools/gpu/brake/reset" in alerts[0], alerts[0])


def test_a_reset_is_applied_at_the_next_tick_and_written_first() raises:
    """(ported) The reset: asked twice before one tick it is one reset, the tick
    writes the records first and then launches for the waiting request, the brake
    and the alert are gone and the written records hold no brake."""
    var r = rig(_tripped(), live())
    r.world[].queued = [job("r1")]
    r.tick()
    assert_equal(len(r.scaler.alerts()), 1)

    assert_true(r.scaler.reset_brake("gpu"))
    assert_true(r.scaler.reset_brake("gpu"))
    r.advance(secs(5))
    r.tick()
    var log = r.log()
    assert_equal(log[0], "save")
    assert_true(count_prefix(log, "acquire:") >= 1, joined(log))
    assert_equal(count_of(log, "save"), 1)
    assert_equal(len(r.scaler.state().records.brake), 0)
    assert_equal(len(r.scaler.alerts()), 0)
    assert_equal(len(r.world[].saved.value().brake), 0)


def test_a_reset_that_cannot_be_written_is_asked_again() raises:
    """(ported) A reset whose records cannot be written is not lost: the tick
    calls nothing else and the pool stays tripped, and the next tick, with the
    disk back and no new ask, makes the reset."""
    var r = rig(_tripped(), live())
    r.tick()
    r.world[].save_ok = False
    assert_true(r.scaler.reset_brake("gpu"))
    r.tick()
    assert_log(r.log(), texts("save"))
    assert_true(r.scaler.state().records.tripped("gpu"))

    r.world[].save_ok = True
    r.advance(secs(5))
    r.tick()
    assert_false(r.scaler.state().records.tripped("gpu"))
    assert_equal(len(r.world[].saved.value().brake), 0)


def test_a_reset_with_nothing_to_reset_writes_nothing() raises:
    """(ported) A reset of a pool with no brake writes nothing and calls nothing,
    however often it is asked."""
    var r = rig(Records(), live())
    for _ in range(3):
        assert_true(r.scaler.reset_brake("gpu"))
        r.tick()
        r.advance(secs(5))
    assert_equal(len(r.log()), 0)
    assert_false(Bool(r.world[].saved))


def test_the_trip_of_a_pool_the_server_no_longer_has_can_be_reset() raises:
    """(ported) A pool the server no longer has but whose trip the records still
    hold can be reset by name, it alerts until then, and a name with no brake and
    not the server's pool is refused and changes nothing."""
    var records = _tripped()
    records.brake.insert(
        String("retired"),
        Brake(failures=3, tripped_at=Optional[Millis](Millis.new(START))),
    )
    var r = rig(records^, live())
    r.tick()
    assert_equal(len(r.scaler.alerts()), 2)

    assert_false(r.scaler.reset_brake("nowhere"))
    assert_true(r.scaler.reset_brake("retired"))
    r.advance(secs(5))
    r.tick()
    var state = r.scaler.state()
    assert_false(state.records.brake.contains(String("retired")))
    assert_true(state.records.tripped("gpu"))
    assert_equal(len(r.scaler.alerts()), 1)
    assert_false(r.world[].saved.value().brake.contains(String("retired")))


def main() raises:
    test_a_tripped_pool_launches_nothing_and_raises_one_alert()
    print("test_a_tripped_pool_launches_nothing_and_raises_one_alert: PASS")
    test_a_reset_is_applied_at_the_next_tick_and_written_first()
    print("test_a_reset_is_applied_at_the_next_tick_and_written_first: PASS")
    test_a_reset_that_cannot_be_written_is_asked_again()
    print("test_a_reset_that_cannot_be_written_is_asked_again: PASS")
    test_a_reset_with_nothing_to_reset_writes_nothing()
    print("test_a_reset_with_nothing_to_reset_writes_nothing: PASS")
    test_the_trip_of_a_pool_the_server_no_longer_has_can_be_reset()
    print("test_the_trip_of_a_pool_the_server_no_longer_has_can_be_reset: PASS")
