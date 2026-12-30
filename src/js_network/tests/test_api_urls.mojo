# =============================================================================
# test_api_urls.mojo: building the API client and the mode: the base URL, the
# tailnet, the tag (js_network.tailscale_api, js_network.tailscale).
#
# The port of crates/js-lease-server/tests/network/tailscale_setup.rs
# (`a_base_url_is_https_or_loopback_http_with_no_path`,
# `a_refused_base_url_is_not_echoed`, `a_tailnet_must_stand_in_a_path`,
# `a_tag_is_tag_colon_and_a_name`), case for case, and of the inline test of
# crates/js-lease-server/src/network/tailscale_api.rs
# (`segments_and_loopback_hosts`, over `path_segment`, `loopback` and `cut`),
# with the refusals held by their whole text where the Rust tests match a
# part. Also here: the constants of the client, and `TailscaleMode.for_client`,
# which the Rust tests reach through the pool-file reader (a step of the
# server, not of this package): the default base URL, an `api_url` that
# replaces it, the tailnet `-`, and the refusals it passes on.
# No request is made by any case here.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_elastic import Secret

from js_network import (
    API_BASE,
    API_TIMEOUT_NS,
    NetworkError,
    OAuthClient,
    TailscaleApi,
    TailscaleMode,
)
from js_network.tailscale_api import QUOTED, cut, loopback, path_segment
from js_network._kit import binary, clock, settings, unused_api

comptime _BAD_URL = "network: api_url must be https://host[:port], or http:// with a loopback host, with no path or credentials"


def _api(base: String, tailnet: String) raises NetworkError -> TailscaleApi[ManualClock]:
    return TailscaleApi[ManualClock](base, tailnet, OAuthClient("id", Secret("secret")), clock(), 1_000_000_000)


def _mode(tag: String) raises NetworkError -> TailscaleMode[ManualClock]:
    """A mode of `tag` over an API that is never called. (A constructor whose
    error reaches a function that raises untyped `Error` crashes the compiler,
    so the loop below goes through this typed function.)"""
    return TailscaleMode[ManualClock](unused_api(), settings(tag))


def _said(base: String, tailnet: String) raises -> String:
    """The text of the refusal of `_api(base, tailnet)`; fails when it is
    accepted or the refusal is not `Misconfigured`."""
    try:
        _ = _api(base, tailnet)
    except e:
        assert_true(e.is_misconfigured(), String(e))
        return String(e)
    raise Error("accepted: " + base + " " + tailnet)


def test_a_base_url_is_https_or_loopback_http_with_no_path() raises:
    """Asserts which base URLs are accepted: https to any host with no path, http
    to a loopback host only (an address, a bracketed IPv6 address or
    `localhost`), and the real API's own address; and that every other form is
    refused as misconfigured with the one text: another scheme, credentials in
    the URL, a path, a trailing slash, a query, a non-loopback http host, and
    text that is no URL. Catches an https check that lets a path through, and an
    http check that lets a remote host through."""
    var good = List[String]()
    good.append(String(API_BASE))
    good.append("https://tailscale.example.org:8443")
    good.append("http://127.0.0.1:9")
    good.append("http://[::1]:9")
    good.append("http://localhost:9")
    for ok in good:
        _ = _api(ok, "-")
    var bad = List[String]()
    bad.append("ftp://example.org")
    bad.append("https://example.org/api")
    bad.append("https://example.org/")
    bad.append("https://example.org?x=1")
    bad.append("https://user:pw@example.org")
    bad.append("http://example.org")
    bad.append("http://10.0.0.1:9")
    bad.append("http://127.0.0.1:9/x")
    bad.append("example.org")
    bad.append("not a url")
    bad.append("")
    for url in bad:
        assert_equal(_said(url, "-"), String(_BAD_URL), "[" + url + "]")


def test_a_refused_base_url_is_not_echoed() raises:
    """Asserts that the refusal of a base URL does not repeat the URL, which may
    carry a password (`https://user:secret@host`) the refusal would write to the
    log and the status page. Catches a message that echoes what the operator
    wrote."""
    var said = _said("https://user:hunter2@example.org/x", "-")
    assert_false("hunter2" in said, said)
    assert_true("must be https://host" in said, said)
    said = _said("https://user:hunter2@example.org", "-")
    assert_false("hunter2" in said, said)


def test_a_tailnet_must_stand_in_a_path() raises:
    """Asserts that a tailnet is `-` or a name of letters, digits, `.`, `_` and
    `-`, and that one that could change the request path (a slash, a space,
    empty) is refused, quoted in the text. Catches a tailnet that can reach
    another path."""
    var good = List[String]()
    good.append("-")
    good.append("example.com")
    good.append("corp_net-1")
    for ok in good:
        _ = _api("https://example.org", ok)
    var bad = List[String]()
    bad.append("")
    bad.append("a/b")
    bad.append("a b")
    bad.append("../x")
    bad.append("a?b")
    for name in bad:
        assert_equal(
            _said("https://example.org", name),
            'network: tailnet "' + name + "\" must be letters, digits, '.', '_' or '-'",
        )


def test_a_tag_is_tag_colon_and_a_name() raises:
    """Asserts that a tag is `tag:` and a name, and that anything else (no prefix,
    empty name, a space or a colon in it, a prefix in capitals) is refused with
    the tag quoted in the whole text. Catches a tag check that accepts a space."""
    var good = List[String]()
    good.append("tag:js-agent")
    good.append("tag:a1")
    for ok in good:
        _ = _mode(ok)
    var bad = List[String]()
    bad.append("js-agent")
    bad.append("tag:")
    bad.append("tag:js agent")
    bad.append("tag:a:b")
    bad.append("TAG:x y")
    bad.append("")
    for tag in bad:
        var said = String("")
        try:
            _ = TailscaleMode[ManualClock](unused_api(), settings(tag))
        except e:
            assert_true(e.is_misconfigured(), String(e))
            said = String(e)
        assert_equal(
            said,
            'network: tailscale tag "' + tag + '" must be "tag:" and letters, digits or \'-\'',
        )


def test_the_constants_of_the_client() raises:
    """Asserts the address of Tailscale's API and its limits' values: a request is
    bounded by ten seconds. Catches a changed address or bound."""
    assert_equal(String(API_BASE), "https://api.tailscale.com")
    assert_equal(API_TIMEOUT_NS, UInt64(10_000_000_000))


def test_segments_and_loopback_hosts() raises:
    """Asserts which texts stand as a path segment and which hosts are loopback,
    including bracketed IPv6 and a name that only starts like one, and that the
    quoted part of a transport error is cut at the limit. Catches `127.0.0.1`
    matched as a prefix and a quoted error that grows without bound."""
    var segments = List[String]()
    segments.append("-")
    segments.append("a.b_c-1")
    segments.append("example.com")
    for ok in segments:
        assert_true(path_segment(ok), ok)
    var not_segments = List[String]()
    not_segments.append("")
    not_segments.append("a/b")
    not_segments.append("a b")
    not_segments.append("a?b")
    not_segments.append("é")
    for bad in not_segments:
        assert_false(path_segment(bad), bad)
    var hosts = List[String]()
    hosts.append("127.0.0.1")
    hosts.append("localhost")
    hosts.append("[::1]")
    hosts.append("127.9.9.9")
    for ok in hosts:
        assert_true(loopback(ok), ok)
    var remote = List[String]()
    remote.append("10.0.0.1")
    remote.append("example.com")
    remote.append("127.0.0.1.example.com")
    remote.append("[2001:db8::1]")
    for bad in remote:
        assert_false(loopback(bad), bad)
    assert_equal(QUOTED, 200)
    assert_equal(cut(String("x") * (QUOTED + 5)).byte_length(), QUOTED)
    assert_equal(cut("short"), "short")


def test_the_mode_for_a_client_builds_over_the_default_address_or_the_one_named() raises:
    """Asserts that `TailscaleMode.for_client` makes no request, takes the real
    API's address when no `api_url` is named and the named one when it is, and
    passes on the refusal of an `api_url` that is not usable and of a tag that is
    not one, with the same texts as the parts. Catches a mode that ignores the
    `api_url` of the pool."""
    var by_default = TailscaleMode.for_client(
        OAuthClient("id", Secret("secret")), "tag:js-agent", binary(), Optional[String](), clock()
    )
    assert_true(String(API_BASE) in String(by_default), String(by_default))
    assert_true("tag:js-agent" in String(by_default), String(by_default))
    var named = TailscaleMode.for_client(
        OAuthClient("id", Secret("secret")), "tag:js-agent", binary(), Optional[String]("http://127.0.0.1:9"), clock()
    )
    assert_true("http://127.0.0.1:9" in String(named), String(named))
    assert_false("secret" in String(named), String(named))

    var said = String("")
    try:
        _ = TailscaleMode.for_client(
            OAuthClient("id", Secret("secret")), "tag:js-agent", binary(), Optional[String]("http://example.org"), clock()
        )
    except e:
        said = String(e)
    assert_equal(said, String(_BAD_URL))
    said = String("")
    try:
        _ = TailscaleMode.for_client(OAuthClient("id", Secret("secret")), "js-agent", binary(), Optional[String](), clock())
    except e:
        said = String(e)
    assert_equal(said, 'network: tailscale tag "js-agent" must be "tag:" and letters, digits or \'-\'')


def main() raises:
    test_a_base_url_is_https_or_loopback_http_with_no_path()
    test_a_refused_base_url_is_not_echoed()
    test_a_tailnet_must_stand_in_a_path()
    test_a_tag_is_tag_colon_and_a_name()
    test_the_constants_of_the_client()
    test_segments_and_loopback_hosts()
    test_the_mode_for_a_client_builds_over_the_default_address_or_the_one_named()
    print("test_api_urls: PASS")
