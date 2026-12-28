# =============================================================================
# test_silence.mojo: what the registry says of a host's silence: since when it
# has missed its grace (`Registry.silent_since`), and that a host whose placer
# holds work on it is not forgotten for being silent (`Placer.holds_work_on`).
# Nothing here ends anything by a clock.
#
# The port of crates/js-registry/tests/silence.rs: every test.
#
# Catches: a silence read from the wrong instant, one that starts at the grace
# rather than past it, one that moves while the host stays silent, one that
# does not clear when the host is heard again, a host forgotten while its
# placer holds work on it, and one kept once the placer holds nothing there.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import DEFAULT_LOST_RETENTION_MS
from js_registry.testing import Fixture, cred, fixture, host, stamp
from js_wire import DEFAULT_GRACE_MS, Heartbeat


# (ported)
def test_silence_is_the_instant_the_grace_ran_out_and_clears_when_heard() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var a = host("a")
    var heard = fx.clock.now_ns() // 1_000_000
    assert_equal(stamp(fx.registry.silent_since(a)), "none")  # a host just heard
    fx.advance_ms(DEFAULT_GRACE_MS)
    assert_equal(stamp(fx.registry.silent_since(a)), "none")  # at the grace it is heard
    fx.advance_ms(1)
    var missed = String(heard + DEFAULT_GRACE_MS)
    assert_equal(stamp(fx.registry.silent_since(a)), missed)
    fx.advance_ms(3_600_000)
    assert_equal(stamp(fx.registry.silent_since(a)), missed)  # silence does not move
    fx.beat("a", epoch)
    assert_equal(stamp(fx.registry.silent_since(a)), "none")  # a host heard again
    assert_equal(stamp(fx.registry.silent_since(host("never"))), "none")


def _listed(fx: Fixture, name: String) raises -> Bool:
    var hosts = fx.registry.hosts()
    for view in hosts:
        if view.id == host(name):
            return True
    return False


def _checked(fx: Fixture, beat: Heartbeat) raises -> Bool:
    try:
        _ = fx.registry.check_heartbeat(beat, cred("t"))
    except:
        return False
    return True


# (ported)
def test_a_host_its_placer_holds_work_on_is_not_forgotten_for_silence() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var a = host("a")
    fx.placer.hold(a)
    fx.advance_ms(DEFAULT_GRACE_MS + DEFAULT_LOST_RETENTION_MS + 1)
    assert_true(_listed(fx, "a"))  # a host its placer holds work on was forgotten
    assert_true(Bool(fx.registry.silent_since(a)))
    var beat = fx.heartbeat("a", epoch)
    assert_true(_checked(fx, beat))  # the check refuses a host the registry keeps
    fx.placer.release(a)
    assert_false(_checked(fx, beat))  # the check admits a host the housekeeping would forget
    assert_false(_listed(fx, "a"))  # a host nothing holds stays past the retention


def main() raises:
    test_silence_is_the_instant_the_grace_ran_out_and_clears_when_heard()
    test_a_host_its_placer_holds_work_on_is_not_forgotten_for_silence()
    print("test_silence: PASS")
