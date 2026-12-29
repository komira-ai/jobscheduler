# =============================================================================
# test_ipv4.mojo: the IPv4 address and the socket address the package reads without a
# dependency on another package of this repository.
#
# No Rust counterpart: the Rust crate reads both from `std::net` (`Ipv4Addr::from_str`,
# `Ipv4Addr::is_private`, `SocketAddr::from_str` and its `Display`). The package carries
# its own reader, and this file holds it to the rules of the standard library: exactly four
# decimal parts of one to three digits with no leading zero, each at most 255; a socket
# address as `ip:port` or `[ip6]:port`, written back the way Rust writes it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import Ipv4, SocketAddr


def test_an_address_is_four_decimal_parts() raises:
    var a = Ipv4.parse("10.0.0.10").value()
    assert_true(a == Ipv4.new(10, 0, 0, 10))
    assert_equal(String(a), "10.0.0.10")
    assert_equal(String(Ipv4.parse("0.0.0.0").value()), "0.0.0.0")
    assert_equal(String(Ipv4.parse("255.255.255.255").value()), "255.255.255.255")
    assert_equal(String(Ipv4.parse("192.0.2.1").value()), "192.0.2.1")
    assert_equal(Ipv4.new(1, 2, 3, 4).value(), UInt32(0x01020304))


def test_an_address_that_breaks_a_rule_of_the_text_is_refused() raises:
    var bad: List[String] = [
        "",
        "1.2.3",
        "1.2.3.4.5",
        "01.0.0.1",
        "1.2.3.04",
        "00.0.0.0",
        "256.0.0.1",
        "1.2.3.256",
        "1000.0.0.1",
        "1.2.3.",
        ".1.2.3",
        "1..2.3",
        "1.2.3.-4",
        "1.2.3.+4",
        "1.2.3.4 ",
        " 1.2.3.4",
        "a.b.c.d",
        "1.2.3.4/24",
        "1.2.3.4:80",
        "0x1.2.3.4",
        "1.2.3.\u0664",
    ]
    for i in range(len(bad)):
        assert_false(Bool(Ipv4.parse(bad[i])), bad[i])
    assert_true(Bool(Ipv4.parse("0.0.0.0")))
    assert_true(Bool(Ipv4.parse("1.2.3.0")))


def test_private_space_is_ten_slash_eight_and_the_two_blocks_of_172_and_192() raises:
    var yes: List[String] = ["10.0.0.0", "10.255.255.255", "172.16.0.0", "172.31.255.255", "192.168.0.0", "192.168.255.255"]
    for i in range(len(yes)):
        assert_true(Ipv4.parse(yes[i]).value().is_private(), yes[i])
    var no: List[String] = ["9.255.255.255", "11.0.0.0", "172.15.255.255", "172.32.0.0", "192.167.255.255", "192.169.0.0", "100.64.0.1", "127.0.0.1", "8.8.8.8", "169.254.1.1"]
    for i in range(len(no)):
        assert_false(Ipv4.parse(no[i]).value().is_private(), no[i])


def test_a_socket_address_is_an_ip_and_a_port() raises:
    var a = SocketAddr.parse("192.0.2.53:53").value()
    assert_equal(a.port(), UInt16(53))
    assert_true(a.is_ipv4())
    assert_equal(String(a), "192.0.2.53:53")
    var b = SocketAddr.parse("[2001:db8::53]:853").value()
    assert_equal(b.port(), UInt16(853))
    assert_false(b.is_ipv4())
    assert_equal(String(b), "[2001:db8::53]:853")
    assert_true(a == SocketAddr.parse("192.0.2.53:53").value())
    assert_false(a == SocketAddr.parse("192.0.2.53:54").value())
    assert_equal(SocketAddr.parse("192.0.2.53:0").value().port(), UInt16(0))
    assert_equal(SocketAddr.parse("192.0.2.53:65535").value().port(), UInt16(65535))


def test_an_ipv6_address_is_written_as_rust_writes_it() raises:
    var texts: List[String] = [
        "[0:0:0:0:0:0:0:1]:80",
        "[::]:80",
        "[::1]:80",
        "[1:0:0:2:0:0:0:3]:9",
        "[1:0:0:2:0:0:3:4]:9",
        "[2001:DB8:0:0:0:0:0:53]:53",
        "[1:2:3:4:5:6:7:8]:1",
        "[1:0:3:4:5:6:7:8]:1",
        "[::ffff:192.0.2.1]:53",
        "[::192.0.2.1]:53",
        "[fe80::1%2]:53",
    ]
    var written: List[String] = [
        "[::1]:80",
        "[::]:80",
        "[::1]:80",
        "[1:0:0:2::3]:9",
        "[1::2:0:0:3:4]:9",
        "[2001:db8::53]:53",
        "[1:2:3:4:5:6:7:8]:1",
        "[1:0:3:4:5:6:7:8]:1",
        "[::ffff:192.0.2.1]:53",
        "[::c000:201]:53",
        "[fe80::1%2]:53",
    ]
    for i in range(len(texts)):
        assert_equal(String(SocketAddr.parse(texts[i]).value()), written[i], texts[i])


def test_a_socket_address_that_breaks_a_rule_is_refused() raises:
    var bad: List[String] = [
        "",
        "192.0.2.53",
        "192.0.2.53:",
        ":53",
        "192.0.2.53:65536",
        "192.0.2.53:-1",
        "192.0.2.53:+1",
        "192.0.2.53:x",
        "192.0.2.53:53 ",
        "192.0.2.256:53",
        "resolver.example.com:53",
        "[::1]",
        "[::1]:",
        "[::1:80",
        "::1:80",
        "[1::2::3]:80",
        "[12345::]:80",
        "[1:2:3:4:5:6:7]:80",
        "[1:2:3:4:5:6:7:8:9]:80",
        "[::1%]:80",
        "[::1%x]:80",
        "[1.2.3.4]:80",
        "[::1]80",
    ]
    for i in range(len(bad)):
        assert_false(Bool(SocketAddr.parse(bad[i])), bad[i])


def main() raises:
    test_an_address_is_four_decimal_parts()
    test_an_address_that_breaks_a_rule_of_the_text_is_refused()
    test_private_space_is_ten_slash_eight_and_the_two_blocks_of_172_and_192()
    test_a_socket_address_is_an_ip_and_a_port()
    test_an_ipv6_address_is_written_as_rust_writes_it()
    test_a_socket_address_that_breaks_a_rule_is_refused()
    print("test_ipv4: PASS")
