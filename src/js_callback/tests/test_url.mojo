# =============================================================================
# test_url.mojo: the form of a callback URL, as the submit checks it
# (section 5.2 of docs/design/job-retry-and-completion-callback.md).
#
# The port of the five inline tests of crates/js-callback/src/url.rs, every
# case kept:
#   * `a_literal_host_gives_its_address_and_a_name_none`
#   * `each_accepted_form_gives_its_host_and_port`
#   * `each_refused_form_names_its_fault`
#   * `each_fault_has_its_word_and_text`
#   * `a_urls_debug_shows_its_host_alone` (the text form of `CallbackUrl`, the
#     port of Rust's `Debug`, is its `write_to`)
# One case is added to those of Rust: the bound is a number of bytes and is
# checked first (`test_the_length_is_counted_in_bytes_and_checked_first`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import Address, CallbackUrl, MAX_URL_LEN, UrlError, check_url


def _ip(text: String) raises -> Address:
    var found = Address.parse(text)
    if not found:
        raise Error("not an address: " + text)
    return found.value()


def _checked(url: String) raises -> CallbackUrl:
    try:
        return check_url(url)
    except e:
        raise Error("refused " + url + ": " + String(e))


def _refused(url: String, fault: UrlError) raises:
    try:
        _ = check_url(url)
    except e:
        assert_true(e == fault, "wrong fault for " + url + ": " + String(e))
        return
    raise Error("accepted: " + url)


def test_the_longest_url_is_2048_bytes() raises:
    """Asserts `MAX_URL_LEN` is 2048. Catches a bound changed from the one the
    job API names."""
    assert_equal(MAX_URL_LEN, 2048)


def test_a_literal_host_gives_its_address_and_a_name_none() raises:
    """Asserts the literal address of each URL whose host is one, read as the
    sender reads it: a dotted IPv4 address, the numeric forms `2130706433` and
    `0x7f.1`, and an IPv6 address in its brackets; and none for a name, even one
    that starts with digits. Catches a numeric host taken for a name (so a
    submit would let a loopback address through until a try), and brackets left
    on an IPv6 host."""
    var with_address: List[Tuple[String, String]] = [
        ("https://203.0.113.9/x", "203.0.113.9"),
        ("https://2130706433/x", "127.0.0.1"),
        ("https://0x7f.1:8443", "127.0.0.1"),
        ("https://[fd00:ec2::254]/x", "fd00:ec2::254"),
    ]
    for ref row in with_address:
        var url = _checked(row[0])
        var literal = url.literal()
        assert_true(Bool(literal), row[0])
        assert_true(literal.value() == _ip(row[1]), row[0])
    var names: List[String] = ["https://hooks.example/x", "https://1hooks.example"]
    for ref text in names:
        assert_false(Bool(_checked(text).literal()), text)


def _expect_form(text: String, host: String, port: Int) raises:
    var url = _checked(text)
    assert_equal(url.as_str(), text)
    assert_equal(url.host(), host)
    assert_equal(Int(url.port()), port)


def test_each_accepted_form_gives_its_host_and_port() raises:
    """Asserts the host and port taken from each accepted form: a name with and
    without a path, query and port, the scheme in capitals, an IPv4 literal, an
    IPv6 literal with and without a port, the port at both ends of its range,
    and a URL of exactly the longest length; the URL is kept as given. Catches a
    host cut at the wrong place, a default port other than 443, a bound off by
    one, and a URL changed on the way in."""
    var longest = "https://h.example/" + String("p") * (MAX_URL_LEN - 18)
    assert_equal(longest.byte_length(), MAX_URL_LEN)
    _expect_form("https://hooks.example", "hooks.example", 443)
    _expect_form("https://hooks.example/js-done/ref-7", "hooks.example", 443)
    _expect_form("https://hooks.example?ref=7", "hooks.example", 443)
    _expect_form("https://hooks.example:8443/x?y=z", "hooks.example", 8443)
    _expect_form("HTTPS://Hooks.Example/x", "Hooks.Example", 443)
    _expect_form("https://203.0.113.9:1/x", "203.0.113.9", 1)
    _expect_form("https://[2001:db8::1]/x", "[2001:db8::1]", 443)
    _expect_form("https://[2001:db8::1]:65535", "[2001:db8::1]", 65535)
    _expect_form(longest, "h.example", 443)


def test_each_refused_form_names_its_fault() raises:
    """Asserts the fault named for each refused form, and that the first fault
    in the order of the checks is the one named: one byte too long, a space, a
    control byte, a byte above ASCII, plain http, no scheme, another scheme, a
    fragment (also an empty one), userinfo (also with a password), no host, an
    empty IPv6 literal, an unclosed one, text after a literal that is not a
    port, an empty port, a port of 0, of 65536, of six digits, with a sign and
    with a letter. Catches each form let through, and a fault named for
    another."""
    var too_long = "https://h.example/" + String("p") * (MAX_URL_LEN - 17)
    _refused(too_long, UrlError.TooLong)
    _refused("https://h.example/a b", UrlError.NotPrintableAscii)
    _refused("https://h.example/\n", UrlError.NotPrintableAscii)
    _refused("https://h.example/café", UrlError.NotPrintableAscii)
    _refused("http://h.example/", UrlError.NotHttps)
    _refused("h.example/", UrlError.NotHttps)
    _refused("", UrlError.NotHttps)
    _refused("ftp://h.example/", UrlError.NotHttps)
    _refused("https:/h.example/", UrlError.NotHttps)
    _refused("https://h.example/#top", UrlError.Fragment)
    _refused("https://h.example#", UrlError.Fragment)
    _refused("https://user@h.example/", UrlError.Userinfo)
    _refused("https://user:pw@h.example/", UrlError.Userinfo)
    _refused("https:///path", UrlError.NoHost)
    _refused("https://", UrlError.NoHost)
    _refused("https://:443/", UrlError.NoHost)
    _refused("https://[]/", UrlError.NoHost)
    _refused("https://[2001:db8::1/", UrlError.NoHost)
    _refused("https://[2001:db8::1]x/", UrlError.BadPort)
    _refused("https://h.example:/", UrlError.BadPort)
    _refused("https://h.example:0/", UrlError.BadPort)
    _refused("https://h.example:65536/", UrlError.BadPort)
    _refused("https://h.example:000443/", UrlError.BadPort)
    _refused("https://h.example:+443/", UrlError.BadPort)
    _refused("https://h.example:44a/", UrlError.BadPort)
    _refused("https://h.example:1:2/", UrlError.BadPort)
    # Two faults: the earlier check names its own.
    _refused("http://user@h.example/#f", UrlError.NotHttps)
    _refused("https://user@h.example/#f", UrlError.Fragment)


def test_the_length_is_counted_in_bytes_and_checked_first() raises:
    """Asserts that a URL of 2048 bytes made of a path with one two-byte
    character is refused as `NotPrintableAscii` (not accepted as 2047
    characters), and that one past the bound with a space is `TooLong` (the
    length is checked first). Catches a length counted in characters and the
    checks run in another order."""
    var two_bytes = "https://h.example/" + String("p") * (MAX_URL_LEN - 20) + "é"
    assert_equal(two_bytes.byte_length(), MAX_URL_LEN)
    _refused(two_bytes, UrlError.NotPrintableAscii)
    var long_and_spaced = "https://h.example/ " + String("p") * MAX_URL_LEN
    _refused(long_and_spaced, UrlError.TooLong)


def test_each_fault_has_its_word_and_text() raises:
    """Asserts each fault's word and its whole text, none of which holds any of
    a URL. Catches a refusal word other than the one the job API names, and a
    message that would repeat what the submitter sent."""
    assert_equal(UrlError.TooLong.code(), "too-long")
    assert_equal(String(UrlError.TooLong), "a callback URL is at most 2048 bytes")
    assert_equal(UrlError.NotPrintableAscii.code(), "not-printable-ascii")
    assert_equal(
        String(UrlError.NotPrintableAscii),
        "a callback URL holds only printable ASCII and no space",
    )
    assert_equal(UrlError.NotHttps.code(), "not-https")
    assert_equal(String(UrlError.NotHttps), "a callback URL is https")
    assert_equal(UrlError.Fragment.code(), "fragment")
    assert_equal(String(UrlError.Fragment), "a callback URL has no fragment")
    assert_equal(UrlError.Userinfo.code(), "userinfo")
    assert_equal(String(UrlError.Userinfo), "a callback URL has no userinfo")
    assert_equal(UrlError.NoHost.code(), "no-host")
    assert_equal(String(UrlError.NoHost), "a callback URL names a host")
    assert_equal(UrlError.BadPort.code(), "bad-port")
    assert_equal(String(UrlError.BadPort), "a callback URL's port is 1 to 65535")
    assert_false(UrlError.TooLong == UrlError.NotHttps)
    assert_true(UrlError.Fragment == UrlError.Fragment)


def test_a_urls_text_form_shows_its_host_alone() raises:
    """Asserts the whole text form of a URL with a path, a query and a port: its
    host alone. Catches a derived text form, which would print the receiver's
    reference in the path or query into a log line."""
    var url = _checked("https://hooks.example:8443/js-done/ref-7?token=t")
    assert_equal(String(url), 'CallbackUrl { host: "hooks.example", .. }')
    assert_true(url.copy() == url)
    var other = _checked("https://hooks.example:8443/js-done/ref-8?token=t")
    assert_false(other == url)


def main() raises:
    test_the_longest_url_is_2048_bytes()
    test_a_literal_host_gives_its_address_and_a_name_none()
    test_each_accepted_form_gives_its_host_and_port()
    test_each_refused_form_names_its_fault()
    test_the_length_is_counted_in_bytes_and_checked_first()
    test_each_fault_has_its_word_and_text()
    test_a_urls_text_form_shows_its_host_alone()
    print("test_url: PASS")
