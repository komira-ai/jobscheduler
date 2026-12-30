# =============================================================================
# test_ip.mojo: the address type of the package (js_callback.ip).
#
# What Rust takes from `std::net` and its own tests do not cover: the parse of
# an IPv4 and an IPv6 address (what `IpAddr::from_str` accepts and refuses),
# the loopback and canonical forms, and the written text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import IpAddr


def _refused(text: String) -> Bool:
    return not Bool(IpAddr.parse(text))


def test_an_ipv4_address_is_four_plain_decimal_parts() raises:
    """Asserts the value of an accepted IPv4 text, and the refusal of a short
    or long text, an octet over 255, a leading zero, an empty part, a sign, a
    letter, and a part of four digits."""
    var parsed = IpAddr.parse("192.168.10.255")
    assert_true(Bool(parsed))
    assert_equal(parsed.value(), IpAddr.v4(192, 168, 10, 255))
    assert_equal(parsed.value().low32(), UInt32(0xC0A80AFF))
    assert_false(parsed.value().is_v6())
    assert_true(Bool(IpAddr.parse("0.0.0.0")))
    var refused: List[String] = [
        "",
        "1.2.3",
        "1.2.3.4.5",
        "256.1.1.1",
        "01.2.3.4",
        "1..3.4",
        "1.2.3.",
        "+1.2.3.4",
        "1.2.3.a",
        "1000.2.3.4",
    ]
    for text in refused:
        assert_true(_refused(text), text)


def test_an_ipv6_address_is_eight_groups_with_one_gap() raises:
    """Asserts the 128 bits of accepted IPv6 texts (full, with a gap at the
    start, middle and end, the lone gap, mixed case, and a dotted IPv4 tail),
    and the refusal of too few or too many groups, two gaps, a gap standing
    for no group, a group of five digits, a non-hex digit, a lone colon at the
    start or end, three colons, a dotted address that is not last, and a
    dotted address in the head."""
    var full = IpAddr.parse("2001:0db8:85A3:0:0:8a2e:0370:7334")
    assert_true(Bool(full))
    assert_equal(full.value().hi(), UInt64(0x20010DB885A30000))
    assert_equal(full.value().lo(), UInt64(0x00008A2E03707334))
    assert_true(full.value().is_v6())
    assert_equal(IpAddr.parse("::").value(), IpAddr.from_bits(0, 0))
    assert_equal(IpAddr.parse("::1").value(), IpAddr.from_bits(0, 1))
    assert_equal(IpAddr.parse("1::").value(), IpAddr.from_bits(0x0001000000000000, 0))
    assert_equal(
        IpAddr.parse("1:2::3:4").value(),
        IpAddr.from_bits(0x0001000200000000, 0x0000000000030004),
    )
    assert_equal(
        IpAddr.parse("1:2:3:4:5:6:7::").value(),
        IpAddr.from_bits(0x0001000200030004, 0x0005000600070000),
    )
    assert_equal(
        IpAddr.parse("::ffff:1.2.3.4").value(),
        IpAddr.from_bits(0, 0x0000FFFF01020304),
    )
    assert_equal(
        IpAddr.parse("1:2:3:4:5:6:1.2.3.4").value(),
        IpAddr.from_bits(0x0001000200030004, 0x0005000601020304),
    )
    var refused: List[String] = [
        ":",
        "1:2:3:4:5:6:7",
        "1:2:3:4:5:6:7:8:9",
        "1:2:3:4:5:6:7:8::",
        "::1:2:3:4:5:6:7:8",
        "1::2::3",
        "12345::1",
        "g::1",
        ":1:2:3:4:5:6:7",
        "1:2:3:4:5:6:7:",
        ":::",
        "1:::2",
        "1.2.3.4::",
        "1.2.3.4:5::",
        "::1.2.3.4:5",
        "1:2:3:4:5:6:1.2.3",
        "::1.2.3.04",
        "1:2:3:4:5:6:7:1.2.3.4",
    ]
    for text in refused:
        assert_true(_refused(text), text)


def test_loopback_and_canonical_forms() raises:
    """Asserts that loopback is 127.0.0.0/8 and ::1 alone, that only an
    IPv4-mapped address has a canonical IPv4 form, and that every other
    address is its own."""
    assert_true(IpAddr.v4(127, 0, 0, 1).is_loopback())
    assert_true(IpAddr.v4(127, 255, 0, 3).is_loopback())
    assert_false(IpAddr.v4(128, 0, 0, 1).is_loopback())
    assert_false(IpAddr.v4(10, 0, 0, 1).is_loopback())
    assert_true(IpAddr.parse("::1").value().is_loopback())
    assert_false(IpAddr.parse("::2").value().is_loopback())
    assert_false(IpAddr.parse("::ffff:127.0.0.1").value().is_loopback())
    assert_false(IpAddr.parse("1::1").value().is_loopback())
    var mapped = IpAddr.parse("::ffff:10.1.2.3").value().copy()
    assert_true(mapped.is_ipv4_mapped())
    assert_equal(mapped.to_canonical(), IpAddr.v4(10, 1, 2, 3))
    assert_false(IpAddr.parse("::10.1.2.3").value().is_ipv4_mapped())
    assert_false(IpAddr.v4(10, 1, 2, 3).is_ipv4_mapped())
    assert_equal(IpAddr.v4(10, 1, 2, 3).to_canonical(), IpAddr.v4(10, 1, 2, 3))
    assert_equal(IpAddr.parse("2001:db8::1").value().to_canonical(), IpAddr.parse("2001:db8::1").value())
    assert_false(IpAddr.v4(1, 2, 3, 4) == IpAddr.parse("::1.2.3.4").value())
    assert_true(IpAddr.v4(1, 2, 3, 4) != IpAddr.v4(1, 2, 3, 5))


def test_an_address_is_written_in_its_family_form() raises:
    """Asserts the text of an IPv4 address (dotted) and of an IPv6 one (eight
    groups of lowercase hex, no gap), and that the text parses back."""
    assert_equal(String(IpAddr.v4(203, 0, 113, 9)), "203.0.113.9")
    assert_equal(
        String(IpAddr.parse("fd00:ec2::254").value()),
        "fd00:ec2:0:0:0:0:0:254",
    )
    assert_equal(
        String(IpAddr.parse("ABCD:1000:0:0:0:0:0:f").value()),
        "abcd:1000:0:0:0:0:0:f",
    )
    var again = IpAddr.parse(String(IpAddr.parse("2001:db8::1").value()))
    assert_equal(again.value(), IpAddr.parse("2001:db8::1").value())


def main() raises:
    test_an_ipv4_address_is_four_plain_decimal_parts()
    test_an_ipv6_address_is_eight_groups_with_one_gap()
    test_loopback_and_canonical_forms()
    test_an_address_is_written_in_its_family_form()
    print("test_ip: PASS")
