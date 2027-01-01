# =============================================================================
# test_address.mojo: `SocketAddr`, read and written as Rust's `SocketAddr`,
# and `is_private_address`.
#
# The ported case of `private_addresses_are_the_loopback_private_ranges_and_
# the_tailnet` (crates/js-lease-server/tests/server/pools_policy.rs), with the
# edge of each private range, and the rules of std's `SocketAddr::from_str`
# and `Display`: an IPv4 part of 0 to 255 with no leading zero, a port of 0 to
# 65535, an IPv6 address in brackets with at most one `::`, an IPv4 tail, a
# scope before the `]`, and the compressed lower case text IPv6 is written in.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.address import SocketAddr, is_private_address

comptime SYNTAX = "invalid socket address syntax"
comptime ACCEPTED = "accepted"


def _shown(text: String) raises -> String:
    """The text `text` is written as once read."""
    return String(SocketAddr.parse(text))


def _refusal(text: String) -> String:
    """The reason `SocketAddr.parse` refuses `text` with; `accepted` when it
    takes it."""
    try:
        _ = SocketAddr.parse(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _addr(text: String) raises -> SocketAddr:
    return SocketAddr.parse(text)


def _private(ip: String) raises -> Bool:
    """Whether the address `ip` (no port, no brackets) is private."""
    if ip.find(":").or_else(-1) >= 0:
        return is_private_address(SocketAddr.parse("[" + ip + "]:80"))
    return is_private_address(SocketAddr.parse(ip + ":80"))


# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------


def test_an_ipv4_address_and_a_port_are_read() raises:
    var a = _addr("1.2.3.4:80")
    assert_true(a.is_ipv4())
    assert_equal(a.port(), UInt16(80))
    assert_equal(a.ip_text(), "1.2.3.4")
    assert_equal(String(a), "1.2.3.4:80")
    assert_equal(_shown("127.0.0.1:7300"), "127.0.0.1:7300")
    assert_equal(_shown("0.0.0.0:0"), "0.0.0.0:0")
    assert_equal(_shown("255.255.255.255:65535"), "255.255.255.255:65535")
    assert_equal(_addr("0.0.0.0:0").port(), UInt16(0))
    assert_equal(_addr("1.2.3.4:65535").port(), UInt16(65535))


def test_a_port_may_have_leading_zeros_but_not_exceed_65535() raises:
    assert_equal(_shown("1.2.3.4:0080"), "1.2.3.4:80")
    assert_equal(_shown("1.2.3.4:000065535"), "1.2.3.4:65535")
    assert_equal(_shown("1.2.3.4:00000"), "1.2.3.4:0")
    assert_equal(_refusal("1.2.3.4:65536"), SYNTAX)
    assert_equal(_refusal("1.2.3.4:000065536"), SYNTAX)
    assert_equal(_refusal("1.2.3.4:99999999999999999999"), SYNTAX)


def test_an_ipv4_text_that_is_not_four_parts_of_0_to_255_is_refused() raises:
    var bad = List[String]()
    bad.append("1.2.3.4")
    bad.append("1.2.3.4:")
    bad.append("1.2.3:80")
    bad.append("1.2.3.4.5:80")
    bad.append("1.2.3.256:80")
    bad.append("256.2.3.4:80")
    bad.append("1.2.3.1000:80")
    bad.append("1..3.4:80")
    bad.append(".2.3.4:80")
    bad.append("1.2.3.:80")
    bad.append("0x1.2.3.4:80")
    bad.append("1.2.3.a:80")
    bad.append("a.b.c.d:80")
    bad.append("localhost:80")
    bad.append("")
    bad.append(":80")
    bad.append("80")
    for i in range(len(bad)):
        assert_equal(_refusal(bad[i]), SYNTAX)


def test_an_ipv4_part_with_a_leading_zero_is_refused_and_a_lone_zero_is_not() raises:
    assert_equal(_refusal("01.2.3.4:80"), SYNTAX)
    assert_equal(_refusal("1.02.3.4:80"), SYNTAX)
    assert_equal(_refusal("1.2.03.4:80"), SYNTAX)
    assert_equal(_refusal("1.2.3.04:80"), SYNTAX)
    assert_equal(_refusal("0001.2.3.4:80"), SYNTAX)
    assert_equal(_refusal("00.0.0.0:80"), SYNTAX)
    assert_equal(_refusal("0.0.0.0:80"), ACCEPTED)
    assert_equal(_refusal("10.0.0.10:80"), ACCEPTED)
    assert_equal(_refusal("100.100.100.100:80"), ACCEPTED)


def test_a_port_that_is_signed_spaced_or_not_digits_is_refused() raises:
    var bad = List[String]()
    bad.append("1.2.3.4:-1")
    bad.append("1.2.3.4:+1")
    bad.append(" 1.2.3.4:80")
    bad.append("1.2.3.4:80 ")
    bad.append("1.2.3.4: 80")
    bad.append("1.2.3.4 :80")
    bad.append("1.2.3.4:8a")
    bad.append("1.2.3.4:0x50")
    bad.append("1.2.3.4::80")
    bad.append("1.2.3.4:80:80")
    bad.append("1.2.3.4:80\n")
    bad.append("[::1]:80 ")
    bad.append(" [::1]:80")
    bad.append("[::1] :80")
    bad.append("[::1]: 80")
    for i in range(len(bad)):
        assert_equal(_refusal(bad[i]), SYNTAX)


def test_an_ipv6_address_is_read_in_brackets_and_written_compressed() raises:
    var a = _addr("[::1]:80")
    assert_false(a.is_ipv4())
    assert_equal(a.port(), UInt16(80))
    assert_equal(a.ip_text(), "::1")
    assert_equal(_shown("[::1]:80"), "[::1]:80")
    assert_equal(_shown("[::]:0"), "[::]:0")
    assert_equal(_shown("[2001:db8::1]:443"), "[2001:db8::1]:443")
    assert_equal(_shown("[1:2:3:4:5:6:7:8]:9"), "[1:2:3:4:5:6:7:8]:9")
    assert_equal(_shown("[0:0:0:0:0:0:0:1]:9"), "[::1]:9")
    assert_equal(_shown("[0:0:0:0:0:0:0:0]:1"), "[::]:1")
    assert_equal(_shown("[1::]:1"), "[1::]:1")
    assert_equal(_shown("[0001:0002::]:1"), "[1:2::]:1")


def test_ipv6_hex_is_written_in_lower_case_without_leading_zeros() raises:
    assert_equal(_shown("[2001:DB8::ABCD]:443"), "[2001:db8::abcd]:443")
    assert_equal(_shown("[FFFF:ffff:0:0:0:0:0:0A]:1"), "[ffff:ffff::a]:1")
    assert_equal(_shown("[00ff::1]:1"), "[ff::1]:1")


def test_the_longest_run_of_zero_groups_is_compressed_and_the_first_of_equals() raises:
    assert_equal(_shown("[1:0:0:0:0:0:0:8]:1"), "[1::8]:1")
    assert_equal(_shown("[1:0:0:2:0:0:0:3]:1"), "[1:0:0:2::3]:1")
    assert_equal(_shown("[1:0:0:2:0:0:3:4]:1"), "[1::2:0:0:3:4]:1")
    assert_equal(_shown("[0:0:1:0:0:0:0:2]:1"), "[0:0:1::2]:1")
    assert_equal(_shown("[1:0:2:3:4:5:6:7]:1"), "[1:0:2:3:4:5:6:7]:1")
    assert_equal(_shown("[0:1:2:3:4:5:6:7]:1"), "[0:1:2:3:4:5:6:7]:1")
    assert_equal(_shown("[1:2:3:4:5:6:7:0]:1"), "[1:2:3:4:5:6:7:0]:1")
    assert_equal(_shown("[::1:2:3:4:5:6:7]:1"), "[0:1:2:3:4:5:6:7]:1")
    assert_equal(_shown("[1:2:3:4:5:6:7::]:1"), "[1:2:3:4:5:6:7:0]:1")
    assert_equal(_shown("[1:2:3:4:5:6::]:1"), "[1:2:3:4:5:6::]:1")
    assert_equal(_shown("[::2:3:4:5:6:7]:1"), "[::2:3:4:5:6:7]:1")
    assert_equal(_shown("[0:0:0:0:0:1:0:0]:1"), "[::1:0:0]:1")


def test_an_ipv4_tail_is_read_and_a_mapped_address_is_written_with_it() raises:
    assert_equal(_shown("[::ffff:1.2.3.4]:80"), "[::ffff:1.2.3.4]:80")
    assert_equal(_shown("[::ffff:102:304]:80"), "[::ffff:1.2.3.4]:80")
    assert_equal(_shown("[0:0:0:0:0:ffff:7f00:1]:80"), "[::ffff:127.0.0.1]:80")
    assert_equal(_shown("[::1.2.3.4]:80"), "[::102:304]:80")
    assert_equal(_shown("[1:2:3:4:5:6:1.2.3.4]:80"), "[1:2:3:4:5:6:102:304]:80")
    assert_equal(_shown("[64:ff9b::1.2.3.4]:80"), "[64:ff9b::102:304]:80")
    assert_equal(_shown("[1:2:3:4:5::1.2.3.4]:80"), "[1:2:3:4:5:0:102:304]:80")


def test_an_ipv6_text_that_is_not_eight_groups_is_refused() raises:
    var bad = List[String]()
    bad.append("[::1]")
    bad.append("[::1]:")
    bad.append("::1:80")
    bad.append("::1")
    bad.append("[::1:80")
    bad.append("::1]:80")
    bad.append("[1:2:3:4:5:6:7:8:9]:1")
    bad.append("[1:2:3:4:5:6:7]:1")
    bad.append("[1:2:3:4:5:6:7:8::]:1")
    bad.append("[1:2:3:4:5:6:7::8]:1")
    bad.append("[1::2::3]:1")
    bad.append("[:1]:80")
    bad.append("[1:]:80")
    bad.append("[:::1]:80")
    bad.append("[12345::]:1")
    bad.append("[g::]:1")
    bad.append("[::1.2.3]:80")
    bad.append("[::1.2.3.4.5]:80")
    bad.append("[1.2.3.4::]:80")
    bad.append("[::01.2.3.4]:80")
    bad.append("[::256.2.3.4]:80")
    bad.append("[1:2:3:4:5:6:7:1.2.3.4]:80")
    bad.append("[::ffff:1.2.3.4:5]:80")
    bad.append("[]:80")
    bad.append("[ ::1]:80")
    bad.append("[::1 ]:80")
    bad.append("[::1]:80x")
    bad.append("[::1]:65536")
    bad.append("[::1]:-1")
    bad.append("[::1]]:80")
    bad.append("[[::1]:80")
    bad.append("[1.2.3.4]:80")
    for i in range(len(bad)):
        assert_equal(_refusal(bad[i]), SYNTAX)


def test_an_ipv6_scope_is_a_decimal_u32_before_the_bracket() raises:
    assert_equal(_shown("[fe80::1%2]:80"), "[fe80::1%2]:80")
    assert_equal(_shown("[fe80::1%0]:80"), "[fe80::1]:80")
    assert_equal(_shown("[fe80::1%007]:80"), "[fe80::1%7]:80")
    assert_equal(_shown("[fe80::1%4294967295]:80"), "[fe80::1%4294967295]:80")
    assert_equal(_refusal("[fe80::1%4294967296]:80"), SYNTAX)
    assert_equal(_refusal("[::1%]:80"), SYNTAX)
    assert_equal(_refusal("[::1%a]:80"), SYNTAX)
    assert_equal(_refusal("[::1%-1]:80"), SYNTAX)
    assert_equal(_refusal("[::1%+1]:80"), SYNTAX)
    assert_equal(_refusal("[::1%1%2]:80"), SYNTAX)
    assert_equal(_refusal("1.2.3.4%1:80"), SYNTAX)


def test_the_refusal_is_the_same_text_for_every_kind_of_bad_input() raises:
    assert_equal(_refusal("nonsense"), "invalid socket address syntax")
    assert_equal(_refusal("[nonsense]:80"), "invalid socket address syntax")
    assert_equal(_refusal("1.2.3.4:nonsense"), "invalid socket address syntax")


# ---------------------------------------------------------------------------
# Accessors and equality
# ---------------------------------------------------------------------------


def test_loopback_is_127_slash_8_and_the_ipv6_loopback_only() raises:
    assert_true(_addr("127.0.0.1:1").is_loopback())
    assert_true(_addr("127.255.255.255:1").is_loopback())
    assert_true(_addr("127.0.0.0:1").is_loopback())
    assert_false(_addr("126.255.255.255:1").is_loopback())
    assert_false(_addr("128.0.0.1:1").is_loopback())
    assert_false(_addr("0.0.0.0:1").is_loopback())
    assert_true(_addr("[::1]:1").is_loopback())
    assert_false(_addr("[::2]:1").is_loopback())
    assert_false(_addr("[1::1]:1").is_loopback())
    assert_false(_addr("[::]:1").is_loopback())
    assert_false(_addr("[::ffff:127.0.0.1]:1").is_loopback())


def test_unspecified_is_the_all_zero_address_of_either_kind() raises:
    assert_true(_addr("0.0.0.0:1").is_unspecified())
    assert_false(_addr("0.0.0.1:1").is_unspecified())
    assert_false(_addr("1.0.0.0:1").is_unspecified())
    assert_true(_addr("[::]:1").is_unspecified())
    assert_true(_addr("[0:0:0:0:0:0:0:0]:1").is_unspecified())
    assert_false(_addr("[::1]:1").is_unspecified())
    assert_false(_addr("[1::]:1").is_unspecified())
    assert_false(_addr("[::ffff:0.0.0.0]:1").is_unspecified())


def test_addresses_are_equal_when_ip_port_and_scope_are() raises:
    assert_true(_addr("1.2.3.4:80") == _addr("1.2.3.4:080"))
    assert_true(_addr("1.2.3.4:80") != _addr("1.2.3.4:81"))
    assert_true(_addr("1.2.3.4:80") != _addr("1.2.3.5:80"))
    assert_true(_addr("[::1]:80") == _addr("[0:0:0:0:0:0:0:1]:80"))
    assert_true(_addr("[::1]:80") != _addr("[::1]:81"))
    assert_true(_addr("[fe80::1%1]:80") != _addr("[fe80::1%2]:80"))
    assert_true(_addr("[fe80::1%0]:80") == _addr("[fe80::1]:80"))
    assert_true(_addr("[::ffff:1.2.3.4]:80") != _addr("1.2.3.4:80"))


# ---------------------------------------------------------------------------
# is_private_address
# ---------------------------------------------------------------------------


def test_the_loopback_private_ranges_and_the_tailnet_are_private() raises:
    var private = List[String]()
    private.append("127.0.0.1")
    private.append("10.1.2.3")
    private.append("172.16.0.1")
    private.append("172.31.255.255")
    private.append("192.168.1.1")
    private.append("169.254.1.1")
    private.append("100.64.0.1")
    private.append("100.127.255.255")
    private.append("0.0.0.0")
    private.append("::1")
    private.append("::")
    private.append("fd7a:115c:a1e0::1")
    private.append("fe80::1")
    private.append("::ffff:10.0.0.1")
    private.append("::ffff:127.0.0.1")
    for i in range(len(private)):
        assert_true(_private(private[i]))


def test_anything_else_is_public_including_the_addresses_beside_each_range() raises:
    var public = List[String]()
    public.append("8.8.8.8")
    public.append("172.15.0.1")
    public.append("172.32.0.1")
    public.append("100.63.255.255")
    public.append("100.128.0.1")
    public.append("192.169.0.1")
    public.append("203.0.113.7")
    public.append("2001:4860:4860::8888")
    public.append("fb00::1")
    public.append("fec0::1")
    public.append("::ffff:8.8.8.8")
    for i in range(len(public)):
        assert_false(_private(public[i]))


def test_each_edge_of_an_ipv4_private_range_is_judged() raises:
    assert_true(_private("10.0.0.0"))
    assert_true(_private("10.255.255.255"))
    assert_false(_private("9.255.255.255"))
    assert_false(_private("11.0.0.0"))
    assert_true(_private("172.16.0.0"))
    assert_true(_private("172.31.255.255"))
    assert_false(_private("172.15.255.255"))
    assert_false(_private("172.32.0.0"))
    assert_true(_private("192.168.0.0"))
    assert_true(_private("192.168.255.255"))
    assert_false(_private("192.167.255.255"))
    assert_false(_private("192.169.0.0"))
    assert_true(_private("169.254.0.0"))
    assert_true(_private("169.254.255.255"))
    assert_false(_private("169.253.255.255"))
    assert_false(_private("169.255.0.0"))
    assert_true(_private("100.64.0.0"))
    assert_true(_private("100.127.255.255"))
    assert_false(_private("100.63.255.255"))
    assert_false(_private("100.128.0.0"))
    assert_true(_private("127.0.0.0"))
    assert_true(_private("127.255.255.255"))
    assert_false(_private("126.255.255.255"))
    assert_false(_private("128.0.0.0"))
    assert_false(_private("0.0.0.1"))
    assert_false(_private("1.0.0.0"))


def test_each_edge_of_an_ipv6_private_range_is_judged() raises:
    assert_true(_private("fc00::"))
    assert_true(_private("fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"))
    assert_false(_private("fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"))
    assert_false(_private("fe00::"))
    assert_true(_private("fe80::"))
    assert_true(_private("febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff"))
    assert_false(_private("fec0::"))
    assert_false(_private("fe7f::"))
    assert_false(_private("::2"))
    assert_false(_private("1::"))
    assert_false(_private("::1.2.3.4"))


def test_a_mapped_ipv4_address_is_judged_by_its_ipv4_form() raises:
    assert_true(_private("::ffff:192.168.1.1"))
    assert_true(_private("::ffff:100.64.0.1"))
    assert_true(_private("::ffff:169.254.1.1"))
    assert_true(_private("::ffff:0.0.0.0"))
    assert_false(_private("::ffff:100.128.0.1"))
    assert_false(_private("::ffff:172.32.0.1"))
    assert_false(_private("::ffff:1.2.3.4"))
    assert_false(_private("::fffe:10.0.0.1"))
    assert_false(_private("1::ffff:10.0.0.1"))


def main() raises:
    test_an_ipv4_address_and_a_port_are_read()
    test_a_port_may_have_leading_zeros_but_not_exceed_65535()
    test_an_ipv4_text_that_is_not_four_parts_of_0_to_255_is_refused()
    test_an_ipv4_part_with_a_leading_zero_is_refused_and_a_lone_zero_is_not()
    test_a_port_that_is_signed_spaced_or_not_digits_is_refused()
    test_an_ipv6_address_is_read_in_brackets_and_written_compressed()
    test_ipv6_hex_is_written_in_lower_case_without_leading_zeros()
    test_the_longest_run_of_zero_groups_is_compressed_and_the_first_of_equals()
    test_an_ipv4_tail_is_read_and_a_mapped_address_is_written_with_it()
    test_an_ipv6_text_that_is_not_eight_groups_is_refused()
    test_an_ipv6_scope_is_a_decimal_u32_before_the_bracket()
    test_the_refusal_is_the_same_text_for_every_kind_of_bad_input()
    test_loopback_is_127_slash_8_and_the_ipv6_loopback_only()
    test_unspecified_is_the_all_zero_address_of_either_kind()
    test_addresses_are_equal_when_ip_port_and_scope_are()
    test_the_loopback_private_ranges_and_the_tailnet_are_private()
    test_anything_else_is_public_including_the_addresses_beside_each_range()
    test_each_edge_of_an_ipv4_private_range_is_judged()
    test_each_edge_of_an_ipv6_private_range_is_judged()
    test_a_mapped_ipv4_address_is_judged_by_its_ipv4_form()
    print("test_address: PASS")
