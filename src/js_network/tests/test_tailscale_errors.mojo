# =============================================================================
# test_tailscale_errors.mojo: every failure of the API maps to a typed error:
# the token exchange, the key mint, and the transport. None of the errors holds
# the body the server sent, which can echo a secret.
#
# The port of crates/js-lease-server/tests/network/tailscale_errors.rs, case for
# case: `token_errors_are_typed` (each status class and each malformed token
# answer), `a_launch_without_a_token_is_a_credentials_failure`,
# `key_mint_errors_are_typed`, `transport_failures_and_the_answer_limit` and
# `no_error_or_debug_holds_a_secret`. Added: a server with no token route, which
# answers 404 (the fake's default), is a refusal.
# Not ported: the last case of the Rust transport test, a server that takes the
# request and says nothing until the client's time limit ends it. That case
# passes only by a real timeout racing the server, which a test must not do; the
# time limit is an argument of the client (`timeout_ns`) that the transport
# failures here exercise through a closed port and a cut answer. The Rust
# `Debug` of the error is its text here (one `Writable` form), which the last
# test searches for the three secrets.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_network import ANSWER_LIMIT, ApiFailure, NetworkError
from js_network._kit import (
    OP_CHECK,
    ApiLeg,
    ModeLeg,
    api_at,
    clock,
    host,
    mode_at,
    settings,
)
from js_network._testing import (
    AUTH_KEY,
    CLIENT_SECRET,
    KEY_ROUTE,
    TOKEN,
    TOKEN_ROUTE,
    Fake,
    Reply,
    closed_port_url,
)

comptime _TIMEOUT_NS: UInt64 = 5_000_000_000


def _token_failure(reply: Reply) raises -> NetworkError:
    """The error `check` raises when the token route answers `reply`."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(String(TOKEN_ROUTE), reply)
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)
    leg.op = OP_CHECK
    fake.during(leg)
    assert_true(leg.failed(), "the token exchange was accepted")
    return leg.error.value().copy()


def _mint_failure(reply: Reply) raises -> NetworkError:
    """The error `prepare` raises when the key route answers `reply`."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(String(KEY_ROUTE), reply)
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)
    fake.during(leg)
    assert_true(leg.failed(), "the key was minted")
    return leg.error.value().copy()


def _check_expects(body_reply: Reply, failure: ApiFailure) raises:
    var got = _token_failure(body_reply)
    assert_true(got == NetworkError.Credentials(failure.copy()), String(failure) + " but " + String(got))


def test_token_errors_are_typed() raises:
    """Asserts that each class of answer to the token exchange is its own typed
    failure, under `Credentials`: 4xx refused, 5xx unavailable, any other status
    unexpected, and a success without a usable token malformed. Catches a status
    class mapped to the wrong failure, a boundary (499, 500, 599) off by one and
    an empty or mistyped token accepted."""
    _check_expects(Reply.json(400, "{}"), ApiFailure.Rejected(400))
    _check_expects(Reply.json(401, "{}"), ApiFailure.Rejected(401))
    _check_expects(Reply.json(403, "{}"), ApiFailure.Rejected(403))
    _check_expects(Reply.json(499, "{}"), ApiFailure.Rejected(499))
    _check_expects(Reply.json(500, "{}"), ApiFailure.Unavailable(500))
    _check_expects(Reply.json(503, "{}"), ApiFailure.Unavailable(503))
    _check_expects(Reply.json(599, "{}"), ApiFailure.Unavailable(599))
    _check_expects(Reply.json(302, "{}"), ApiFailure.Unexpected(302))
    _check_expects(Reply.json(200, "not json"), ApiFailure.Malformed())
    _check_expects(Reply.json(200, "{}"), ApiFailure.Malformed())
    _check_expects(Reply.json(200, '{"access_token":"x"}'), ApiFailure.Malformed())
    _check_expects(Reply.json(200, '{"access_token":"","expires_in":60}'), ApiFailure.Malformed())
    _check_expects(Reply.json(200, '{"access_token":5,"expires_in":60}'), ApiFailure.Malformed())


def test_a_server_with_no_token_route_refuses() raises:
    """Asserts that a server that has no token route (it answers 404) is a
    refusal under `Credentials`. Catches a 404 read as a success."""
    var fake = Fake.empty()
    var leg = ModeLeg(mode_at(fake.url(), clock()), host())
    leg.op = OP_CHECK
    fake.during(leg)
    assert_true(leg.error.value() == NetworkError.Credentials(ApiFailure.Rejected(404)))


def test_a_launch_without_a_token_is_a_credentials_failure() raises:
    """Asserts that a launch whose token exchange fails reports `Credentials`, not
    a mint failure, and sends no key request. Catches a mint attempted without a
    token."""
    var name = host()
    var fake = Fake.tailscale(name.as_str())
    fake.set(String(TOKEN_ROUTE), Reply.json(401, "{}"))
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)
    fake.during(leg)
    assert_true(leg.error.value() == NetworkError.Credentials(ApiFailure.Rejected(401)))
    assert_equal(fake.count(String(KEY_ROUTE)), 0)


def _mint_expects(reply: Reply, failure: ApiFailure) raises:
    var got = _mint_failure(reply)
    assert_true(got == NetworkError.KeyMint(failure.copy()), String(failure) + " but " + String(got))


def test_key_mint_errors_are_typed() raises:
    """Asserts that each class of answer to the key request is its own typed
    failure under `KeyMint`, including a success that holds no key, an empty key
    and a key of the wrong type; and the whole text of a refusal. Catches a key
    failure reported as a credentials failure and an empty key accepted."""
    _mint_expects(Reply.json(400, "{}"), ApiFailure.Rejected(400))
    _mint_expects(Reply.json(403, "{}"), ApiFailure.Rejected(403))
    _mint_expects(Reply.json(429, "{}"), ApiFailure.Rejected(429))
    _mint_expects(Reply.json(500, "{}"), ApiFailure.Unavailable(500))
    _mint_expects(Reply.json(502, "{}"), ApiFailure.Unavailable(502))
    _mint_expects(Reply.json(301, "{}"), ApiFailure.Unexpected(301))
    _mint_expects(Reply.json(200, "not json"), ApiFailure.Malformed())
    _mint_expects(Reply.json(200, "{}"), ApiFailure.Malformed())
    _mint_expects(Reply.json(200, '{"key":""}'), ApiFailure.Malformed())
    _mint_expects(Reply.json(200, '{"key":7}'), ApiFailure.Malformed())
    assert_equal(
        String(_mint_failure(Reply.json(403, "{}"))),
        "network: key mint failed: refused with status 403",
    )


def _is_transport(leg: ApiLeg) -> Bool:
    if not leg.error:
        return False
    var failure = leg.error.value().failure()
    return Bool(failure) and failure.value().is_transport()


def test_a_refused_connection_is_a_transport_failure() raises:
    """Asserts that a connection to a port nothing listens on is a transport
    failure under `Credentials`, and that a transport failure is worth repeating.
    Catches a refused connection reported as a refusal by the server."""
    var leg = ApiLeg(api_at(closed_port_url(), clock(), _TIMEOUT_NS))
    leg.run()
    assert_true(_is_transport(leg), leg.said())
    assert_true(leg.said().startswith("network: credentials failed: the request failed: "), leg.said())
    assert_true(ApiFailure.Transport("").transient())


def test_an_answer_cut_short_is_a_transport_failure() raises:
    """Asserts that an answer that stops before its stated length is a transport
    failure. Catches a half-read body parsed as an answer."""
    var fake = Fake.empty()
    fake.on(String(TOKEN_ROUTE), Reply.cut(200, 50, "{"))
    var leg = ApiLeg(api_at(fake.url(), clock(), _TIMEOUT_NS))
    fake.during(leg)
    assert_true(_is_transport(leg), leg.said())
    var again = String("")
    try:
        fake.during(leg)
    except e:
        again = String(e)
    assert_equal(again, "the fake has hung up")


def _padded(json: String, length: Int) -> String:
    return json + String(" ") * (length - json.byte_length())


def test_an_answer_is_read_up_to_the_limit_and_no_further() raises:
    """Asserts that an answer of one byte over `ANSWER_LIMIT` is a transport
    failure and one of exactly the limit is read (a token followed by spaces).
    Catches a limit that cuts a legal answer or reads without bound."""
    var json = '{"access_token":"t","expires_in":60}'
    var fake = Fake.empty()
    fake.on(String(TOKEN_ROUTE), Reply.json(200, _padded(json, ANSWER_LIMIT + 1)))
    var leg = ApiLeg(api_at(fake.url(), clock(), 30_000_000_000))
    fake.during(leg)
    assert_true(_is_transport(leg), leg.said())

    fake.set(String(TOKEN_ROUTE), Reply.json(200, _padded(json, ANSWER_LIMIT)))
    var again = ApiLeg(api_at(fake.url(), clock(), 30_000_000_000))
    fake.during(again)
    assert_false(again.failed(), again.said())


def test_the_answer_limit_is_eight_mebibytes() raises:
    """Asserts the limit's value. Catches a limit that grew."""
    assert_equal(ANSWER_LIMIT, 8 * 1024 * 1024)


def test_no_error_or_text_form_holds_a_secret() raises:
    """Asserts that the secrets the server echoes in an error body, and the client
    secret, the token and the key, appear in no error's text, nor in the text of
    the API, the mode or the settings; and that the secret in a contribution
    prints as `***`. Catches an error built from an answer's body and a text form
    that shows a held secret."""
    var echo = (
        '{"message":"bad ' + String(CLIENT_SECRET) + " " + String(TOKEN) + " " + String(AUTH_KEY)
        + '","access_token":"' + String(TOKEN) + '"}'
    )
    var shown = String("")
    var statuses = List[Int]()
    statuses.append(400)
    statuses.append(401)
    statuses.append(500)
    statuses.append(302)
    for status in statuses:
        shown += String(_token_failure(Reply.json(status, echo))) + "\n"
        shown += String(_mint_failure(Reply.json(status, echo))) + "\n"
    shown += String(_mint_failure(Reply.json(200, echo))) + "\n"

    var name = host()
    var fake = Fake.tailscale(name.as_str())
    var leg = ModeLeg(mode_at(fake.url(), clock()), name)
    fake.during(leg)
    assert_false(leg.failed(), leg.said())
    shown += String(leg.mode) + " " + leg.contribution_text + "\n"
    shown += String(api_at(fake.url(), clock(), _TIMEOUT_NS)) + "\n"
    shown += String(settings("tag:js-agent")) + "\n"
    var secrets = List[String]()
    secrets.append(String(CLIENT_SECRET))
    secrets.append(String(TOKEN))
    secrets.append(String(AUTH_KEY))
    for secret in secrets:
        assert_false(secret in shown, secret + " is in:\n" + shown)
    assert_true("***" in leg.contribution_text, "the secret in the contribution prints as ***: " + leg.contribution_text)


def main() raises:
    test_token_errors_are_typed()
    test_a_server_with_no_token_route_refuses()
    test_a_launch_without_a_token_is_a_credentials_failure()
    test_key_mint_errors_are_typed()
    test_a_refused_connection_is_a_transport_failure()
    test_an_answer_cut_short_is_a_transport_failure()
    test_an_answer_is_read_up_to_the_limit_and_no_further()
    test_the_answer_limit_is_eight_mebibytes()
    test_no_error_or_text_form_holds_a_secret()
    print("test_tailscale_errors: PASS")
