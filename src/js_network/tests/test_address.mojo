# =============================================================================
# test_address.mojo: the rules for the texts the Tailscale client puts in a
# request: the base URL of the API, the host of a loopback server, a path
# segment, and a cut error text.
#
# The port of the inline test of crates/js-lease-server/src/network/
# tailscale_api.rs (segments_and_loopback_hosts) and of the base-URL tests of
# crates/js-lease-server/tests/network/tailscale_setup.rs (the Rust `new`
# parses the URL; here `parse_base` does and `TailscaleApi.new` calls it).
# The loopback lists carry more IPv6 forms than the Rust test, which the Rust
# `IpAddr` parser decides.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_network import NetworkError, cut, has_http_host, is_loopback, parse_base, path_segment

comptime BAD_URL = "api_url must be https://host[:port], or http:// with a loopback host, with no path or credentials"


def _refusal(url: String) raises -> NetworkError:
    var refused = Optional[NetworkError]()
    try:
        _ = parse_base(url)
    except e:
        refused = e^
    if not refused:
        raise Error(url + " was accepted")
    return refused.take()


def test_which_texts_stand_as_a_path_segment() raises:
    """A segment is letters, digits, `.`, `_` and `-` and is not empty."""
    var ok: List[String] = ["-", "a.b_c-1", "example.com", "Z", "0"]
    for text in ok:
        assert_true(path_segment(text), text)
    var bad: List[String] = ["", "a/b", "a b", "a?b", "é", "a#b", "a%2fb", "a\nb"]
    for text in bad:
        assert_false(path_segment(text), text)


def test_which_hosts_are_loopback() raises:
    """Loopback is `localhost`, an address of 127.0.0.0/8 and the IPv6
    loopback, bracketed or bare; a name that only starts like one, a private
    address and a malformed address are not."""
    var ok: List[String] = [
        "127.0.0.1",
        "localhost",
        "[::1]",
        "127.9.9.9",
        "::1",
        "0:0:0:0:0:0:0:1",
        "[0:0:0:0:0:0:0:1]",
    ]
    for host in ok:
        assert_true(is_loopback(host), host)
    var bad: List[String] = [
        "10.0.0.1",
        "example.com",
        "127.0.0.1.example.com",
        "[2001:db8::1]",
        "::2",
        "::ffff:127.0.0.1",
        "127.0.0",
        "127.0.0.256",
        "127.0.0.1.1",
        "1:2:3:4:5:6:7:8:9",
        "::1::",
        "",
    ]
    for host in bad:
        assert_false(is_loopback(host), host)


def test_an_error_text_is_cut_at_two_hundred_characters() raises:
    """`cut` keeps the first 200 characters (not bytes) and a shorter text as
    it is; the limit can be given."""
    var long = String("")
    for _ in range(205):
        long += "x"
    assert_equal(cut(long).byte_length(), 200)
    assert_equal(cut(String("short")), "short")
    var wide = String("")
    for _ in range(205):
        wide += "é"
    var kept = cut(wide)
    assert_equal(kept.byte_length(), 400)
    assert_true(kept == cut(wide, 200))
    assert_equal(cut(String("abcdef"), 3), "abc")
    assert_equal(cut(String(""), 3), "")


def test_a_base_url_is_https_or_loopback_http_with_no_path() raises:
    """https to any host with no path, and http to a loopback host only (an
    address, a bracketed IPv6 address or `localhost`), are read as they are;
    every other form is refused as misconfigured."""
    var https_ok: List[String] = ["https://api.tailscale.com", "https://tailscale.example.org:8443"]
    for url in https_ok:
        var base = parse_base(url)
        assert_true(base.https, url)
        assert_equal(base.base, url)
    var http_ok: List[String] = ["http://127.0.0.1:9", "http://[::1]:9", "http://localhost:9"]
    for url in http_ok:
        var base = parse_base(url)
        assert_false(base.https, url)
        assert_equal(base.base, url)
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
        var err = _refusal(url)
        assert_equal(err.kind, NetworkError.MISCONFIGURED, url)
        assert_equal(err.text, BAD_URL, url)


def test_a_refused_base_url_is_not_echoed() raises:
    """The refusal of a base URL does not repeat the URL, which may carry a
    password: the message is the whole documented sentence, for a URL with a
    path and for one with credentials."""
    var urls: List[String] = ["https://user:hunter2@example.org/x", "https://user:hunter2@example.org"]
    for url in urls:
        var err = _refusal(url)
        assert_equal(err.text, BAD_URL)
        assert_true(err.text.find("hunter2") < 0, err.text)
        assert_true(String(err).find("hunter2") < 0, String(err))
        assert_equal(String(err), "network: " + String(BAD_URL))


def test_malformed_addresses_are_not_loopback() raises:
    """An address is loopback only when it is read whole: a group that is too
    long or not hex, a dotted tail that is not an address, an IPv4 address
    with a part that is empty, too long, or not a number, and an IPv6 address
    that is not `::1` are not."""
    var bad: List[String] = [
        "1:2:3:4:5:6:7:8",
        "1::1",
        "::A",
        "::g",
        "::12345",
        "::1.2.3",
        "::1.2.3.x",
        "127..0.1",
        "127.0.0.0001",
        "127.0.0.a",
    ]
    for host in bad:
        assert_false(is_loopback(host), host)
    assert_true(is_loopback(String("::0001")))
    assert_true(is_loopback(String("0:0:0:0:0:0:0:0001")))


def test_a_base_url_with_a_bad_authority_is_refused() raises:
    """A host with no closing bracket, text after the bracket that is not a
    port, a port that is empty, too long, not a number or over 65535, an empty
    host, and a space or control character in the authority are refused."""
    var bad: List[String] = [
        "http://[::1",
        "http://[::1]x",
        "http://[::1]:x",
        "http://127.0.0.1:",
        "http://127.0.0.1:123456",
        "http://127.0.0.1:x",
        "http://127.0.0.1:65536",
        "http://:80",
        "https://exa mple.org",
        "https://example.org\n",
    ]
    for url in bad:
        assert_equal(_refusal(url).kind, NetworkError.MISCONFIGURED, url)
    assert_equal(parse_base(String("http://127.0.0.1:65535")).base, "http://127.0.0.1:65535")


def test_a_scheme_in_capitals_is_read_as_hyper_reads_it() raises:
    """`HTTPS://` and `Http://` are the schemes `https` and `http`, and the
    base keeps the scheme in lower case."""
    var s = parse_base(String("HTTPS://Example.org:8443"))
    assert_true(s.https)
    assert_equal(s.base, "https://Example.org:8443")
    var l = parse_base(String("Http://127.0.0.1:9"))
    assert_false(l.https)
    assert_equal(l.base, "http://127.0.0.1:9")
    assert_equal(_refusal(String("HTTP://example.org")).text, BAD_URL)


def test_which_urls_are_http_with_a_host() raises:
    """An `http` or `https` URL with a host, whatever follows the host, is
    one; another scheme, an empty host, and a space or control character are
    not."""
    var ok: List[String] = ["http://example.org", "https://example.org:7301", "http://example.org/path", "https://h?x=1", "HTTP://example.org", "Https://u@h:80/x", "http://[::1]:80"]
    for url in ok:
        assert_true(has_http_host(url), url)
    var bad: List[String] = ["ftp://example.org", "http://", "https:///x", "http://a b", "http://a\tb", "example.org", "", "http://h:abc", "http://[::1", "http://:80", "http://h:99999", "http://u@"]
    for url in bad:
        assert_false(has_http_host(url), url)


def main() raises:
    test_which_texts_stand_as_a_path_segment()
    test_which_hosts_are_loopback()
    test_an_error_text_is_cut_at_two_hundred_characters()
    test_a_base_url_is_https_or_loopback_http_with_no_path()
    test_a_refused_base_url_is_not_echoed()
    test_malformed_addresses_are_not_loopback()
    test_a_base_url_with_a_bad_authority_is_refused()
    test_a_scheme_in_capitals_is_read_as_hyper_reads_it()
    test_which_urls_are_http_with_a_host()
    print("test_address: PASS")
