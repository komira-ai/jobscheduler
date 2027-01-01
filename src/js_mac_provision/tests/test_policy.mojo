# =============================================================================
# test_policy.mojo: the uid range, the endpoint and the anchor name, each checked when made.
#
# Ports the tests of crates/js-mac-provision/src/policy.rs, in its order:
# a_range_of_one_is_a_single_uid, a_range_runs_count_uids_from_start,
# pf_user_lists_each_uid_of_a_range_and_never_uses_a_colon,
# a_pool_is_bounded_so_the_rule_list_stays_small,
# a_range_refuses_nothing_and_the_system_uids_and_the_end_of_the_space,
# an_endpoint_is_an_ipv4_literal_and_a_port,
# an_endpoint_that_is_not_an_ipv4_literal_is_refused,
# an_endpoint_on_an_address_the_anchor_must_not_open_is_refused,
# an_endpoint_with_port_zero_is_refused, endpoints_order_by_address_then_port,
# an_anchor_name_is_components_joined_by_slashes,
# an_anchor_name_that_could_mean_more_than_one_anchor_is_refused and
# every_error_says_what_to_change.
#
# Tests with no Rust counterpart (the Rust tests compare `PolicyError` values
# and match on its text; the Mojo errors are values with a `kind`, so each
# message is held by exact equality here):
# every_policy_error_writes_its_whole_message,
# a_quoted_text_in_a_message_is_escaped_as_rust_escapes_it,
# the_octets_of_an_endpoint_are_decimal_without_a_leading_zero, and
# an_address_writes_its_four_octets.
#
# Differences from the Rust tests: Rust's `Ipv4Addr` is `Ipv4`; the error a
# Rust test unwraps is returned by `_refused_*` (a call that raises nothing
# returns an empty `Optional`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import (
    AnchorName,
    Endpoint,
    Ipv4,
    MAX_ANCHOR_LEN,
    MAX_COMPONENT_LEN,
    MAX_POOL_UIDS,
    MAX_UID,
    MIN_UID,
    PolicyError,
    UidRange,
)


def _range_refusal(start: UInt32, count: UInt32) -> Optional[PolicyError]:
    """Why the range of `count` uids from `start` is refused, or empty when it is not."""
    try:
        _ = UidRange.new(start, count)
    except e:
        return Optional[PolicyError](e^)
    return None


def _endpoint_refusal(text: String) -> Optional[PolicyError]:
    """Why `text` is not an endpoint, or empty when it is one."""
    try:
        _ = Endpoint.parse(text)
    except e:
        return Optional[PolicyError](e^)
    return None


def _anchor_refusal(name: String) -> Optional[PolicyError]:
    """Why `name` is not an anchor name, or empty when it is one."""
    try:
        _ = AnchorName.new(name)
    except e:
        return Optional[PolicyError](e^)
    return None


def test_a_range_of_one_is_a_single_uid() raises:
    """A range of one uid is that uid, written as a plain `user`."""
    var r = UidRange.new(600, 1)
    assert_equal(r.first(), 600)
    assert_equal(r.last(), 600)
    assert_equal(r.pf_user(), "600")
    assert_equal(String(r), "600-600")


def test_a_range_runs_count_uids_from_start() raises:
    """A range of 100 from 600 holds 600 to 699, both ends included."""
    var r = UidRange.new(600, 100)
    assert_equal(r.first(), 600)
    assert_equal(r.last(), 699)
    assert_true(r.pf_user().startswith("{ 600, 601, 602, "))
    assert_true(r.pf_user().endswith(", 698, 699 }"))
    assert_true(r.contains(600))
    assert_true(r.contains(699))
    assert_false(r.contains(599))
    assert_false(r.contains(700))


def test_pf_user_lists_each_uid_of_a_range_and_never_uses_a_colon() raises:
    """The `user` of a range lists every uid, and never the `a:b` form macOS pf refuses."""
    assert_equal(UidRange.new(4100, 1).pf_user(), "4100")
    assert_equal(UidRange.new(4100, 2).pf_user(), "{ 4100, 4101 }")
    assert_equal(
        UidRange.new(4100, 10).pf_user(),
        "{ 4100, 4101, 4102, 4103, 4104, 4105, 4106, 4107, 4108, 4109 }",
    )
    var counts: List[UInt32] = [1, 2, 10, 100]
    for i in range(len(counts)):
        var user = UidRange.new(4100, counts[i]).pf_user()
        assert_equal(user.find(":").or_else(-1), -1)
        var listed = 1
        for k in range(user.byte_length()):
            if user.as_bytes()[k] == 44:
                listed += 1
        assert_equal(listed, Int(counts[i]))


def test_a_pool_is_bounded_so_the_rule_list_stays_small() raises:
    """A pool holds at most 128 uids."""
    assert_equal(MAX_POOL_UIDS, 128)
    assert_false(Bool(_range_refusal(600, 128)))
    var refused = _range_refusal(600, 129)
    assert_true(Bool(refused))
    assert_true(refused.value() == PolicyError.too_many_uids(129))


def test_a_range_refuses_nothing_and_the_system_uids_and_the_end_of_the_space() raises:
    """The empty range, the system uids and a range that runs off the end of the uid space are refused, each by name."""
    assert_true(_range_refusal(600, 0).value() == PolicyError.empty_range())
    assert_true(_range_refusal(499, 10).value() == PolicyError.system_uids(499))
    assert_true(_range_refusal(0, 1000).value() == PolicyError.system_uids(0))
    assert_false(Bool(_range_refusal(500, 1)))
    assert_true(_range_refusal(MAX_UID, 2).value() == PolicyError.uid_overflow(MAX_UID, 2))
    assert_true(_range_refusal(600, 4294967295).value() == PolicyError.uid_overflow(600, 4294967295))
    assert_false(Bool(_range_refusal(MAX_UID, 1)))
    # The checks run in this order: an empty range before the system uids, the uids before the end of the space.
    assert_true(_range_refusal(0, 0).value() == PolicyError.empty_range())
    assert_true(_range_refusal(MAX_UID, 200).value() == PolicyError.uid_overflow(MAX_UID, 200))
    assert_equal(MIN_UID, 500)


def test_an_endpoint_is_an_ipv4_literal_and_a_port() raises:
    """`192.0.2.10:443` is the address 192.0.2.10 and the port 443, and writes as it was given."""
    var e = Endpoint.parse("192.0.2.10:443")
    assert_true(e.addr() == Ipv4.new(192, 0, 2, 10))
    assert_equal(e.port(), 443)
    assert_equal(String(e), "192.0.2.10:443")


def test_an_endpoint_that_is_not_an_ipv4_literal_is_refused() raises:
    """A name, a missing port, an IPv6 literal, a port past 65535 and a leading space are not endpoints."""
    var texts: List[String] = [
        "",
        "example.com:443",
        "192.0.2.10",
        "[2001:db8::1]:443",
        "2001:db8::1",
        "192.0.2.10:99999",
        " 192.0.2.10:443",
    ]
    for i in range(len(texts)):
        var refused = _endpoint_refusal(texts[i])
        assert_true(Bool(refused), texts[i])
        assert_true(refused.value() == PolicyError.not_ipv4_endpoint(texts[i]), texts[i])


def test_an_endpoint_on_an_address_the_anchor_must_not_open_is_refused() raises:
    """The unspecified, loopback, link-local, multicast and broadcast addresses are refused, each naming why; the
    neighbours of the link-local range are ordinary addresses."""
    var texts: List[String] = [
        "0.0.0.0:443",
        "127.0.0.1:443",
        "169.254.169.254:80",
        "169.254.0.1:80",
        "169.254.255.255:80",
        "224.0.0.251:5353",
        "255.255.255.255:443",
    ]
    var whys: List[String] = ["unspecified", "loopback", "link-local", "link-local", "link-local", "multicast", "broadcast"]
    for i in range(len(texts)):
        var refused = _endpoint_refusal(texts[i])
        assert_true(Bool(refused), texts[i])
        assert_equal(refused.value().kind, PolicyError.UNREACHABLE)
        assert_true(String(refused.value()).find(whys[i]).or_else(-1) >= 0, texts[i] + ": " + String(refused.value()))
    # The neighbours of 169.254.0.0/16 are ordinary addresses.
    assert_false(Bool(_endpoint_refusal("169.253.255.255:80")))
    assert_false(Bool(_endpoint_refusal("169.255.0.0:80")))
    # The edges of the multicast range.
    assert_false(Bool(_endpoint_refusal("223.255.255.255:80")))
    assert_true(Bool(_endpoint_refusal("239.255.255.255:80")))
    assert_false(Bool(_endpoint_refusal("240.0.0.1:80")))


def test_an_endpoint_with_port_zero_is_refused() raises:
    """Port 0 is refused, naming the address."""
    var refused = _endpoint_refusal("192.0.2.10:0")
    assert_true(refused.value() == PolicyError.zero_port(Ipv4.new(192, 0, 2, 10)))


def test_endpoints_order_by_address_then_port() raises:
    """Endpoints order by address first and port second."""
    var a = Endpoint.parse("198.51.100.1:443")
    var b = Endpoint.parse("192.0.2.10:8443")
    var c = Endpoint.parse("192.0.2.10:443")
    assert_true(c.less_than(b))
    assert_true(b.less_than(a))
    assert_true(c.less_than(a))
    assert_false(a.less_than(b))
    assert_false(a.less_than(a))
    assert_true(c == Endpoint.parse("192.0.2.10:443"))
    assert_true(c != b)


def test_an_anchor_name_is_components_joined_by_slashes() raises:
    """Names of components of letters, digits, `.`, `_` and `-` joined by `/` are anchor names, and write as given."""
    var names: List[String] = ["com.komira.js", "com.apple/com.komira.js.pool", "a/b_c-d/e.f"]
    for i in range(len(names)):
        var a = AnchorName.new(names[i])
        assert_equal(a.as_str(), names[i])
        assert_equal(String(a), names[i])


def test_an_anchor_name_that_could_mean_more_than_one_anchor_is_refused() raises:
    """Empty components, dot components, wildcards, spaces, quotes, newlines, non-ASCII and over-long names are
    refused; a component of exactly 63 bytes is not."""
    var long_component = String("a") * (MAX_COMPONENT_LEN + 1)
    var long_name = String()
    for i in range(MAX_ANCHOR_LEN):
        if i > 0:
            long_name += "/"
        long_name += "a"
    var names: List[String] = [
        "",
        "/",
        "/a",
        "a/",
        "a//b",
        ".",
        "..",
        "a/../b",
        "com.apple/*",
        "a b",
        'a"b',
        "a\nb",
        "café",
        long_component,
        long_name,
    ]
    for i in range(len(names)):
        var refused = _anchor_refusal(names[i])
        assert_true(Bool(refused), names[i])
        assert_true(refused.value() == PolicyError.bad_anchor(names[i]), names[i])
    assert_false(Bool(_anchor_refusal(String("a") * MAX_COMPONENT_LEN)))
    # A name of exactly 128 bytes is fine; one of 129 bytes is not.
    var edge = String("a/") * 63
    assert_equal((edge + "aa").byte_length(), MAX_ANCHOR_LEN)
    assert_false(Bool(_anchor_refusal(edge + "aa")))
    assert_true(Bool(_anchor_refusal(edge + "aaa")))


def test_every_error_says_what_to_change() raises:
    """The system-uid message names the bound, and the empty-range message says the range is empty."""
    var e = PolicyError.system_uids(10)
    assert_true(String(e).find("below 500").or_else(-1) >= 0)
    assert_true(String(PolicyError.empty_range()).find("empty").or_else(-1) >= 0)


def test_every_policy_error_writes_its_whole_message() raises:
    """Each refusal writes the message it carries, byte for byte."""
    assert_equal(
        String(PolicyError.too_many_uids(129)),
        "a uid range of 129 is over the 128 a pool may hold",
    )
    assert_equal(String(PolicyError.empty_range()), "the uid range is empty (a count of 0)")
    assert_equal(
        String(PolicyError.system_uids(499)),
        "uid 499 is below 500: those uids are system accounts and a pool never owns them",
    )
    assert_equal(
        String(PolicyError.uid_overflow(4294967293, 2)),
        "uid range of 2 from 4294967293 ends past 4294967293",
    )
    assert_equal(
        String(PolicyError.not_ipv4_endpoint("example.com:443")),
        'endpoint "example.com:443" is not an IPv4 address and a port, as 192.0.2.10:443',
    )
    assert_equal(String(PolicyError.zero_port(Ipv4.new(192, 0, 2, 10))), "endpoint 192.0.2.10 names port 0")
    assert_equal(
        String(_endpoint_refusal("169.254.169.254:80").value()),
        "endpoint address 169.254.169.254 is link-local (169.254.0.0/16), where the cloud metadata address is",
    )
    assert_equal(
        String(_endpoint_refusal("0.0.0.0:80").value()),
        "endpoint address 0.0.0.0 is the unspecified address",
    )
    assert_equal(
        String(_endpoint_refusal("127.0.0.1:80").value()),
        "endpoint address 127.0.0.1 is loopback, which the anchor handles on its own",
    )
    assert_equal(String(_endpoint_refusal("224.0.0.251:5353").value()), "endpoint address 224.0.0.251 is multicast")
    assert_equal(
        String(_endpoint_refusal("255.255.255.255:80").value()),
        "endpoint address 255.255.255.255 is the broadcast address",
    )
    assert_equal(
        String(PolicyError.bad_anchor("a/*")),
        'anchor name "a/*" is not one to 128 bytes of components [A-Za-z0-9._-] (at most 63 each) joined by \'/\'',
    )


def test_a_quoted_text_in_a_message_is_escaped_as_rust_escapes_it() raises:
    """A quote, a backslash, a newline, a tab and a control character in a refused text are written escaped, and
    other text as it is."""
    assert_equal(
        String(PolicyError.bad_anchor('a"b\\c\nd\te\rf' + chr(1) + "gé")),
        'anchor name "a\\"b\\\\c\\nd\\te\\rf\\u{1}gé" is not one to 128 bytes of components [A-Za-z0-9._-]'
        + " (at most 63 each) joined by '/'",
    )


def test_the_octets_of_an_endpoint_are_decimal_without_a_leading_zero() raises:
    """An octet over 255, with a leading zero, empty or with a sign is not an address; the port may carry leading
    zeros."""
    var texts: List[String] = [
        "256.0.2.10:443",
        "192.0.02.10:443",
        "192.0.2:443",
        "192.0.2.10.1:443",
        "192..2.10:443",
        "192.0.2.+1:443",
        "192.0.2.1000:443",
        "192.0.2.10:",
        "192.0.2.10:-1",
        "192.0.2.10:65536",
    ]
    for i in range(len(texts)):
        assert_true(Bool(_endpoint_refusal(texts[i])), texts[i])
    assert_false(Bool(_endpoint_refusal("192.0.2.10:65535")))
    assert_equal(Endpoint.parse("192.0.2.10:00443").port(), 443)
    assert_equal(String(Endpoint.parse("0.0.0.1:1")), "0.0.0.1:1")


def test_an_address_writes_its_four_octets() raises:
    """An address writes `a.b.c.d`, and keeps its octets in order."""
    var a = Ipv4.new(192, 0, 2, 10)
    assert_equal(String(a), "192.0.2.10")
    assert_equal(a.octet(0), 192)
    assert_equal(a.octet(3), 10)
    assert_equal(a.value, 3221225994)
    assert_true(a == Ipv4(3221225994))
    assert_true(a != Ipv4.new(192, 0, 2, 11))


def main() raises:
    test_a_range_of_one_is_a_single_uid()
    test_a_range_runs_count_uids_from_start()
    test_pf_user_lists_each_uid_of_a_range_and_never_uses_a_colon()
    test_a_pool_is_bounded_so_the_rule_list_stays_small()
    test_a_range_refuses_nothing_and_the_system_uids_and_the_end_of_the_space()
    test_an_endpoint_is_an_ipv4_literal_and_a_port()
    test_an_endpoint_that_is_not_an_ipv4_literal_is_refused()
    test_an_endpoint_on_an_address_the_anchor_must_not_open_is_refused()
    test_an_endpoint_with_port_zero_is_refused()
    test_endpoints_order_by_address_then_port()
    test_an_anchor_name_is_components_joined_by_slashes()
    test_an_anchor_name_that_could_mean_more_than_one_anchor_is_refused()
    test_every_error_says_what_to_change()
    test_every_policy_error_writes_its_whole_message()
    test_a_quoted_text_in_a_message_is_escaped_as_rust_escapes_it()
    test_the_octets_of_an_endpoint_are_decimal_without_a_leading_zero()
    test_an_address_writes_its_four_octets()
    print("test_policy: PASS")
