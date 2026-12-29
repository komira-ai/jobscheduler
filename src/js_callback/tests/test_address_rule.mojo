# =============================================================================
# test_address_rule.mojo: the address rule of a callback (section 5.3 of
# docs/design/job-retry-and-completion-callback.md).
#
# The port of the three inline tests of crates/js-callback/src/address.rs that
# judge addresses, every address of every list kept:
#   * `the_address_rule_refuses_each_denied_range`
#   * `a_cluster_address_learned_later_is_denied_by_every_clone`
#   * `the_test_rule_admits_loopback_and_nothing_more`
# (`numeric_host_forms_are_read_as_the_address_they_name` is
# test_address_text.mojo.) One case is added to those of Rust: a rule made by
# `admit_loopback` from a copy still shares the cluster set with the rule it
# came from.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import Address, AddressRule


def _ip(text: String) raises -> Address:
    var found = Address.parse(text)
    if not found:
        raise Error("not an address: " + text)
    return found.value()


def _wrong(rule: AddressRule, texts: List[String], want: Bool) raises -> String:
    """The texts of `texts` whose verdict under `rule` is not `want`, one per
    line: empty when every verdict is `want`."""
    var wrong = String("")
    for ref text in texts:
        if rule.admits(_ip(text)) != want:
            wrong += text + "\n"
    return wrong


def test_the_address_rule_refuses_each_denied_range() raises:
    """Asserts, under the production rule, a verdict for each class section 5.3
    names: every denied IPv4 range at its first or last address,
    `168.63.129.16`, every denied IPv6 range and default denial,
    `fd00:ec2::254`, each embedded-IPv4 form carrying a denied address and the
    same form carrying a public one, both Teredo halves, `64:ff9b:1::/48` read
    at each prefix length, and each cluster address (IPv4, IPv4-mapped and
    IPv6); and that a public and a private address of each family are admitted,
    with the edges of the ranges next to them. Catches a range admitted that is
    denied, a private range refused, a prefix length off by one, an embedded
    address judged as the IPv6 one around it, and a cluster address let
    through in another spelling."""
    var cluster: List[Address] = [
        _ip("10.0.0.5"),
        _ip("::ffff:10.0.0.7"),
        _ip("2001:4860:4860::8844"),
    ]
    var rule = AddressRule(cluster^)
    var denied: List[String] = [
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
    assert_equal(_wrong(rule, denied, False), "")
    var admitted: List[String] = [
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
    assert_equal(_wrong(rule, admitted, True), "")


def test_a_cluster_address_learned_later_is_denied_by_every_copy() raises:
    """Asserts that an address added to the cluster after a rule was copied is
    denied by the copy, as the sender holds a copy of the server's rule, also
    when it was learned in its IPv4-mapped form. Catches a copy that copies the
    set, which would let a host's newly learned address through, and a mapped
    peer address that leaves its IPv4 form admitted."""
    var rule = AddressRule(List[Address]())
    var held = rule.copy()
    assert_true(held.admits(_ip("10.1.2.3")))
    rule.add_cluster_address(_ip("10.1.2.3"))
    rule.add_cluster_address(_ip("::ffff:10.1.2.5"))
    assert_false(held.admits(_ip("10.1.2.3")))
    assert_true(held.admits(_ip("10.1.2.4")))
    assert_false(held.admits(_ip("10.1.2.5")))
    # The same set seen from the original, and an address added through the copy.
    held.add_cluster_address(_ip("10.1.2.4"))
    assert_false(rule.admits(_ip("10.1.2.4")))


def test_the_test_rule_admits_loopback_and_nothing_more() raises:
    """Asserts that the tests' rule admits `127.0.0.1`, `127.9.9.9` and `::1`,
    and still denies the metadata address, an IPv4-mapped loopback address, and
    a cluster address; and that the production rule denies loopback. Catches a
    test rule that admits everything, and a production rule that admits
    loopback."""
    var cluster: List[Address] = [_ip("10.0.0.5")]
    var rule = AddressRule(cluster^).admit_loopback()
    var admitted: List[String] = ["127.0.0.1", "127.9.9.9", "::1"]
    assert_equal(_wrong(rule, admitted, True), "")
    var denied: List[String] = [
        "169.254.169.254",
        "::ffff:127.0.0.1",
        "10.0.0.5",
    ]
    assert_equal(_wrong(rule, denied, False), "")
    assert_false(AddressRule(List[Address]()).admits(_ip("127.0.0.1")))


def test_a_loopback_rule_keeps_the_clusters_denials_and_the_copies_sharing() raises:
    """Asserts that a copy of a loopback-admitting rule shares the cluster set
    with the rule it came from, so an address learned later is denied by both,
    and that loopback is admitted by both. Catches `admit_loopback` returning a
    rule with a set of its own."""
    var base = AddressRule(List[Address]())
    var test_rule = base.copy().admit_loopback()
    base.add_cluster_address(_ip("10.9.9.9"))
    assert_false(test_rule.admits(_ip("10.9.9.9")))
    assert_true(test_rule.admits(_ip("127.0.0.1")))
    assert_false(base.admits(_ip("127.0.0.1")))


def main() raises:
    test_the_address_rule_refuses_each_denied_range()
    test_a_cluster_address_learned_later_is_denied_by_every_copy()
    test_the_test_rule_admits_loopback_and_nothing_more()
    test_a_loopback_rule_keeps_the_clusters_denials_and_the_copies_sharing()
    print("test_address_rule: PASS")
