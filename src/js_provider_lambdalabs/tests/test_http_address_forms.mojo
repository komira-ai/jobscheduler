# =============================================================================
# test_http_address_forms.mojo: which addresses plain http is allowed to reach.
#
# Plain http is accepted for an address that is `127.0.0.0/8` or `::1`, read as
# Rust reads a socket address or an address: a port of one to five digits up to
# 65535, an IPv4 address of four numbers with no leading zero, an IPv6 address
# of up to eight groups with at most one `::` and an optional IPv4 tail.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_lambdalabs import SetupError, parse_base


def _accepted(url: String) -> Bool:
    try:
        _ = parse_base(url)
    except:
        return False
    return True


def _refused_as_not_loopback(url: String) -> Bool:
    try:
        _ = parse_base(url)
    except e:
        return e.kind == SetupError.PLAIN_HTTP_NOT_LOOPBACK
    return False


def test_every_spelling_of_the_ipv6_loopback_is_accepted() raises:
    """`::1` in its short, its full, its zero-padded and its IPv4-tail forms,
    bare or in brackets with a port, is loopback."""
    var urls: List[String] = [
        "http://[::1]:80",
        "http://[0:0:0:0:0:0:0:1]:65535",
        "http://[::0:1]:5",
        "http://[0::1]:5",
        "http://[::0.0.0.1]:5",
        "http://[0:0:0:0:0:0:0.0.0.1]:5",
        "http://::1",
        "http://0:0:0:0:0:0:0:1",
    ]
    for url in urls:
        assert_true(_accepted(url), url)


def test_other_ipv6_addresses_and_malformed_ones_are_not_loopback() raises:
    """An IPv6 address that is not `::1`, one with too many or too few groups,
    two `::`, a group that is not hex or is too long, a bad IPv4 tail, a
    bracket that is not closed and a bad port are refused as not loopback."""
    var urls: List[String] = [
        "http://[::2]:80",
        "http://[::aB]:80",
        "http://[::ffff:127.0.0.1]:80",
        "http://[::127.0.0.1]:80",
        "http://[1:2:3:4:5:6:7]:80",
        "http://[1:2:3:4:5:6:7:8:9]:80",
        "http://[::1:2:3:4:5:6:7:8]:80",
        "http://[1::2::3]:80",
        "http://[::g]:80",
        "http://[::12345]:80",
        "http://[::1.2.3]:80",
        "http://[::1]",
        "http://[::1",
        "http://[::1]x80",
        "http://[::1]:",
        "http://[::1]:123456",
        "http://[::1]:8a",
        "http://::1:80",
        "http://::",
    ]
    for url in urls:
        assert_true(_refused_as_not_loopback(url), url)


def test_ipv4_addresses_that_are_not_four_plain_numbers_are_not_loopback() raises:
    """A port that is empty, too long or not digits, a number above 255, one
    with a leading zero or four digits, a text that is not a number and an
    address of three numbers are refused as not loopback; `127.255.255.255`
    is loopback."""
    var urls: List[String] = [
        "http://127.0.0.1:",
        "http://127.0.0.1:123456",
        "http://127.0.0.1:1x",
        "http://127.0.0.256",
        "http://127.0.0.01",
        "http://127.0.0.1111",
        "http://127.0.0.x",
        "http://127.0.0",
        "http://128.0.0.1",
    ]
    for url in urls:
        assert_true(_refused_as_not_loopback(url), url)
    assert_true(_accepted("http://127.255.255.255:1"))
    assert_true(_accepted("http://127.0.0.0:65535"))
    assert_equal(parse_base("http://127.0.0.1:0").base, "http://127.0.0.1:0")


def main() raises:
    test_every_spelling_of_the_ipv6_loopback_is_accepted()
    test_other_ipv6_addresses_and_malformed_ones_are_not_loopback()
    test_ipv4_addresses_that_are_not_four_plain_numbers_are_not_loopback()
    print("test_http_address_forms: PASS")
