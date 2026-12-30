# =============================================================================
# test_url.mojo: the form of a callback URL (js_callback.url).
#
# The ported tests of crates/js-callback/src/url.rs: `a_literal_host_gives_its_
# address_and_a_name_none`, `each_accepted_form_gives_its_host_and_port`,
# `each_refused_form_names_its_fault`, `each_fault_has_its_word_and_text` and
# `a_urls_debug_shows_its_host_alone`. Two cases are added to those of Rust: the bound
# is 2048 (`test_the_longest_url_is_2048_bytes`) and is a number of bytes checked
# first (`test_the_length_is_counted_in_bytes_and_checked_first`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import CallbackUrl, IpAddr, MAX_URL_LEN, UrlError, check_url


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _ip(text: String) raises -> IpAddr:
    var parsed = IpAddr.parse(text)
    assert_true(Bool(parsed), text)
    return parsed.value().copy()


def _url(text: String) raises -> CallbackUrl:
    try:
        return check_url(text)
    except e:
        raise Error(String(text, " refused: ", e))


def _add_form(
    mut texts: List[String],
    mut hosts: List[String],
    mut ports: List[Int],
    text: String,
    host: String,
    port: Int,
):
    texts.append(text)
    hosts.append(host)
    ports.append(port)


def _add_fault(
    mut texts: List[String], mut faults: List[UrlError], text: String, fault: UrlError
):
    texts.append(text)
    faults.append(fault)


def _fault(text: String) -> Optional[UrlError]:
    try:
        _ = check_url(text)
    except e:
        return Optional[UrlError](e)
    return Optional[UrlError]()


def test_the_longest_url_is_2048_bytes() raises:
    """Asserts `MAX_URL_LEN` is 2048, the bound the job API names."""
    assert_equal(MAX_URL_LEN, 2048)


def test_a_literal_host_gives_its_address_and_a_name_none() raises:
    """Asserts the literal address of each URL whose host is one, read as the
    sender reads it, and none for a name, even one that starts with digits."""
    var texts = List[String]()
    var addresses = List[String]()
    texts.append("https://203.0.113.9/x")
    addresses.append("203.0.113.9")
    texts.append("https://2130706433/x")
    addresses.append("127.0.0.1")
    texts.append("https://0x7f.1:8443")
    addresses.append("127.0.0.1")
    texts.append("https://[fd00:ec2::254]/x")
    addresses.append("fd00:ec2::254")
    texts.append("https://hooks.example/x")
    addresses.append("")
    texts.append("https://1hooks.example")
    addresses.append("")
    for i in range(len(texts)):
        var url = _url(texts[i])
        var got = url.literal()
        if addresses[i] == "":
            assert_false(Bool(got), texts[i])
        else:
            assert_true(Bool(got), texts[i])
            assert_equal(got.value(), _ip(addresses[i]), msg=texts[i])


def test_each_accepted_form_gives_its_host_and_port() raises:
    """Asserts the host and port taken from each accepted form, and that the
    URL is kept as given, with one of exactly the longest length."""
    var longest = "https://h.example/" + _rep("p", MAX_URL_LEN - 18)
    assert_equal(longest.byte_length(), MAX_URL_LEN)
    var texts = List[String]()
    var hosts = List[String]()
    var ports = List[Int]()

    _add_form(texts, hosts, ports, "https://hooks.example", "hooks.example", 443)
    _add_form(texts, hosts, ports, "https://hooks.example/js-done/ref-7", "hooks.example", 443)
    _add_form(texts, hosts, ports, "https://hooks.example?ref=7", "hooks.example", 443)
    _add_form(texts, hosts, ports, "https://hooks.example:8443/x?y=z", "hooks.example", 8443)
    _add_form(texts, hosts, ports, "HTTPS://Hooks.Example/x", "Hooks.Example", 443)
    _add_form(texts, hosts, ports, "https://203.0.113.9:1/x", "203.0.113.9", 1)
    _add_form(texts, hosts, ports, "https://[2001:db8::1]/x", "[2001:db8::1]", 443)
    _add_form(texts, hosts, ports, "https://[2001:db8::1]:65535", "[2001:db8::1]", 65535)
    _add_form(texts, hosts, ports, "https://h.example:00443/x", "h.example", 443)
    _add_form(texts, hosts, ports, longest, "h.example", 443)
    for i in range(len(texts)):
        var url = _url(texts[i])
        assert_equal(url.as_str(), texts[i])
        assert_equal(url.host(), hosts[i], msg=texts[i])
        assert_equal(url.port(), ports[i], msg=texts[i])


def test_each_refused_form_names_its_fault() raises:
    """Asserts the fault named for each refused form, and that the first fault
    in the order of the checks is the one named."""
    var too_long = "https://h.example/" + _rep("p", MAX_URL_LEN - 17)
    assert_equal(too_long.byte_length(), MAX_URL_LEN + 1)
    var texts = List[String]()
    var faults = List[UrlError]()

    _add_fault(texts, faults, too_long, UrlError.too_long())
    _add_fault(texts, faults, "https://h.example/a b", UrlError.not_printable_ascii())
    _add_fault(texts, faults, "https://h.example/\n", UrlError.not_printable_ascii())
    _add_fault(texts, faults, "https://h.example/caf" + chr(233), UrlError.not_printable_ascii())
    _add_fault(texts, faults, "http://h.example/", UrlError.not_https())
    _add_fault(texts, faults, "h.example/", UrlError.not_https())
    _add_fault(texts, faults, "", UrlError.not_https())
    _add_fault(texts, faults, "ftp://h.example/", UrlError.not_https())
    _add_fault(texts, faults, "https:/h.example/", UrlError.not_https())
    _add_fault(texts, faults, "https://h.example/#top", UrlError.fragment())
    _add_fault(texts, faults, "https://h.example#", UrlError.fragment())
    _add_fault(texts, faults, "https://user@h.example/", UrlError.userinfo())
    _add_fault(texts, faults, "https://user:pw@h.example/", UrlError.userinfo())
    _add_fault(texts, faults, "https:///path", UrlError.no_host())
    _add_fault(texts, faults, "https://", UrlError.no_host())
    _add_fault(texts, faults, "https://:443/", UrlError.no_host())
    _add_fault(texts, faults, "https://[]/", UrlError.no_host())
    _add_fault(texts, faults, "https://[2001:db8::1/", UrlError.no_host())
    _add_fault(texts, faults, "https://[2001:db8::1]x/", UrlError.bad_port())
    _add_fault(texts, faults, "https://h.example:/", UrlError.bad_port())
    _add_fault(texts, faults, "https://h.example:0/", UrlError.bad_port())
    _add_fault(texts, faults, "https://h.example:65536/", UrlError.bad_port())
    _add_fault(texts, faults, "https://h.example:000443/", UrlError.bad_port())
    _add_fault(texts, faults, "https://h.example:+443/", UrlError.bad_port())
    _add_fault(texts, faults, "https://h.example:44a/", UrlError.bad_port())
    _add_fault(texts, faults, "https://h.example:1:2/", UrlError.bad_port())
    # Two faults: the earlier check names its own.
    _add_fault(texts, faults, "http://user@h.example/#f", UrlError.not_https())
    _add_fault(texts, faults, "https://user@h.example/#f", UrlError.fragment())
    for i in range(len(texts)):
        var got = _fault(texts[i])
        assert_true(Bool(got), texts[i])
        assert_equal(got.value(), faults[i], msg=texts[i])


def test_the_length_is_counted_in_bytes_and_checked_first() raises:
    """Asserts that a URL of 2048 bytes made of a path with one two-byte
    character is refused as `not_printable_ascii` (not accepted as 2047
    characters), and that one past the bound with a space is `too_long` (the
    length is checked first)."""
    var two_bytes = "https://h.example/" + _rep("p", MAX_URL_LEN - 20) + "é"
    assert_equal(two_bytes.byte_length(), MAX_URL_LEN)
    var got = _fault(two_bytes)
    assert_true(Bool(got))
    assert_equal(got.value(), UrlError.not_printable_ascii())
    var long_and_spaced = "https://h.example/ " + _rep("p", MAX_URL_LEN)
    var long_got = _fault(long_and_spaced)
    assert_true(Bool(long_got))
    assert_equal(long_got.value(), UrlError.too_long())


def test_each_fault_has_its_word_and_text() raises:
    """Asserts each fault's word and its whole text, none of which holds any
    of a URL."""
    assert_equal(UrlError.too_long().code(), "too-long")
    assert_equal(String(UrlError.too_long()), "a callback URL is at most 2048 bytes")
    assert_equal(UrlError.not_printable_ascii().code(), "not-printable-ascii")
    assert_equal(
        String(UrlError.not_printable_ascii()),
        "a callback URL holds only printable ASCII and no space",
    )
    assert_equal(UrlError.not_https().code(), "not-https")
    assert_equal(String(UrlError.not_https()), "a callback URL is https")
    assert_equal(UrlError.fragment().code(), "fragment")
    assert_equal(String(UrlError.fragment()), "a callback URL has no fragment")
    assert_equal(UrlError.userinfo().code(), "userinfo")
    assert_equal(String(UrlError.userinfo()), "a callback URL has no userinfo")
    assert_equal(UrlError.no_host().code(), "no-host")
    assert_equal(String(UrlError.no_host()), "a callback URL names a host")
    assert_equal(UrlError.bad_port().code(), "bad-port")
    assert_equal(String(UrlError.bad_port()), "a callback URL's port is 1 to 65535")
    assert_true(UrlError.bad_port() != UrlError.no_host())
    assert_false(UrlError.too_long() == UrlError.not_https())
    assert_true(UrlError.fragment() == UrlError.fragment())


def test_a_urls_debug_shows_its_host_alone() raises:
    """Asserts the whole written text of a URL with a path, a query and a
    port: its host alone, so the receiver's reference never reaches a log
    line. And that a copy equals it and another URL does not."""
    var url = _url("https://hooks.example:8443/js-done/ref-7?token=t")
    assert_equal(String(url), 'CallbackUrl { host: "hooks.example", .. }')
    var copy = url.copy()
    assert_true(copy == url)
    assert_false(copy != url)
    assert_true(url != _url("https://hooks.example:8443/js-done/ref-8?token=t"))


def main() raises:
    test_the_longest_url_is_2048_bytes()
    test_a_literal_host_gives_its_address_and_a_name_none()
    test_each_accepted_form_gives_its_host_and_port()
    test_each_refused_form_names_its_fault()
    test_the_length_is_counted_in_bytes_and_checked_first()
    test_each_fault_has_its_word_and_text()
    test_a_urls_debug_shows_its_host_alone()
    print("test_url: PASS")
