# =============================================================================
# test_server_url.mojo: the `--server` address: https anywhere, http only to
# the machine itself.
#
# The port of crates/js-client/tests/js_client/server_url.rs and of the unit
# test in crates/js-client/src/server_url.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_client import JobError, ServerUrl


def _refused(text: String) raises -> String:
    """The message `ServerUrl.parse` refuses `text` with, `accepted` when it
    does not."""
    try:
        _ = ServerUrl.parse(text)
    except e:
        assert_equal(e.kind, JobError.FLAG)
        assert_equal(e.flag, "--server")
        return e.message()
    return String("accepted")


def test_https_anywhere_and_http_to_loopback_are_accepted() raises:
    """Every address the Rust client accepts gives the base it gives (no
    trailing slash) and says whether it is https."""
    var texts: List[String] = [
        "https://example.com",
        "https://example.com:8443/",
        "http://localhost:8080",
        "http://LocalHost",
        "http://127.0.0.1:9",
        "http://127.1.2.3",
        "http://[::1]:9",
    ]
    var bases: List[String] = [
        "https://example.com",
        "https://example.com:8443",
        "http://localhost:8080",
        "http://LocalHost",
        "http://127.0.0.1:9",
        "http://127.1.2.3",
        "http://[::1]:9",
    ]
    var secure: List[Bool] = [True, True, False, False, False, False, False]
    for i in range(len(texts)):
        var got = ServerUrl.parse(texts[i])
        assert_equal(got.base, bases[i], texts[i])
        assert_equal(got.https, secure[i], texts[i])


def test_every_other_address_is_refused_with_its_reason() raises:
    """Each rule refuses with its message, quoted as Rust's `{:?}` quotes the
    text; plain http off the loopback beats a user or a path."""
    var plain = String(
        "is plain http to a host off the loopback: a bearer token never"
        " crosses a network in clear, use https://"
    )
    var path = String("must be scheme://host:port with no path or query")
    var scheme = String("must start with https:// (or http:// for a loopback host)")
    var texts: List[String] = [
        "http://example.com",
        "http://10.0.0.1:80",
        "http://user@example.com/x",
        "https://user@example.com",
        "http://user:pw@localhost",
        "https://user@example.com/path",
        "https://example.com/path",
        "https://example.com?x=1",
        "https://example.com/?",
        "ftp://example.com",
        "example.com:80",
        "/path",
        "*",
        "http://localhost.example",
        "http://127.0.0.256",
        "http://127.00.0.1",
        "http://[::2]",
    ]
    var whys: List[String] = [
        plain,
        plain,
        plain,
        "must not carry a user",
        "must not carry a user",
        "must not carry a user",
        path,
        path,
        path,
        scheme,
        scheme,
        scheme,
        scheme,
        plain,
        plain,
        plain,
        plain,
    ]
    for i in range(len(texts)):
        assert_equal(_refused(texts[i]), '--server: "' + texts[i] + '" ' + whys[i])


def test_the_text_is_quoted_as_rust_quotes_it() raises:
    """A quote and a backslash in the refused text are escaped in the message
    as `{:?}` escapes them."""
    assert_equal(
        _refused('ftp://a/"b\\c'),
        '--server: "ftp://a/\\"b\\\\c" must start with https:// (or http:// for a loopback host)',
    )


def test_a_text_that_is_no_url_is_refused_as_such() raises:
    """An empty text, a space, a bad scheme or path character, a host with a
    stray bracket, colon or percent, and a text with a path but no scheme are
    not URLs; the message starts as the Rust one does."""
    var texts: List[String] = [
        "",
        "not a url",
        "https://exa mple.com",
        "https://example.com/a b",
        "https://example.com/<",
        "https://[::1",
        "https://::1]",
        "https://a:b:c",
        "https://exa%mple.com",
        "https://user@",
        "https://",
        "example.com/path",
        "https://a[b]c[d]",
    ]
    for i in range(len(texts)):
        var said = _refused(texts[i])
        assert_true(
            said.startswith('--server: "' + texts[i] + '" is not a URL: '), said
        )


def test_a_fragment_is_dropped_and_a_port_that_is_no_number_is_the_schemes() raises:
    """A fragment after the authority is ignored, as the `http` crate ignores
    it; a port that is empty, not a number or beyond 65535 leaves the scheme's
    port."""
    var fragment = ServerUrl.parse("https://example.com#frag")
    assert_equal(fragment.base, "https://example.com")
    assert_equal(ServerUrl.parse("https://example.com/#frag").base, "https://example.com")
    assert_equal(ServerUrl.parse("HTTPS://example.com").base, "https://example.com")
    assert_equal(ServerUrl.parse("http://localhost:").port, 80)
    assert_equal(ServerUrl.parse("http://localhost:x1").port, 80)
    assert_equal(ServerUrl.parse("http://localhost:65536").port, 80)
    assert_equal(ServerUrl.parse("http://localhost:65535").port, 65535)


def test_the_host_and_port_are_the_named_or_the_schemes() raises:
    """The host and port a server's addresses are looked up by: the port
    named, or the scheme's own, and an IPv6 literal without its brackets."""
    var texts: List[String] = [
        "https://js.example.test",
        "https://js.example.test:7301",
        "http://localhost",
        "http://[::1]:9",
        "https://user.example",
    ]
    var hosts: List[String] = ["js.example.test", "js.example.test", "localhost", "::1", "user.example"]
    var ports: List[Int] = [443, 7301, 80, 9, 443]
    for i in range(len(texts)):
        var url = ServerUrl.parse(texts[i])
        assert_equal(url.host, hosts[i], texts[i])
        assert_equal(url.port, ports[i], texts[i])


def test_every_spelling_of_the_loopback_is_accepted_for_http() raises:
    """`localhost` in any case, the whole of 127.0.0.0/8, and the IPv6
    loopback however it is written are the machine itself; a neighbour of
    those is not."""
    var yes: List[String] = [
        "http://LOCALHOST",
        "http://127.255.255.255",
        "http://[::1]",
        "http://[0:0:0:0:0:0:0:1]",
        "http://[0::1]",
        "http://[::0:1]",
        "http://[::0.0.0.1]",
    ]
    for i in range(len(yes)):
        assert_equal(_refused(yes[i]), "accepted", yes[i])
    var no: List[String] = [
        "http://128.0.0.1",
        "http://126.255.255.255",
        "http://[::]",
        "http://[::2]",
        "http://[1::1]",
        "http://[0:0:0:0:0:0:0:0:1]",
        "http://[::1::1]",
        "http://[::g]",
        "http://[::12345]",
        "http://[::1.2.3]",
        "http://[1:2:3:4:5:6:7]",
        "http://[::ffff:127.0.0.1]",
        "http://1.2.3",
        "http://1.2.3.4.5",
        "http://1.2.3.x",
    ]
    for i in range(len(no)):
        assert_true(_refused(no[i]).find("plain http to a host off the loopback").or_else(-1) >= 0, no[i])


def main() raises:
    test_https_anywhere_and_http_to_loopback_are_accepted()
    test_every_other_address_is_refused_with_its_reason()
    test_the_text_is_quoted_as_rust_quotes_it()
    test_a_text_that_is_no_url_is_refused_as_such()
    test_a_fragment_is_dropped_and_a_port_that_is_no_number_is_the_schemes()
    test_the_host_and_port_are_the_named_or_the_schemes()
    test_every_spelling_of_the_loopback_is_accepted_for_http()
    print("test_server_url: PASS")
