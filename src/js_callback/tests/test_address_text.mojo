# =============================================================================
# test_address_text.mojo: the address type of js_callback, and the reading of a
# host as an address literal.
#
# The port of the address text the Rust crate gets from std (`IpAddr`,
# `str::parse`, `Display`, `is_loopback`, `to_canonical`) and of `literal` in
# crates/js-callback/src/address.rs. komira's `net.dns.IpAddr` is IPv4 only, so
# js_callback has an `Address` of its own that covers IPv6.
#
# Cases:
#   * `Address.parse` reads an IPv4 dotted quad and IPv6 text as Rust's
#     `str::parse::<IpAddr>` does, and refuses what it refuses (no zone id, no
#     brackets, no leading zero in an IPv4 part, one `::`, at most 8 groups);
#   * an address writes as Rust's `Display` (compressed IPv6, the IPv4-mapped
#     form with a dotted tail);
#   * `is_loopback` is `127.0.0.0/8` and `::1`, not an IPv4-mapped loopback;
#     `to_canonical` maps an IPv4-mapped address to its IPv4 address;
#   * `parse_host_literal`, the test `numeric_host_forms_are_read_as_the_address_they_name`
#     of address.rs: each numeric host form as `inet_aton` reads it, brackets
#     around IPv6, and the names that are not literals.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import Address, parse_host_literal


def _ip(text: String) raises -> Address:
    var found = Address.parse(text)
    if not found:
        raise Error("not an address: " + text)
    return found.value()


def test_an_ipv4_address_is_made_and_parsed_as_the_same_address() raises:
    """Asserts that `Address.v4(a, b, c, d)` equals the parse of `a.b.c.d`, is
    IPv4, and writes dotted. Catches an octet order reversed and a parse that
    reads another address."""
    var made = Address.v4(10, 1, 2, 3)
    assert_true(made == _ip("10.1.2.3"))
    assert_true(made.is_v4())
    assert_false(_ip("::1").is_v4())
    assert_equal(String(made), "10.1.2.3")
    assert_true(Address.v4(0, 0, 0, 0) == _ip("0.0.0.0"))
    assert_true(Address.v4(255, 255, 255, 255) == _ip("255.255.255.255"))
    assert_false(made == _ip("10.1.2.4"))


def test_each_address_writes_as_rusts_display() raises:
    """Asserts the whole text of each address: IPv4 dotted, IPv6 with its
    longest run of zero groups (the first of two equal runs) written `::`, a
    single zero group not compressed, lower-case hex, no leading zeros, and the
    IPv4-mapped form with a dotted tail while an IPv4-compatible address stays
    hex. Catches a compression of one zero group, a run other than the longest,
    and a mapped address written in hex."""
    var cases: List[Tuple[String, String]] = [
        ("127.0.0.1", "127.0.0.1"),
        ("::", "::"),
        ("::1", "::1"),
        ("0:0:0:0:0:0:0:0", "::"),
        ("2001:db8::1", "2001:db8::1"),
        ("FD00:EC2::254", "fd00:ec2::254"),
        ("1:0:2:3:4:5:6:7", "1:0:2:3:4:5:6:7"),
        ("1:0:0:2:0:0:0:3", "1:0:0:2::3"),
        ("2001:0:0:1:0:0:0:1", "2001:0:0:1::1"),
        ("1:0:0:0:0:0:0:1", "1::1"),
        ("0001::", "1::"),
        ("::ffff:127.0.0.1", "::ffff:127.0.0.1"),
        ("::ffff:a9fe:a9fe", "::ffff:169.254.169.254"),
        ("::127.0.0.1", "::7f00:1"),
        ("1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:102:304"),
    ]
    for ref row in cases:
        assert_equal(String(_ip(row[0])), row[1], row[0])


def test_text_that_is_an_address_parses_and_the_rest_does_not() raises:
    """Asserts that each of these parses: eight groups, a dotted IPv4 tail,
    `::` alone, at either end and in the middle, a group of up to four hex
    digits in either case, and `::` standing for one group; and that each of
    these does not: the empty text, a short or long dotted quad, a part above
    255, a leading zero in a part, a space, a sign, two `::`, three colons, too
    few or too many groups, a group of five digits, a letter outside a-f, a
    zone id, brackets, and an IPv4 tail that is short, long, or not last.
    Catches a text read as an address that Rust refuses, and the reverse."""
    var good: List[String] = [
        "1:2:3:4:5:6:7:8",
        "1:2:3:4:5:6:1.2.3.4",
        "::",
        "1::",
        "::1",
        "1::8",
        "0001::",
        "FD00:EC2::254",
        "1:2:3:4:5:6:7::",
        "::2:3:4:5:6:7:8",
        "::ffff:127.0.0.1",
        "::127.0.0.1",
        "0.0.0.0",
        "255.255.255.255",
    ]
    for ref text in good:
        assert_true(Bool(Address.parse(text)), text)
    var bad: List[String] = [
        "",
        "1.2.3",
        "1.2.3.4.5",
        "256.1.1.1",
        "01.2.3.4",
        "1.2.3.4 ",
        "-1.2.3.4",
        "+1.2.3.4",
        "1.2.3.4::",
        "::1::",
        "1::2::3",
        ":::",
        "1:2:3:4:5:6:7",
        "1:2:3:4:5:6:7:8:9",
        "1:2:3:4:5:6:7:8::",
        ":1:2:3:4:5:6:7",
        "1:2:3:4:5:6:7:",
        "12345::",
        "00001::",
        "g::1",
        "::1%1",
        "[::1]",
        "::ffff:1.2.3",
        "::ffff:256.0.0.1",
        "::ffff:1.2.3.4.5",
        "::1.2.3.4:5",
        "1:2:3:4:5:6:7:1.2.3.4",
    ]
    for ref text in bad:
        assert_false(Bool(Address.parse(text)), text)


def test_loopback_is_the_127_block_and_the_ipv6_loopback() raises:
    """Asserts `is_loopback` for the whole 127.0.0.0/8 block and `::1`, and not
    for the IPv4-mapped loopback (as Rust's `Ipv6Addr::is_loopback`), `::`, the
    neighbours of the block or a private address. Catches a mapped loopback
    judged loopback here (the rule judges it by its IPv4 address instead) and a
    block of the wrong size."""
    assert_true(_ip("127.0.0.1").is_loopback())
    assert_true(_ip("127.9.9.9").is_loopback())
    assert_true(_ip("127.255.255.255").is_loopback())
    assert_true(_ip("::1").is_loopback())
    assert_false(_ip("::ffff:127.0.0.1").is_loopback())
    assert_false(_ip("::").is_loopback())
    assert_false(_ip("126.255.255.255").is_loopback())
    assert_false(_ip("128.0.0.0").is_loopback())
    assert_false(_ip("10.0.0.1").is_loopback())
    assert_false(_ip("::2").is_loopback())


def test_an_ipv4_mapped_address_is_canonically_its_ipv4_address() raises:
    """Asserts `to_canonical` maps `::ffff:a.b.c.d` to `a.b.c.d` and leaves an
    IPv4 address, `::1`, an IPv4-compatible address and a NAT64 address as they
    are. Catches a compatible or translated address folded into an IPv4 one."""
    assert_true(_ip("::ffff:10.0.0.7").to_canonical() == _ip("10.0.0.7"))
    assert_true(_ip("::ffff:a9fe:a9fe").to_canonical() == Address.v4(169, 254, 169, 254))
    assert_true(_ip("10.0.0.7").to_canonical() == _ip("10.0.0.7"))
    assert_true(_ip("::1").to_canonical() == _ip("::1"))
    assert_true(_ip("::10.0.0.7").to_canonical() == _ip("::10.0.0.7"))
    assert_true(_ip("64:ff9b::a00:7").to_canonical() == _ip("64:ff9b::a00:7"))
    assert_false(_ip("::10.0.0.7").to_canonical() == _ip("10.0.0.7"))


def test_two_spellings_of_one_ipv6_address_are_equal() raises:
    """Asserts that `::1` equals `0:0:0:0:0:0:0:1`, and that an IPv4 address
    does not equal the IPv6 address with the same low bytes. Catches an equality
    on text and one that ignores the family."""
    assert_true(_ip("::1") == _ip("0:0:0:0:0:0:0:1"))
    assert_true(_ip("2001:DB8::1") == _ip("2001:db8:0:0:0:0:0:1"))
    assert_false(_ip("0.0.0.1") == _ip("::1"))
    assert_false(_ip("::1") == _ip("::2"))


def test_numeric_host_forms_are_read_as_the_address_they_name() raises:
    """Asserts the address each host form names, as `inet_aton` reads it: one
    number, two, three and four parts, hexadecimal in either case, octal, a
    zero, and an IPv6 literal with and without its brackets; and that a name,
    five parts, a part too large for its place, a value past 32 bits, an empty
    part, a trailing dot, a bare `0x`, a sign, an octal 9 and an unparsable
    IPv6 literal are not literals (so the resolver is asked, and its answer
    judged). Catches `2130706433` or `0x7f.1` passed to a resolver as a name, a
    part read in the wrong base, and a form read as an address it does not
    name."""
    var named: List[Tuple[String, String]] = [
        ("2130706433", "127.0.0.1"),
        ("0x7f.1", "127.0.0.1"),
        ("0X7F.0.1", "127.0.0.1"),
        ("127.0.0.1", "127.0.0.1"),
        ("017700000001", "127.0.0.1"),
        ("0251.0376.0251.0376", "169.254.169.254"),
        ("0xa9fea9fe", "169.254.169.254"),
        ("169.254.43518", "169.254.169.254"),
        ("0", "0.0.0.0"),
        ("[::1]", "::1"),
        ("::1", "::1"),
        ("[::ffff:7f00:1]", "::ffff:127.0.0.1"),
    ]
    for ref row in named:
        var got = parse_host_literal(row[0])
        assert_true(Bool(got), row[0])
        assert_true(got.value() == _ip(row[1]), row[0])
    var names: List[String] = [
        "hooks.example",
        "deadbeef",
        "1.2.3.4.5",
        "256.1.1.1",
        "1.2.3.256",
        "1.2.65536",
        "4294967296",
        "1..2",
        "1.2.3.4.",
        "0x",
        "+1",
        "09",
        "[zz]",
        "[::1",
        "",
        "[]",
    ]
    for ref host in names:
        assert_false(Bool(parse_host_literal(host)), host)


def test_a_host_that_starts_with_digits_but_is_a_name_is_no_literal() raises:
    """Asserts that `1hooks.example`, `10.example` and `0x7f.example` give no
    address, and that a dotted quad does. Catches a prefix of digits read as a
    number."""
    assert_false(Bool(parse_host_literal("1hooks.example")))
    assert_false(Bool(parse_host_literal("10.example")))
    assert_false(Bool(parse_host_literal("0x7f.example")))
    assert_true(Bool(parse_host_literal("203.0.113.9")))


def main() raises:
    test_an_ipv4_address_is_made_and_parsed_as_the_same_address()
    test_each_address_writes_as_rusts_display()
    test_text_that_is_an_address_parses_and_the_rest_does_not()
    test_loopback_is_the_127_block_and_the_ipv6_loopback()
    test_an_ipv4_mapped_address_is_canonically_its_ipv4_address()
    test_two_spellings_of_one_ipv6_address_are_equal()
    test_numeric_host_forms_are_read_as_the_address_they_name()
    test_a_host_that_starts_with_digits_but_is_a_name_is_no_literal()
    print("test_address_text: PASS")
