# =============================================================================
# test_any_mode.mojo: `AnyMode`, the one type that stands for the mode a pool
# file chooses at run time (Rust holds an `Arc<dyn NetworkMode>`; Mojo has no
# dynamic dispatch). It holds a default mode or a Tailscale mode and forwards
# the four calls to it; a copy of it is the same mode and shares its token.
#
# New for the port: the Rust crate has no test of this type. The cases are
# the Rust tests of each mode run through it.
# =============================================================================

from clock import ManualClock
from std.testing import assert_equal, assert_false, assert_true

from js_network import AnyMode, DefaultMode, NetworkError
from js_network.testing import (
    AUTH_KEY,
    DEVICES_ROUTE,
    KEY_ROUTE,
    TEN_MINUTES_NS,
    TOKEN_ROUTE,
    count,
    ctx,
    host,
    mode_at,
    run_check,
    run_forget,
    run_prepare,
    tailscale_server,
)



def _clock() -> ManualClock:
    return ManualClock(UInt64(1_000_000_000_000))


def test_any_mode_forwards_each_call_of_the_default_mode() raises:
    """A default mode behind `AnyMode` contributes nothing, describes no step,
    refuses a bad advertised URL with the default mode's own message, and
    forgets without a call."""
    var name = host()
    var launch = ctx(name, TEN_MINUTES_NS)
    var the_mode = AnyMode[ManualClock].default(DefaultMode(String("http://127.0.0.1:7301"), List[String]()))
    var contribution = the_mode.prepare(launch)
    assert_equal(len(contribution.steps), 0)
    assert_equal(len(contribution.secrets), 0)
    assert_equal(len(the_mode.describe(launch)), 0)
    the_mode.check()
    the_mode.forget(name)

    var bad = AnyMode[ManualClock].default(DefaultMode(String("ftp://sched.example.org"), List[String]()))
    var refused = Optional[NetworkError]()
    try:
        bad.check()
    except e:
        refused = e^
    assert_true(Bool(refused))
    assert_equal(
        String(refused.value()),
        'network: advertise_url "ftp://sched.example.org" must be an http or https URL with a host',
    )


def test_any_mode_forwards_each_call_of_the_tailscale_mode() raises:
    """A Tailscale mode behind `AnyMode` mints a key on `prepare`, describes the
    same steps without a call, exchanges the client for a token on `check`,
    and deletes the host's device on `forget`."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var the_mode = AnyMode[ManualClock].tailscale(mode_at(server, _clock()))
    var launch = ctx(name, TEN_MINUTES_NS)

    var described = the_mode.describe(launch)
    assert_equal(len(server.seen()), 0)
    assert_equal(len(described), 7)

    var prepared = run_prepare(server, the_mode, launch)
    assert_false(Bool(prepared.error))
    ref contribution = prepared.contribution.value()
    assert_equal(len(contribution.steps), len(described))
    for i in range(len(described)):
        assert_true(contribution.steps[i] == described[i], String(i))
    assert_equal(len(contribution.secrets), 1)
    assert_equal(contribution.secrets[0].secret.expose(), String(AUTH_KEY))
    assert_equal(count(server, String(KEY_ROUTE)), 1)

    assert_false(Bool(run_check(server, the_mode).error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 1)

    assert_false(Bool(run_forget(server, the_mode, name).error))
    assert_equal(count(server, "DELETE /api/v2/device/d1"), 1)
    assert_equal(count(server, String(DEVICES_ROUTE)), 1)


def test_any_mode_forwards_the_errors_of_its_mode() raises:
    """The error of the mode behind `AnyMode` comes out as it is: a key lifetime
    that is refused, with no call made."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var the_mode = AnyMode[ManualClock].tailscale(mode_at(server, _clock()))
    var out = run_prepare(server, the_mode, ctx(name, UInt64(0)))
    assert_true(Bool(out.error))
    assert_true(out.error.value() == NetworkError.key_lifetime(UInt64(0), UInt64(3600)))
    assert_equal(len(server.seen()), 0)


def test_a_copy_of_a_tailscale_mode_shares_its_token_cache() raises:
    """Two copies of the mode behind `AnyMode` are one mode: a launch through
    each needs one token request between them."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var first = AnyMode[ManualClock].tailscale(mode_at(server, _clock()))
    var second = first.copy()
    var launch = ctx(name, TEN_MINUTES_NS)
    assert_false(Bool(run_prepare(server, first, launch).error))
    assert_false(Bool(run_prepare(server, second, launch).error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 1)
    assert_equal(count(server, String(KEY_ROUTE)), 2)


def main() raises:
    test_any_mode_forwards_each_call_of_the_default_mode()
    test_any_mode_forwards_each_call_of_the_tailscale_mode()
    test_any_mode_forwards_the_errors_of_its_mode()
    test_a_copy_of_a_tailscale_mode_shares_its_token_cache()
    print("test_any_mode: PASS")
