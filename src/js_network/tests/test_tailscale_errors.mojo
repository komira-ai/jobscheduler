# =============================================================================
# test_tailscale_errors.mojo: every failure of the API maps to a typed error:
# the token exchange, the key mint and the transport. None of the errors holds
# the body the server sent, which can echo a secret.
#
# The port of crates/js-lease-server/tests/network/tailscale_errors.rs (the
# four tests; the transport and limit test of the Rust file is split between
# test_http.mojo, at the level of the exchange, and the transport cases here,
# at the level of the API). A token answer must say `"token_type":"Bearer"`
# and hold an `expires_in` of 1 to 86400 seconds, which the answer of
# Tailscale does (the OAuth package of komira reads it), so the good bodies of
# the Rust test carry it. The https case reads the throwaway certificates of
# komira's `http_core`, staged by the BUCK file.
# =============================================================================

from clock import ManualClock
from std.testing import assert_equal, assert_false, assert_true

from js_network import ANSWER_LIMIT, ApiFailure, NetworkError, TailscaleSettings
from js_network.testing import (
    AUTH_KEY,
    CLIENT_SECRET,
    KEY_ROUTE,
    TAG,
    TEN_MINUTES_NS,
    TOKEN,
    TOKEN_ROUTE,
    api_at,
    binary,
    count,
    ctx,
    host,
    mode_at,
    mode_over,
    run_check,
    run_prepare,
    tailscale_server,
    tailscale_server_without,
)
from js_provider_lambdalabs import CannedServer, Reply

comptime LEAF_CERT = "src/http_core/tests/fixtures/tls/leaf_cert.pem"
comptime LEAF_KEY = "src/http_core/tests/fixtures/tls/leaf_key.pem"


def _clock() -> ManualClock:
    return ManualClock(UInt64(1_000_000_000_000))


def _good_token(extra: String = "") -> String:
    return '{"access_token":"t","token_type":"Bearer","expires_in":60' + extra + "}"


def _token_failure(var reply: Reply) raises -> NetworkError:
    """The error `check` gives when the token route answers `reply`."""
    var name = host()
    var server = tailscale_server_without(name.as_str(), [String(TOKEN_ROUTE)])
    server.on(String(TOKEN_ROUTE), reply^)
    var mode = mode_at(server, _clock())
    var out = run_check(server, mode)
    if not out.error:
        raise Error("the check passed")
    return out.error.take()


def _mint_failure(var reply: Reply) raises -> NetworkError:
    """The error `prepare` gives when the key route answers `reply`."""
    var name = host()
    var server = tailscale_server_without(name.as_str(), [String(KEY_ROUTE)])
    server.on(String(KEY_ROUTE), reply^)
    var mode = mode_at(server, _clock())
    var out = run_prepare(server, mode, ctx(name, TEN_MINUTES_NS))
    if not out.error:
        raise Error("the launch passed")
    return out.error.take()


def _statuses() -> List[Int]:
    return [400, 401, 403, 499, 500, 503, 599, 302]


def _failure_of(status: Int) -> ApiFailure:
    if status < 400:
        return ApiFailure.unexpected(status)
    if status < 500:
        return ApiFailure.rejected(status)
    return ApiFailure.unavailable(status)


def test_token_errors_are_typed() raises:
    """Each class of answer to the token exchange is its own typed failure
    under `Credentials`: 4xx refused, 5xx unavailable, any other status
    unexpected, and a success without a usable token malformed."""
    for status in _statuses():
        var err = _token_failure(Reply.json(status, "{}"))
        assert_true(err == NetworkError.credentials(_failure_of(status)), String(status))
    var malformed: List[String] = [
        "not json",
        "{}",
        '{"access_token":"x"}',
        '{"access_token":"","token_type":"Bearer","expires_in":60}',
        '{"access_token":5,"token_type":"Bearer","expires_in":60}',
    ]
    for body in malformed:
        var err = _token_failure(Reply.json(200, body))
        assert_true(err == NetworkError.credentials(ApiFailure.malformed()), body)


def test_any_success_status_with_a_good_token_is_accepted() raises:
    """A 201 with a usable token is a token, as Rust accepts any 2xx."""
    var name = host()
    var server = tailscale_server_without(name.as_str(), [String(TOKEN_ROUTE)])
    server.on(String(TOKEN_ROUTE), Reply.json(201, _good_token()))
    var _m1 = mode_at(server, _clock())
    var out = run_check(server, _m1)
    assert_false(Bool(out.error))


def test_a_launch_without_a_token_is_a_credentials_failure() raises:
    """A launch whose token exchange fails reports `Credentials`, not a mint
    failure, and sends no key request."""
    var name = host()
    var server = tailscale_server_without(name.as_str(), [String(TOKEN_ROUTE)])
    server.on(String(TOKEN_ROUTE), Reply.json(401, "{}"))
    var _m2 = mode_at(server, _clock())
    var out = run_prepare(server, _m2, ctx(name, TEN_MINUTES_NS))
    assert_true(Bool(out.error))
    assert_true(out.error.value() == NetworkError.credentials(ApiFailure.rejected(401)))
    assert_equal(count(server, String(KEY_ROUTE)), 0)


def test_key_mint_errors_are_typed() raises:
    """Each class of answer to the key request is its own typed failure under
    `KeyMint`, including a success that holds no key; the text of one is the
    whole documented sentence."""
    var cases = List[Reply]()
    var wants = List[ApiFailure]()
    for status in [400, 403, 429, 500, 502, 301]:
        cases.append(Reply.json(status, "{}"))
        wants.append(_failure_of(status))
    var malformed: List[String] = ["not json", "{}", '{"key":""}', '{"key":7}']
    for body in malformed:
        cases.append(Reply.json(200, body))
        wants.append(ApiFailure.malformed())
    for i in range(len(cases)):
        var err = _mint_failure(cases[i].copy())
        assert_true(err == NetworkError.key_mint(wants[i].copy()), String(wants[i]))
    assert_equal(
        String(_mint_failure(Reply.json(403, "{}"))),
        "network: key mint failed: refused with status 403",
    )


def _is_transport_credentials(err: NetworkError) -> Bool:
    return err.kind == NetworkError.CREDENTIALS and err.failure.kind == ApiFailure.TRANSPORT


def test_a_transport_failure_of_the_token_exchange_is_a_credentials_failure() raises:
    """A connection that is refused fails the token exchange as a transport
    failure under `Credentials`, which is worth repeating."""
    var dead = CannedServer.plain()
    var url = dead.url("http")
    _ = dead^
    var idle = CannedServer.plain()
    var mode = mode_over(api_at(url, _clock(), 5000))
    var out = run_check(idle, mode)
    assert_true(Bool(out.error))
    assert_true(_is_transport_credentials(out.error.value()))
    assert_true(out.error.value().transient())


def test_an_answer_cut_short_is_a_credentials_transport_failure() raises:
    """An answer that stops before its length fails the token exchange as a
    transport failure."""
    var server = CannedServer.plain()
    var head = String("HTTP/1.1 200 OK\r\ncontent-length: 50\r\n\r\n{")
    var bytes = List[UInt8]()
    bytes.extend(Span(head.as_bytes()))
    server.on(String(TOKEN_ROUTE), Reply.raw(bytes^))
    var _m3 = mode_over(api_at(server.url("http"), _clock(), 5000))
    var out = run_check(server, _m3)
    assert_true(Bool(out.error))
    assert_true(_is_transport_credentials(out.error.value()))


def test_an_answer_over_the_limit_is_a_credentials_transport_failure() raises:
    """An answer one byte over the limit fails the token exchange as a
    transport failure."""
    var json = String(_good_token())
    var padded = json.copy()
    while padded.byte_length() < ANSWER_LIMIT + 1:
        padded += " "
    var server = CannedServer.plain()
    server.on(String(TOKEN_ROUTE), Reply.json(200, padded))
    var _m4 = mode_over(api_at(server.url("http"), _clock(), 60000))
    var out = run_check(server, _m4)
    assert_true(Bool(out.error))
    assert_true(_is_transport_credentials(out.error.value()))


def test_a_server_that_never_answers_is_a_credentials_transport_failure() raises:
    """A server that takes the request and says nothing fails the token
    exchange as a transport failure at the limit the API was built with."""
    var server = CannedServer.plain()
    server.on(String(TOKEN_ROUTE), Reply.hang())
    var _m5 = mode_over(api_at(server.url("http"), _clock(), 300))
    var out = run_check(server, _m5)
    assert_true(Bool(out.error))
    assert_true(_is_transport_credentials(out.error.value()))


def test_an_https_server_the_public_roots_do_not_vouch_for_is_a_transport_failure() raises:
    """With the bundled public roots only, a server whose certificate they do
    not vouch for fails the token exchange as a transport failure and sees no
    request."""
    var server = CannedServer.tls(String(LEAF_CERT), String(LEAF_KEY))
    server.on(String(TOKEN_ROUTE), Reply.json(200, _good_token()))
    var _m6 = mode_over(api_at(server.url("https"), _clock(), 30000))
    var out = run_check(server, _m6)
    assert_true(Bool(out.error))
    assert_true(_is_transport_credentials(out.error.value()))
    assert_equal(len(server.seen()), 0)


def _reason(status: Int) -> String:
    if status < 400:
        return "unexpected status " + String(status)
    if status < 500:
        return "refused with status " + String(status)
    return "server error, status " + String(status)


def test_no_error_or_text_holds_a_secret() raises:
    """The secrets a server echoes in an error body, and the client secret, the
    token and the key, appear in no error's text, nor in the text of the API,
    the mode, the settings or the contribution; each error text is the one
    fixed sentence of its step and status."""
    var echo = String('{"message":"bad ')
    echo += String(CLIENT_SECRET) + " " + String(TOKEN) + " " + String(AUTH_KEY)
    echo += '","access_token":"' + String(TOKEN) + '"}'
    var shown = String("")
    var echoed: List[Int] = [400, 401, 500, 302]
    for status in echoed:
        var token = _token_failure(Reply.json(status, echo))
        assert_equal(String(token), "network: credentials failed: " + _reason(status))
        var mint = _mint_failure(Reply.json(status, echo))
        assert_equal(String(mint), "network: key mint failed: " + _reason(status))
        shown += String(token) + "\n" + String(mint) + "\n"
    var good_echo = _mint_failure(Reply.json(200, echo))
    assert_equal(String(good_echo), "network: key mint failed: the answer is malformed")
    shown += String(good_echo) + "\n"

    var name = host()
    var server = tailscale_server(name.as_str())
    var mode = mode_at(server, _clock())
    var out = run_prepare(server, mode, ctx(name, TEN_MINUTES_NS))
    assert_false(Bool(out.error))
    shown += String(mode) + " " + String(out.contribution.value()) + "\n"
    shown += String(api_at(server.url("http"), _clock(), 5000)) + "\n"
    shown += String(TailscaleSettings(String(TAG), binary())) + "\n"
    for secret in [String(CLIENT_SECRET), String(TOKEN), String(AUTH_KEY)]:
        assert_true(shown.find(secret) < 0, secret + " is in:\n" + shown)
    assert_true(shown.find("***") >= 0, "the secret in the contribution prints as ***")


def main() raises:
    test_token_errors_are_typed()
    test_any_success_status_with_a_good_token_is_accepted()
    test_a_launch_without_a_token_is_a_credentials_failure()
    test_key_mint_errors_are_typed()
    test_a_transport_failure_of_the_token_exchange_is_a_credentials_failure()
    test_an_answer_cut_short_is_a_credentials_transport_failure()
    test_an_answer_over_the_limit_is_a_credentials_transport_failure()
    test_a_server_that_never_answers_is_a_credentials_transport_failure()
    test_an_https_server_the_public_roots_do_not_vouch_for_is_a_transport_failure()
    test_no_error_or_text_holds_a_secret()
    print("test_tailscale_errors: PASS")
