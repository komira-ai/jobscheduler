# =============================================================================
# test_tailscale_forget.mojo: deleting a host's device after release:
# idempotent, only that host's devices, bounded retries, and typed failures
# (js_network.tailscale, js_network.tailscale_api).
#
# The port of crates/js-lease-server/tests/network/tailscale_forget.rs, all five
# tests: `forget_deletes_the_hosts_device_and_is_idempotent`,
# `a_device_already_gone_is_not_an_error_and_every_match_is_deleted`,
# `forget_retries_a_transient_failure_up_to_the_limit`,
# `forget_failures_are_typed` and `a_device_without_our_tag_is_not_deleted`,
# every route, count and failure kept. No retry waits: the Rust `forget` does not
# sleep between its tries, and no case here measures time.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_network import ApiFailure, FORGET_ATTEMPTS, NetworkError
from js_network._kit import OP_FORGET, ModeLeg, clock, host, mode_at
from js_network._testing import DELETE_D1, DEVICES_ROUTE, TOKEN_ROUTE, Fake, Reply

comptime _DELETE_D2 = "DELETE /api/v2/device/d2"
comptime _DELETE_D3 = "DELETE /api/v2/device/d3"
comptime _DELETE_D9 = "DELETE /api/v2/device/d9"


def _forget_leg(fake: Fake) raises -> ModeLeg:
    var leg = ModeLeg(mode_at(fake.url(), clock()), host())
    leg.op = OP_FORGET
    return leg^


def _deletes(fake: Fake) -> Int:
    var n = 0
    var all = fake.seen()
    for ref one in all:
        if one.method == "DELETE":
            n += 1
    return n


def test_forget_deletes_the_hosts_device_and_is_idempotent() raises:
    """Asserts that `forget` lists the devices, deletes the one whose hostname is
    the host's and no other, with the access token; and that a second `forget`
    after the list no longer holds the device succeeds and deletes nothing.
    Catches a delete of another host's device, a delete without the bearer
    token, and a repeat that fails because the device is gone."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    var leg = _forget_leg(fake)

    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(DELETE_D1)), 1)
    assert_equal(fake.count(String(_DELETE_D9)), 0)
    var all = fake.seen()
    var delete = all[0].copy()
    for ref one in all:
        if one.method == "DELETE":
            delete = one.copy()
    assert_true(delete.header("authorization").value().startswith("Bearer "))

    fake.set(String(DEVICES_ROUTE), Reply.json(200, '{"devices":[{"id":"d9","hostname":"other"}]}'))
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(DELETE_D1)), 1)

    fake.set(String(DEVICES_ROUTE), Reply.json(200, '{"devices":[]}'))
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(DELETE_D1)), 1)


def test_a_device_already_gone_is_not_an_error_and_every_match_is_deleted() raises:
    """Asserts that a device already deleted (a 404 on the delete) is not an
    error, and that every device with the host's name and the tag is deleted
    even when the tag is not its first, while a device without a hostname is
    skipped. Catches a 404 that stops the sweep and a match on the first tag
    only."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(
        String(DEVICES_ROUTE),
        Reply.json(
            200,
            '{"devices":[{"id":"d1","hostname":"' + name.as_str() + '","tags":["tag:js-agent"]},'
            '{"id":"d2","hostname":"' + name.as_str() + '","tags":["tag:other","tag:js-agent"]},'
            '{"id":"d3"}]}',
        ),
    )
    fake.set(String(DELETE_D1), Reply.json(404, "{}"))
    fake.set(String(_DELETE_D2), Reply.json(200, ""))
    var leg = _forget_leg(fake)
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(DELETE_D1)), 1)
    assert_equal(fake.count(String(_DELETE_D2)), 1)
    assert_equal(fake.count(String(_DELETE_D3)), 0)


def test_forget_retries_a_transient_failure_up_to_the_limit() raises:
    """Asserts that a failure that may pass is tried again up to the attempt
    limit and not beyond, that one that cannot pass is tried once, and that an
    attempt after failures that succeeds ends the tries. Catches a forget that
    gives up at the first server error, one that never stops, and one that
    retries a refusal."""
    var name = host()

    # Two server errors, then success: three attempts, no error.
    var fake = Fake.tailscale(name.as_str())
    fake.set(String(DELETE_D1), Reply.json(503, "{}"))
    fake.on(String(DELETE_D1), Reply.json(503, "{}"))
    fake.on(String(DELETE_D1), Reply.json(200, ""))
    var leg = _forget_leg(fake)
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(DELETE_D1)), 3)

    # Always a server error: exactly the limit, then the error.
    var always = Fake.tailscale(name.as_str())
    always.set(String(DELETE_D1), Reply.json(503, "{}"))
    var leg_always = _forget_leg(always)
    always.during(leg_always)
    assert_true(leg_always.error.value() == NetworkError.DeviceDelete(ApiFailure.Unavailable(503)))
    assert_equal(always.count(String(DELETE_D1)), FORGET_ATTEMPTS)
    assert_equal(FORGET_ATTEMPTS, 3)

    # A refusal is final.
    var refused = Fake.tailscale(name.as_str())
    refused.set(String(DELETE_D1), Reply.json(403, "{}"))
    var leg_refused = _forget_leg(refused)
    refused.during(leg_refused)
    assert_true(leg_refused.error.value() == NetworkError.DeviceDelete(ApiFailure.Rejected(403)))
    assert_equal(refused.count(String(DELETE_D1)), 1)


def _list_failure(reply: Reply, failure: ApiFailure) raises:
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(String(DEVICES_ROUTE), reply)
    var leg = _forget_leg(fake)
    fake.during(leg)
    assert_true(
        leg.error.value() == NetworkError.DeviceDelete(failure.copy()),
        String(failure) + " but " + leg.said(),
    )
    assert_equal(_deletes(fake), 0)


def test_forget_failures_are_typed() raises:
    """Asserts that the device list's failures are typed `DeviceDelete` (refused,
    server error, malformed body, a device without an id, a device id that
    cannot stand in a path), that no delete is sent after them, and that no token
    is a `Credentials` failure tried once. Catches a path built from an id such
    as `../keys` and a missing token reported as a delete failure."""
    var name = host()
    _list_failure(Reply.json(403, "{}"), ApiFailure.Rejected(403))
    _list_failure(Reply.json(500, "{}"), ApiFailure.Unavailable(500))
    _list_failure(Reply.json(200, "nope"), ApiFailure.Malformed())
    _list_failure(Reply.json(200, '{"devices":[{"hostname":"x"}]}'), ApiFailure.Malformed())
    _list_failure(
        Reply.json(200, '{"devices":[{"id":"../keys","hostname":"' + name.as_str() + '","tags":["tag:js-agent"]}]}'),
        ApiFailure.Malformed(),
    )

    var fake = Fake.tailscale(name.as_str())
    fake.set(String(TOKEN_ROUTE), Reply.json(401, "{}"))
    var leg = _forget_leg(fake)
    fake.during(leg)
    assert_true(leg.error.value() == NetworkError.Credentials(ApiFailure.Rejected(401)))
    assert_equal(fake.count(String(TOKEN_ROUTE)), 1)


def test_a_device_without_our_tag_is_not_deleted() raises:
    """Asserts that a device with the host's name but without the configured tag
    (no tags, or other tags) is left alone and no delete is sent for it, while
    the host's own tagged device is deleted. Catches a delete by name alone."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(
        String(DEVICES_ROUTE),
        Reply.json(
            200,
            '{"devices":[{"id":"d1","hostname":"' + name.as_str() + '","tags":["tag:js-agent"]},'
            '{"id":"d2","hostname":"' + name.as_str() + '"},'
            '{"id":"d3","hostname":"' + name.as_str() + '","tags":["tag:other"]}]}',
        ),
    )
    var leg = _forget_leg(fake)
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    assert_equal(fake.count(String(DELETE_D1)), 1)
    assert_equal(fake.count(String(_DELETE_D2)), 0)
    assert_equal(fake.count(String(_DELETE_D3)), 0)


def main() raises:
    test_forget_deletes_the_hosts_device_and_is_idempotent()
    test_a_device_already_gone_is_not_an_error_and_every_match_is_deleted()
    test_forget_retries_a_transient_failure_up_to_the_limit()
    test_forget_failures_are_typed()
    test_a_device_without_our_tag_is_not_deleted()
    print("test_tailscale_forget: PASS")
