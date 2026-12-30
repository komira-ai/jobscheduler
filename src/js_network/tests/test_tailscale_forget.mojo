# =============================================================================
# test_tailscale_forget.mojo: deleting a host's device after release:
# idempotent, only that host's devices, bounded retries, and typed failures.
#
# The port of crates/js-lease-server/tests/network/tailscale_forget.rs (the
# five tests) and of the exact-limit half of the Rust transport test, on the
# device list (the token answer of the OAuth package is capped far below the
# limit). The canned server's replies for a route are used in the order they
# were added and the last repeats, so a Rust `set` is `tailscale_server_without`
# the route and `on` for each reply.
# =============================================================================

from clock import ManualClock
from std.testing import assert_equal, assert_false, assert_true

from js_network import ANSWER_LIMIT, FORGET_ATTEMPTS, ApiFailure, NetworkError
from js_network.testing import (
    DEVICES_ROUTE,
    TOKEN_ROUTE,
    count,
    host,
    mode_at,
    run_forget,
    tailscale_server_without,
)
from js_provider_lambdalabs import CannedServer, Reply

comptime DELETE_D1 = "DELETE /api/v2/device/d1"


def _clock() -> ManualClock:
    return ManualClock(UInt64(1_000_000_000_000))


def _server(name: String, route: String, var replies: List[Reply]) raises -> CannedServer:
    """The Tailscale server of the tests with `route` answering `replies`."""
    var server = tailscale_server_without(name, [route.copy()])
    for reply in replies:
        server.on(route, reply.copy())
    return server^


def _devices(name: String) -> String:
    """The default device list: the host's device and another host's."""
    return (
        '{"devices":[{"id":"d1","hostname":"'
        + name
        + '","tags":["tag:js-agent"]},{"id":"d9","hostname":"other","tags":["tag:js-agent"]}]}'
    )


def _deletes(server: CannedServer) -> Int:
    var n = 0
    for seen in server.seen():
        if seen.method == "DELETE":
            n += 1
    return n


def test_forget_deletes_the_hosts_device_and_is_idempotent() raises:
    """`forget` lists the devices, deletes the one whose hostname is the host's
    and no other, with the access token; and a second `forget` after the list
    no longer holds the device succeeds and deletes nothing."""
    var name = host()
    var replies = List[Reply]()
    replies.append(Reply.json(200, _devices(name.as_str())))
    replies.append(Reply.json(200, '{"devices":[{"id":"d9","hostname":"other"}]}'))
    replies.append(Reply.json(200, '{"devices":[]}'))
    var server = _server(name.as_str(), String(DEVICES_ROUTE), replies^)
    var mode = mode_at(server, _clock())

    assert_false(Bool(run_forget(server, mode, name).error))
    assert_equal(count(server, String(DELETE_D1)), 1)
    assert_equal(count(server, "DELETE /api/v2/device/d9"), 0)
    var found = False
    for seen in server.seen():
        if seen.method == "DELETE":
            found = True
            assert_true(seen.header("authorization").value().startswith("Bearer "))
    assert_true(found)

    assert_false(Bool(run_forget(server, mode, name).error))
    assert_equal(count(server, String(DELETE_D1)), 1)
    assert_false(Bool(run_forget(server, mode, name).error))
    assert_equal(count(server, String(DELETE_D1)), 1)


def test_a_device_already_gone_is_not_an_error_and_every_match_is_deleted() raises:
    """A device already deleted (a 404 on the delete) is not an error, every
    device with the host's name and the tag is deleted, and a device without a
    hostname is skipped."""
    var name = host()
    var list = String('{"devices":[{"id":"d1","hostname":"') + name.as_str() + '","tags":["tag:js-agent"]},'
    list += '{"id":"d2","hostname":"' + name.as_str() + '","tags":["tag:other","tag:js-agent"]},{"id":"d3"}]}'
    var server = tailscale_server_without(name.as_str(), [String(DEVICES_ROUTE), String(DELETE_D1)])
    server.on(String(DEVICES_ROUTE), Reply.json(200, list))
    server.on(String(DELETE_D1), Reply.json(404, "{}"))
    server.on("DELETE /api/v2/device/d2", Reply.json(200, ""))
    var _m1 = mode_at(server, _clock())
    assert_false(Bool(run_forget(server, _m1, name).error))
    assert_equal(count(server, String(DELETE_D1)), 1)
    assert_equal(count(server, "DELETE /api/v2/device/d2"), 1)
    assert_equal(count(server, "DELETE /api/v2/device/d3"), 0)


def test_forget_retries_a_transient_failure_up_to_the_limit() raises:
    """A failure that may pass is tried again up to the attempt limit and not
    beyond, one that cannot pass is tried once, and a success after failures
    ends the tries."""
    var name = host()
    assert_equal(FORGET_ATTEMPTS, 3)

    # Two server errors, then success: three attempts, no error.
    var then_ok = List[Reply]()
    then_ok.append(Reply.json(503, "{}"))
    then_ok.append(Reply.json(503, "{}"))
    then_ok.append(Reply.json(200, ""))
    var server = _server(name.as_str(), String(DELETE_D1), then_ok^)
    var _m2 = mode_at(server, _clock())
    assert_false(Bool(run_forget(server, _m2, name).error))
    assert_equal(count(server, String(DELETE_D1)), 3)

    # Always a server error: exactly the limit, then the error.
    var always = List[Reply]()
    always.append(Reply.json(503, "{}"))
    var down = _server(name.as_str(), String(DELETE_D1), always^)
    var _m3 = mode_at(down, _clock())
    var out = run_forget(down, _m3, name)
    assert_true(Bool(out.error))
    assert_true(out.error.value() == NetworkError.device_delete(ApiFailure.unavailable(503)))
    assert_equal(count(down, String(DELETE_D1)), FORGET_ATTEMPTS)

    # A refusal is final.
    var refusal = List[Reply]()
    refusal.append(Reply.json(403, "{}"))
    var refused = _server(name.as_str(), String(DELETE_D1), refusal^)
    var _m4 = mode_at(refused, _clock())
    var settled = run_forget(refused, _m4, name)
    assert_true(Bool(settled.error))
    assert_true(settled.error.value() == NetworkError.device_delete(ApiFailure.rejected(403)))
    assert_equal(count(refused, String(DELETE_D1)), 1)


def test_forget_failures_are_typed() raises:
    """The device list's failures are typed `DeviceDelete` (refused, server
    error, malformed body, a device id that cannot stand in a path), no delete
    is sent after them, and no token is a `Credentials` failure tried
    once."""
    var name = host()
    var replies = List[Reply]()
    var wants = List[ApiFailure]()
    replies.append(Reply.json(403, "{}"))
    wants.append(ApiFailure.rejected(403))
    replies.append(Reply.json(500, "{}"))
    wants.append(ApiFailure.unavailable(500))
    replies.append(Reply.json(200, "nope"))
    wants.append(ApiFailure.malformed())
    replies.append(Reply.json(200, '{"devices":[{"hostname":"x"}]}'))
    wants.append(ApiFailure.malformed())
    replies.append(
        Reply.json(
            200,
            '{"devices":[{"id":"../keys","hostname":"' + name.as_str() + '","tags":["tag:js-agent"]}]}',
        )
    )
    wants.append(ApiFailure.malformed())
    replies.append(Reply.json(200, '{"devices":5}'))
    wants.append(ApiFailure.malformed())
    replies.append(Reply.json(200, '{"devices":[{"id":"d1","hostname":"x","tags":5}]}'))
    wants.append(ApiFailure.malformed())
    for i in range(len(replies)):
        var one = List[Reply]()
        one.append(replies[i].copy())
        var server = _server(name.as_str(), String(DEVICES_ROUTE), one^)
        var _m5 = mode_at(server, _clock())
        var out = run_forget(server, _m5, name)
        assert_true(Bool(out.error), String(wants[i]))
        assert_true(out.error.value() == NetworkError.device_delete(wants[i].copy()), String(wants[i]))
        assert_equal(_deletes(server), 0, String(wants[i]))

    var no_token = tailscale_server_without(name.as_str(), [String(TOKEN_ROUTE)])
    no_token.on(String(TOKEN_ROUTE), Reply.json(401, "{}"))
    var _m6 = mode_at(no_token, _clock())
    var out = run_forget(no_token, _m6, name)
    assert_true(Bool(out.error))
    assert_true(out.error.value() == NetworkError.credentials(ApiFailure.rejected(401)))
    assert_equal(count(no_token, String(TOKEN_ROUTE)), 1)


def test_a_device_without_our_tag_is_not_deleted() raises:
    """A device with the host's name but without the configured tag (no tags,
    or other tags) is left alone and no delete is sent for it, while the host's
    own tagged device is deleted."""
    var name = host()
    var list = String('{"devices":[{"id":"d1","hostname":"') + name.as_str() + '","tags":["tag:js-agent"]},'
    list += '{"id":"d2","hostname":"' + name.as_str() + '"},'
    list += '{"id":"d3","hostname":"' + name.as_str() + '","tags":["tag:other"]}]}'
    var one = List[Reply]()
    one.append(Reply.json(200, list))
    var server = _server(name.as_str(), String(DEVICES_ROUTE), one^)
    var _m7 = mode_at(server, _clock())
    assert_false(Bool(run_forget(server, _m7, name).error))
    assert_equal(count(server, String(DELETE_D1)), 1)
    assert_equal(count(server, "DELETE /api/v2/device/d2"), 0)
    assert_equal(count(server, "DELETE /api/v2/device/d3"), 0)


def _padded_list(len: Int) -> String:
    var out = String('{"devices":[]}')
    while out.byte_length() < len:
        out += " "
    return out^


def test_an_answer_over_the_limit_on_the_device_list_is_a_transport_failure_and_exactly_the_limit_is_read() raises:
    """A device list of exactly the limit is read and `forget` succeeds; one
    byte more fails every attempt as a transport failure under `DeviceDelete`,
    which is tried the limit's number of times."""
    var name = host()
    var exact = List[Reply]()
    exact.append(Reply.json(200, _padded_list(ANSWER_LIMIT)))
    var read = _server(name.as_str(), String(DEVICES_ROUTE), exact^)
    var _m8 = mode_at(read, _clock())
    assert_false(Bool(run_forget(read, _m8, name).error))
    assert_equal(count(read, String(DEVICES_ROUTE)), 1)

    var over = List[Reply]()
    over.append(Reply.json(200, _padded_list(ANSWER_LIMIT + 1)))
    var refused = _server(name.as_str(), String(DEVICES_ROUTE), over^)
    var _m9 = mode_at(refused, _clock())
    var out = run_forget(refused, _m9, name)
    assert_true(Bool(out.error))
    assert_equal(out.error.value().kind, NetworkError.DEVICE_DELETE)
    assert_equal(out.error.value().failure.kind, ApiFailure.TRANSPORT)
    assert_equal(count(refused, String(DEVICES_ROUTE)), FORGET_ATTEMPTS)
    assert_equal(_deletes(refused), 0)


def main() raises:
    test_forget_deletes_the_hosts_device_and_is_idempotent()
    test_a_device_already_gone_is_not_an_error_and_every_match_is_deleted()
    test_forget_retries_a_transient_failure_up_to_the_limit()
    test_forget_failures_are_typed()
    test_a_device_without_our_tag_is_not_deleted()
    test_an_answer_over_the_limit_on_the_device_list_is_a_transport_failure_and_exactly_the_limit_is_read()
    print("test_tailscale_forget: PASS")
