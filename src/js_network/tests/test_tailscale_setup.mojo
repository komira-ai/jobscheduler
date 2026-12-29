# =============================================================================
# test_tailscale_setup.mojo: building the API client and the mode: the base
# URL, the tailnet, the tag, and the description of a key.
#
# The port of crates/js-lease-server/tests/network/tailscale_setup.rs (the
# four tests) and of the inline test of src/network/tailscale.rs
# (a_key_description_is_cut_at_the_limit). The Rust `TailscaleApi::new` takes
# a `Duration`; here `TailscaleApi.new(base_url, tailnet, client, clock,
# timeout_ms)` takes milliseconds and a `Clock`, and `TailscaleMode.for_client`
# takes the clock last. `js_network.testing` holds the fixtures.
# =============================================================================

from clock import ManualClock
from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Secret

from js_network import (
    API_BASE,
    API_TIMEOUT_MS,
    KEY_DESCRIPTION_MAX,
    NetworkError,
    OAuthClient,
    TailscaleApi,
    TailscaleMode,
    TailscaleSettings,
    key_description,
    valid_tag,
)
from js_network.testing import (
    CLIENT_SECRET,
    TAG,
    TOKEN_ROUTE,
    binary,
    client,
    count,
    host,
    run_check,
    tailscale_server,
)

comptime BAD_URL = "api_url must be https://host[:port], or http:// with a loopback host, with no path or credentials"


def _clock() -> ManualClock:
    return ManualClock(UInt64(1_000_000_000_000))


def _api(base: String, tailnet: String) raises NetworkError -> TailscaleApi[ManualClock]:
    var small = OAuthClient(String("id"), Secret(String("secret")))
    return TailscaleApi[ManualClock].new(base, tailnet, small^, _clock(), 1000)


def _refused_api(base: String, tailnet: String) raises -> NetworkError:
    var refused = Optional[NetworkError]()
    try:
        _ = _api(base, tailnet)
    except e:
        refused = e^
    if not refused:
        raise Error(base + " with the tailnet " + tailnet + " was accepted")
    return refused.take()


def _refused_mode(tag: String) raises -> NetworkError:
    var refused = Optional[NetworkError]()
    try:
        _ = TailscaleMode.new(_api("https://example.org", "-"), TailscaleSettings(tag.copy(), binary()))
    except e:
        refused = e^
    if not refused:
        raise Error("the tag " + tag + " was accepted")
    return refused.take()


def test_a_base_url_is_https_or_loopback_http_with_no_path() raises:
    """A base URL is https to any host, or http to a loopback host, with no
    path, query or credentials; every other form is refused as
    misconfigured."""
    var ok: List[String] = [
        String(API_BASE),
        "https://tailscale.example.org:8443",
        "http://127.0.0.1:9",
        "http://[::1]:9",
        "http://localhost:9",
    ]
    for url in ok:
        _ = _api(url, "-")
    var bad: List[String] = [
        "ftp://example.org",
        "https://example.org/api",
        "https://example.org/",
        "https://example.org?x=1",
        "https://user:pw@example.org",
        "http://example.org",
        "http://10.0.0.1:9",
        "http://127.0.0.1:9/x",
        "example.org",
        "not a url",
        "",
    ]
    for url in bad:
        var err = _refused_api(url, "-")
        assert_equal(err.kind, NetworkError.MISCONFIGURED, url)


def test_a_refused_base_url_is_not_echoed() raises:
    """The refusal of a base URL is the one fixed sentence: it does not repeat
    the URL, which may carry a password."""
    var urls: List[String] = ["https://user:hunter2@example.org/x", "https://user:hunter2@example.org"]
    for url in urls:
        var err = _refused_api(url, "-")
        assert_equal(String(err), "network: " + String(BAD_URL))
        assert_true(String(err).find("hunter2") < 0)


def test_a_tailnet_must_stand_in_a_path() raises:
    """A tailnet is `-` or a name of letters, digits, `.`, `_` and `-`; one
    that could change the request path (a slash, a space, empty) is
    refused."""
    var ok: List[String] = ["-", "example.com", "corp_net-1"]
    for tailnet in ok:
        _ = _api("https://example.org", tailnet)
    var bad: List[String] = ["", "a/b", "a b", "../x", "a?b"]
    for tailnet in bad:
        var err = _refused_api("https://example.org", tailnet)
        assert_equal(err.kind, NetworkError.MISCONFIGURED, tailnet)


def test_a_tag_is_tag_colon_and_a_name() raises:
    """A tag is `tag:` and a name of letters, digits and `-`; anything else
    (no prefix, an empty name, a space or a colon in it) is refused with the
    tag quoted in the message."""
    var ok: List[String] = ["tag:js-agent", "tag:a1"]
    for tag in ok:
        _ = TailscaleMode.new(_api("https://example.org", "-"), TailscaleSettings(tag.copy(), binary()))
        assert_true(valid_tag(tag), tag)
    var bad: List[String] = ["js-agent", "tag:", "tag:js agent", "tag:a:b", "TAG:x y", ""]
    for tag in bad:
        assert_false(valid_tag(tag), tag)
        var err = _refused_mode(tag)
        assert_equal(err.kind, NetworkError.MISCONFIGURED, tag)
        assert_equal(
            err.text,
            'tailscale tag "' + tag + '" must be "tag:" and letters, digits or \'-\'',
        )


def test_for_client_uses_the_default_base_when_none_is_given() raises:
    """A mode for a client with no `api_url` is built without a request, over
    the real API's address with the ten-second limit."""
    assert_equal(String(API_BASE), "https://api.tailscale.com")
    assert_equal(API_TIMEOUT_MS, 10_000)
    var made = TailscaleMode[ManualClock].for_client(client(), String(TAG), binary(), None, _clock())
    var shown = String(made)
    assert_true(shown.find("api.tailscale.com") >= 0, shown)
    assert_true(shown.find(CLIENT_SECRET) < 0, shown)


def test_for_client_over_a_named_url_asks_the_credentials_own_tailnet() raises:
    """A mode for a client with an `api_url` calls that address, on the
    tailnet `-`, and `check` sends one token request there."""
    var name = host()
    var server = tailscale_server(name.as_str())
    var made = TailscaleMode[ManualClock].for_client(
        client(), String(TAG), binary(), Optional[String](server.url("http")), _clock()
    )
    var out = run_check(server, made)
    assert_false(Bool(out.error))
    assert_equal(count(server, String(TOKEN_ROUTE)), 1)
    assert_equal(len(server.seen()), 1)


def test_for_client_refuses_a_bad_url_or_tag() raises:
    """A mode for a client refuses an `api_url` the client cannot use and a
    tag that is not `tag:` and a name, both as misconfigured."""
    var refused = Optional[NetworkError]()
    try:
        _ = TailscaleMode[ManualClock].for_client(
            client(), String(TAG), binary(), Optional[String]("http://example.org"), _clock()
        )
    except e:
        refused = e^
    assert_true(Bool(refused))
    assert_equal(String(refused.value()), "network: " + String(BAD_URL))
    refused = None
    try:
        _ = TailscaleMode[ManualClock].for_client(client(), String("nope"), binary(), None, _clock())
    except e:
        refused = e^
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, NetworkError.MISCONFIGURED)


def test_a_key_description_is_cut_at_the_limit() raises:
    """A description of exactly the limit is kept whole and one character more
    is cut to the limit."""
    var at = String("h") * KEY_DESCRIPTION_MAX
    assert_equal(key_description(at), at)
    var over = String("h") * (KEY_DESCRIPTION_MAX + 1)
    assert_equal(key_description(over), at)
    assert_equal(key_description(String("short")), "short")
    assert_equal(KEY_DESCRIPTION_MAX, 50)


def main() raises:
    test_a_base_url_is_https_or_loopback_http_with_no_path()
    test_a_refused_base_url_is_not_echoed()
    test_a_tailnet_must_stand_in_a_path()
    test_a_tag_is_tag_colon_and_a_name()
    test_for_client_uses_the_default_base_when_none_is_given()
    test_for_client_over_a_named_url_asks_the_credentials_own_tailnet()
    test_for_client_refuses_a_bad_url_or_tag()
    test_a_key_description_is_cut_at_the_limit()
    print("test_tailscale_setup: PASS")
