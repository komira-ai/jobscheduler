# =============================================================================
# test_url_rule.mojo: which URLs the webhook and the watcher may dial.
#
# The port of the inline test of crates/js-alert/src/http.rs
# (`the_url_rule_refuses_what_could_leak_and_accepts_the_rest`), every
# assertion kept, with the loopback test of the rule covered one literal at a
# time (IPv4 and IPv6 forms, the names that are not literals). The second
# inline test (`an_agent_builds_for_http_and_https`) is `test_transport.mojo`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import Plain, UrlError, check, is_loopback_authority


def _refused(url: String, plain: Plain, why: UrlError) raises:
    try:
        _ = check(url, plain)
    except e:
        assert_true(e == why, "wrong refusal of " + url + ": " + String(e))
        return
    raise Error("accepted: " + url)


def test_the_url_rule_refuses_what_could_leak_and_accepts_the_rest() raises:
    """Each rule of the URL check, and a refusal never repeats the URL: a webhook
    cannot send a bearer token over plain http to a remote host, and a URL with a
    user or a fragment does not sneak past."""
    var strict = Plain.LoopbackOnly
    assert_true(check("https://hooks.example.org/x/SECRET?a=1", strict))
    assert_false(check("http://127.0.0.1:8080/path", strict))
    assert_false(check("http://[::1]:8080", strict))
    assert_false(check("http://127.0.0.1", strict))
    _refused("ftp://127.0.0.1", strict, UrlError.Scheme)
    _refused("https://", strict, UrlError.Shape)
    _refused("https:///path", strict, UrlError.Shape)
    _refused("https://u@host/", strict, UrlError.Shape)
    _refused("https://host/a b", strict, UrlError.Shape)
    _refused("https://host/a#frag", strict, UrlError.Shape)
    _refused("https://host/a\nb", strict, UrlError.Shape)
    _refused("http://10.0.0.5:7300", strict, UrlError.PlainHttp)
    _refused("http://localhost:7300", strict, UrlError.PlainHttp)
    assert_false(check("http://10.0.0.5:7300", Plain.Any))
    var shown = String("")
    try:
        _ = check("http://SECRET-host", strict)
    except e:
        shown = String(e)
    assert_true(shown.byte_length() > 0)
    assert_false("SECRET" in shown, shown)


def test_a_refusal_reads_as_its_words() raises:
    """Each refusal's text is the Rust error's text."""
    assert_equal(String(UrlError.Scheme), "the URL must start with https:// or http://")
    assert_equal(
        String(UrlError.Shape),
        "the URL needs a host and no space, control character, user or fragment",
    )
    assert_equal(String(UrlError.PlainHttp), "plain http is accepted for a loopback address only")


def test_the_authority_ends_at_the_first_slash_or_question_mark() raises:
    """A query without a path still ends the authority; an `@` after the path is
    not a user."""
    var strict = Plain.LoopbackOnly
    assert_false(check("http://127.0.0.1?x=1", strict))
    assert_true(check("https://host/p@q", strict))
    _refused("https://u@host?x", strict, UrlError.Shape)
    _refused("http://?x", strict, UrlError.Shape)
    _refused("http://[::1]", strict, UrlError.PlainHttp)


def test_a_control_character_or_space_anywhere_is_a_bad_shape() raises:
    """The odd characters are refused in the host, the path and the query alike."""
    var strict = Plain.LoopbackOnly
    _refused("https://ho st/", strict, UrlError.Shape)
    _refused("https://host/p?q=a b", strict, UrlError.Shape)
    _refused("https://host/\tp", strict, UrlError.Shape)
    _refused("https://host/p?q#", strict, UrlError.Shape)


def test_a_loopback_authority_is_an_address_literal_on_the_loopback_interface() raises:
    """The whole 127.0.0.0/8 block, `::1` bare, `[::1]` with a port, and not a name, not
    another address, not a port alone."""
    assert_true(is_loopback_authority("127.0.0.1"))
    assert_true(is_loopback_authority("127.0.0.1:7300"))
    assert_true(is_loopback_authority("127.255.255.254:1"))
    assert_true(is_loopback_authority("[::1]:8080"))
    assert_true(is_loopback_authority("::1"))
    assert_true(is_loopback_authority("0:0:0:0:0:0:0:1"))
    assert_false(is_loopback_authority("localhost"))
    assert_false(is_loopback_authority("localhost:7300"))
    assert_false(is_loopback_authority(""))
    assert_false(is_loopback_authority("10.0.0.5"))
    assert_false(is_loopback_authority("0.0.0.0"))
    assert_false(is_loopback_authority("128.0.0.1"))
    assert_false(is_loopback_authority("127.0.0"))
    assert_false(is_loopback_authority("127.0.0.1.1"))
    assert_false(is_loopback_authority("127.0.0.256"))
    assert_false(is_loopback_authority("127.0.0.1:"))
    assert_false(is_loopback_authority("127.0.0.1:99999"))
    # As the Rust rule reads it: a bracketed address needs its port.
    assert_false(is_loopback_authority("[::1]"))
    assert_false(is_loopback_authority("[::2]:80"))
    assert_false(is_loopback_authority("[::1"))
    assert_false(is_loopback_authority(":80"))


def test_a_bracketed_loopback_address_may_carry_a_scope_id() raises:
    """As Rust's `SocketAddr` reads it: `%` and decimal digits that fit a u32
    follow the address inside the brackets; nothing else after `%` is one."""
    var strict = Plain.LoopbackOnly
    assert_true(is_loopback_authority("[::1%1]:8080"))
    assert_true(is_loopback_authority("[::1%4294967295]:8080"))
    assert_false(check("http://[::1%1]:8080/x", strict))
    assert_false(is_loopback_authority("[::2%1]:8080"))
    assert_false(is_loopback_authority("[::1%]:8080"))
    assert_false(is_loopback_authority("[::1%eth0]:8080"))
    assert_false(is_loopback_authority("[::1%4294967296]:8080"))
    assert_false(is_loopback_authority("::1%1"))
    assert_false(is_loopback_authority("[::1%1]"))


def main() raises:
    test_the_url_rule_refuses_what_could_leak_and_accepts_the_rest()
    test_a_refusal_reads_as_its_words()
    test_the_authority_ends_at_the_first_slash_or_question_mark()
    test_a_control_character_or_space_anywhere_is_a_bad_shape()
    test_a_loopback_authority_is_an_address_literal_on_the_loopback_interface()
    test_a_bracketed_loopback_address_may_carry_a_scope_id()
    print("test_url_rule: PASS")
