# =============================================================================
# test_address.mojo: the address rule of a callback (js_callback.address).
#
# The ported tests of crates/js-callback/src/address.rs: `the_address_rule_
# refuses_each_denied_range`, `a_cluster_address_learned_later_is_denied_by_
# every_clone`, `the_test_rule_admits_loopback_and_nothing_more` and `numeric_
# host_forms_are_read_as_the_address_they_name`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import AddressRule, IpAddr, literal


def _ip(text: String) raises -> IpAddr:
    var parsed = IpAddr.parse(text)
    assert_true(Bool(parsed), text)
    return parsed.value().copy()


def _check(rule: AddressRule, texts: List[String], expected: Bool) raises:
    """Asserts that `rule` gives `expected` for every one of `texts`."""
    for text in texts:
        assert_equal(rule.admits(_ip(text)), expected, msg=text)


def _denied() -> List[String]:
    return [
        "0.0.0.0",
        "0.255.255.255",
        "100.64.0.0",
        "100.100.100.200",
        "100.127.255.255",
        "127.0.0.1",
        "127.255.255.255",
        "168.63.129.16",
        "169.254.169.254",
        "192.0.0.9",
        "192.0.2.1",
        "192.31.196.1",
        "192.52.193.1",
        "192.88.99.1",
        "192.175.48.1",
        "198.18.0.0",
        "198.19.255.255",
        "198.51.100.7",
        "203.0.113.7",
        "224.0.0.1",
        "239.255.255.255",
        "240.0.0.1",
        "255.255.255.255",
        "::",
        "::1",
        "fe80::1",
        "fec0::1",
        "ff02::1",
        "100::1",
        "1fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
        "4000::1",
        "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
        "fe00::1",
        "2001:2::1",
        "2001:1ff::1",
        "2001:db8::1",
        "2620:4f:8000::1",
        "3fff::1",
        "3fff:fff::1",
        "fd00:ec2::254",
        "::ffff:127.0.0.1",
        "::ffff:169.254.169.254",
        "::127.0.0.1",
        "64:ff9b::7f00:1",
        "64:ff9b::a9fe:a9fe",
        "2002:7f00:1::",
        "2002:a9fe:a9fe::1",
        # Teredo: the client is 127.0.0.1, then the server is.
        "2001:0:808:808::80ff:fffe",
        "2001:0:7f00:1::f7f7:f7f7",
        # 127.0.0.0 at a 48-bit prefix, 8.8.8.8 at a 96-bit one.
        "64:ff9b:1:7f00:0:1:808:808",
        # The cluster's own, written as given and as IPv4-mapped, either way round.
        "10.0.0.5",
        "::ffff:10.0.0.5",
        "10.0.0.7",
        "::ffff:10.0.0.7",
        "2001:4860:4860::8844",
    ]


def _admitted() -> List[String]:
    return [
        "8.8.8.8",
        "10.0.0.6",
        "10.255.255.255",
        "172.16.0.1",
        "172.31.255.255",
        "192.168.1.1",
        "100.63.255.255",
        "100.128.0.0",
        "168.63.129.17",
        "198.17.255.255",
        "198.20.0.0",
        "223.255.255.255",
        "2001:4860:4860::8888",
        "2001:200::1",
        "2620:4f:8001::1",
        "3fff:1000::1",
        "fc00::1",
        "fd12:3456::1",
        "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
        "fd00:ec2::253",
        "::ffff:8.8.8.8",
        "::8.8.8.8",
        "64:ff9b::808:808",
        "2002:808:808::1",
        "2001:0:808:808::f7f7:f7f7",
        "64:ff9b:1:808:808:808:808:808",
    ]


def test_the_address_rule_refuses_each_denied_range() raises:
    """Asserts, under the production rule, a verdict for each class section
    5.3 names: every denied IPv4 range at its first or last address, every
    denied IPv6 range and default denial, each embedded-IPv4 form carrying a
    denied address and the same form carrying a public one, both Teredo
    halves, the NAT64 local prefix read at each prefix length, and each
    cluster address (IPv4, IPv4-mapped and IPv6); and that a public and a
    private address of each family are admitted, with the edges of the ranges
    next to them."""
    var cluster = List[IpAddr]()
    cluster.append(_ip("10.0.0.5"))
    cluster.append(_ip("::ffff:10.0.0.7"))
    cluster.append(_ip("2001:4860:4860::8844"))
    var rule = AddressRule(cluster)
    _check(rule, _denied(), False)
    _check(rule, _admitted(), True)


def test_a_cluster_address_learned_later_is_denied_by_every_copy() raises:
    """Asserts that an address added to the cluster after a rule was copied is
    denied by the copy, as the sender holds a copy of the server's rule, also
    when it was learned in its IPv4-mapped form, and that adding an address
    twice changes nothing."""
    var rule = AddressRule.default()
    var held = rule.copy()
    assert_true(held.admits(_ip("10.1.2.3")))
    rule.add_cluster_address(_ip("10.1.2.3"))
    rule.add_cluster_address(_ip("10.1.2.3"))
    rule.add_cluster_address(_ip("::ffff:10.1.2.5"))
    assert_false(held.admits(_ip("10.1.2.3")))
    assert_true(held.admits(_ip("10.1.2.4")))
    assert_false(held.admits(_ip("10.1.2.5")))


def test_the_test_rule_admits_loopback_and_nothing_more() raises:
    """Asserts that the tests' rule admits 127.0.0.1, 127.9.9.9 and ::1, and
    still denies the metadata address, an IPv4-mapped loopback address, and a
    cluster address; and that the production rule denies loopback."""
    var cluster = List[IpAddr]()
    cluster.append(_ip("10.0.0.5"))
    var rule = AddressRule(cluster).admit_loopback()
    assert_true(rule.admits(_ip("127.0.0.1")))
    assert_true(rule.admits(_ip("127.9.9.9")))
    assert_true(rule.admits(_ip("::1")))
    assert_false(rule.admits(_ip("169.254.169.254")))
    assert_false(rule.admits(_ip("::ffff:127.0.0.1")))
    assert_false(rule.admits(_ip("10.0.0.5")))
    assert_false(AddressRule.default().admits(_ip("127.0.0.1")))


def test_numeric_host_forms_are_read_as_the_address_they_name() raises:
    """Asserts the address each numeric host form names, as `inet_aton` reads
    it: one number, two, three and four parts, hexadecimal in either case,
    octal, a zero, and an IPv6 literal with and without its brackets; and that
    a name, five parts, a part too large for its place, a value past 32 bits,
    an empty part, a bare `0x`, a sign, an octal 9 and an unparsable IPv6
    literal are not literals."""
    var hosts = List[String]()
    var addresses = List[String]()
    hosts.append("2130706433")
    addresses.append("127.0.0.1")
    hosts.append("0x7f.1")
    addresses.append("127.0.0.1")
    hosts.append("0X7F.0.1")
    addresses.append("127.0.0.1")
    hosts.append("127.0.0.1")
    addresses.append("127.0.0.1")
    hosts.append("017700000001")
    addresses.append("127.0.0.1")
    hosts.append("0251.0376.0251.0376")
    addresses.append("169.254.169.254")
    hosts.append("0xa9fea9fe")
    addresses.append("169.254.169.254")
    hosts.append("169.254.43518")
    addresses.append("169.254.169.254")
    hosts.append("0")
    addresses.append("0.0.0.0")
    hosts.append("[::1]")
    addresses.append("::1")
    hosts.append("::1")
    addresses.append("::1")
    hosts.append("[::ffff:7f00:1]")
    addresses.append("::ffff:127.0.0.1")
    hosts.append("[1.2.3.4]")
    addresses.append("1.2.3.4")
    for i in range(len(hosts)):
        var got = literal(hosts[i])
        assert_true(Bool(got), hosts[i])
        assert_equal(got.value(), _ip(addresses[i]), msg=hosts[i])
    var names: List[String] = [
        "hooks.example",
        "deadbeef",
        "1.2.3.4.5",
        "256.1.1.1",
        "1.2.3.256",
        "1.2.65536",
        "4294967296",
        "99999999999999999999",
        "1..2",
        "1.2.3.4.",
        "0x",
        "+1",
        "09",
        "0xg",
        "[zz]",
        "[::1",
        "[]",
        "",
    ]
    for host in names:
        assert_false(Bool(literal(host)), host)


def main() raises:
    test_the_address_rule_refuses_each_denied_range()
    test_a_cluster_address_learned_later_is_denied_by_every_copy()
    test_the_test_rule_admits_loopback_and_nothing_more()
    test_numeric_host_forms_are_read_as_the_address_they_name()
    print("test_address: PASS")
