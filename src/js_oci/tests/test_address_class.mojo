# =============================================================================
# test_address_class.mojo: which addresses a registry request may reach: the
# class of an IPv4 or IPv6 address, and the name each class gives in an error.
#
# The ported tests of crates/js-oci/src/policy.rs
# (`the_refused_ranges_are_exactly_the_non_public_ones`,
# `ipv6_forms_of_ipv4_addresses_are_judged_by_the_ipv4_address`,
# `the_hardened_ranges_are_refused_with_their_public_neighbours`,
# `every_class_names_itself`). The classifier is written here, not komira's
# `classify_address`, which has no IPv6 (README, "What differs from the Rust
# crate"), so the IPv6 cases are kept.
#
# Differences from the Rust tests: an address is spelled as text and read by
# `IpAddress.parse` (Rust's `IpAddr` parser), `classify` answers an `Optional`
# class, and a class is compared by the name it prints (`AddressClass.name()`),
# which `every_class_names_itself` pins.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import AddressClass, IpAddress, classify


def _class(text: String) raises -> String:
    """The name of the class of the address `text` spells, or `public`."""
    var ip = IpAddress.parse(text)
    if not ip:
        raise Error("not an address: " + text)
    var class = classify(ip.value())
    if not class:
        return String("public")
    return class.value().name()


def _pair(text: String, want: String) -> Tuple[String, String]:
    return (text, want)


def test_the_refused_ranges_are_exactly_the_non_public_ones() raises:
    var refused = List[Tuple[String, String]]()
    refused.append(_pair("127.0.0.1", "loopback"))
    refused.append(_pair("127.255.255.254", "loopback"))
    refused.append(_pair("::1", "loopback"))
    refused.append(_pair("169.254.0.1", "link-local"))
    refused.append(_pair("169.254.169.253", "link-local"))
    refused.append(_pair("169.254.169.255", "link-local"))
    refused.append(_pair("169.254.169.254", "cloud-metadata"))
    refused.append(_pair("100.100.100.200", "cloud-metadata"))
    refused.append(_pair("::ffff:100.100.100.200", "cloud-metadata"))
    refused.append(_pair("100.100.100.199", "shared-range"))
    refused.append(_pair("100.100.100.201", "shared-range"))
    refused.append(_pair("100.100.101.200", "shared-range"))
    refused.append(_pair("fe80::1", "link-local"))
    refused.append(_pair("febf::1", "link-local"))
    refused.append(_pair("10.0.0.1", "private"))
    refused.append(_pair("172.16.0.1", "private"))
    refused.append(_pair("172.31.255.255", "private"))
    refused.append(_pair("192.168.1.1", "private"))
    refused.append(_pair("100.64.0.1", "shared-range"))
    refused.append(_pair("100.127.255.255", "shared-range"))
    refused.append(_pair("fc00::1", "unique-local"))
    refused.append(_pair("fd12:3456::1", "unique-local"))
    refused.append(_pair("0.0.0.0", "unspecified"))
    refused.append(_pair("0.1.2.3", "unspecified"))
    refused.append(_pair("::", "unspecified"))
    refused.append(_pair("224.0.0.1", "multicast or reserved"))
    refused.append(_pair("240.0.0.1", "multicast or reserved"))
    refused.append(_pair("255.255.255.255", "multicast or reserved"))
    refused.append(_pair("ff02::1", "multicast or reserved"))
    for pair in refused:
        assert_equal(_class(pair[0]), pair[1], pair[0])
    var public = List[String]()
    public.append("8.8.8.8")
    public.append("1.1.1.1")
    public.append("100.63.255.255")
    public.append("100.128.0.1")
    public.append("172.15.255.255")
    public.append("172.32.0.1")
    public.append("223.255.255.255")
    public.append("2606:4700:4700::1111")
    public.append("2001:db8::1")
    public.append("fe00::1")
    public.append("fb00::1")
    for text in public:
        assert_equal(_class(text), "public", text)


def test_ipv6_forms_of_ipv4_addresses_are_judged_by_the_ipv4_address() raises:
    var judged = List[Tuple[String, String]]()
    judged.append(_pair("::ffff:127.0.0.1", "loopback"))
    judged.append(_pair("::ffff:10.1.2.3", "private"))
    judged.append(_pair("::ffff:169.254.169.254", "cloud-metadata"))
    judged.append(_pair("::ffff:100.64.0.1", "shared-range"))
    judged.append(_pair("::ffff:0.0.0.0", "unspecified"))
    judged.append(_pair("::10.1.2.3", "private"))
    judged.append(_pair("64:ff9b::7f00:1", "loopback"))
    judged.append(_pair("64:ff9b::a00:1", "private"))
    for pair in judged:
        assert_equal(_class(pair[0]), pair[1], pair[0])
    var public = List[String]()
    public.append("::ffff:8.8.8.8")
    public.append("64:ff9b::808:808")
    public.append("::8.8.8.8")
    # Not NAT64: the prefix differs in one segment each.
    public.append("65:ff9b::7f00:1")
    public.append("64:ff9a::7f00:1")
    public.append("64:ff9b:0:0:1::7f00:1")
    for text in public:
        assert_equal(_class(text), "public", text)


def test_the_hardened_ranges_are_refused_with_their_public_neighbours() raises:
    var reserved = "multicast or reserved"
    var cases = List[Tuple[String, String]]()
    cases.append(_pair("168.63.129.16", "cloud-metadata"))
    cases.append(_pair("169.254.169.254", "cloud-metadata"))
    cases.append(_pair("fd00:ec2::254", "cloud-metadata"))
    cases.append(_pair("::ffff:168.63.129.16", "cloud-metadata"))
    cases.append(_pair("64:ff9b::a83f:8110", "cloud-metadata"))
    cases.append(_pair("2002:a83f:8110::1", "cloud-metadata"))
    cases.append(_pair("198.18.0.0", reserved))
    cases.append(_pair("198.19.255.255", reserved))
    cases.append(_pair("192.0.0.0", reserved))
    cases.append(_pair("192.0.0.255", reserved))
    cases.append(_pair("64:ff9b:1::", reserved))
    cases.append(_pair("64:ff9b:1:ffff:ffff:ffff:ffff:ffff", reserved))
    cases.append(_pair("fec0::", "site-local"))
    cases.append(_pair("feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "site-local"))
    cases.append(_pair("2002::", "unspecified"))
    cases.append(_pair("2002:7f00:1::1", "loopback"))
    cases.append(_pair("2002:a00:1::1", "private"))
    cases.append(_pair("2002:ac1f:ffff::1", "private"))
    cases.append(_pair("2002:ffff:ffff::1", reserved))
    cases.append(_pair("2001:0:4136:e378:8000:63bf:80ff:fffe", "loopback"))
    cases.append(_pair("2001:0:1:2:3:4:f5ff:fffe", "private"))
    cases.append(_pair("2001::ffff:ffff", "unspecified"))
    # The metadata address is exact: its neighbours are plain unique-local.
    cases.append(_pair("fd00:ec2::255", "unique-local"))
    cases.append(_pair("fd00:ec3::254", "unique-local"))
    for pair in cases:
        assert_equal(_class(pair[0]), pair[1], pair[0])
    var public = List[String]()
    public.append("168.63.129.15")
    public.append("168.63.129.17")
    public.append("168.63.128.16")
    public.append("169.253.255.255")
    public.append("198.17.255.255")
    public.append("198.20.0.0")
    public.append("192.0.1.0")
    public.append("191.255.255.255")
    public.append("64:ff9b:2::1")
    public.append("64:ff9b:0:1::1")
    public.append("fe7f:ffff::1")
    public.append("2001:ffff::1")
    public.append("2001:1::7f00:1")
    public.append("2003::1")
    public.append("2002:808:808::1")
    public.append("2001:0:1:2:3:4:f7f7:f7f7")
    for text in public:
        assert_equal(_class(text), "public", text)


def test_every_class_names_itself() raises:
    assert_equal(AddressClass.LOOPBACK.name(), "loopback")
    assert_equal(AddressClass.LINK_LOCAL.name(), "link-local")
    assert_equal(AddressClass.METADATA.name(), "cloud-metadata")
    assert_equal(AddressClass.PRIVATE.name(), "private")
    assert_equal(AddressClass.SHARED.name(), "shared-range")
    assert_equal(AddressClass.UNIQUE_LOCAL.name(), "unique-local")
    assert_equal(AddressClass.SITE_LOCAL.name(), "site-local")
    assert_equal(AddressClass.UNSPECIFIED.name(), "unspecified")
    assert_equal(AddressClass.RESERVED.name(), "multicast or reserved")
    assert_true(AddressClass.LOOPBACK == AddressClass.LOOPBACK)
    assert_false(AddressClass.LOOPBACK == AddressClass.PRIVATE)


def test_an_address_prints_as_the_rust_standard_library_prints_it() raises:
    assert_equal(String(IpAddress.parse("127.0.0.1").value()), "127.0.0.1")
    assert_equal(String(IpAddress.parse("::1").value()), "::1")
    assert_equal(String(IpAddress.parse("fd00:ec2:0:0:0:0:0:254").value()), "fd00:ec2::254")
    assert_equal(String(IpAddress.parse("::ffff:10.1.2.3").value()), "::ffff:10.1.2.3")
    var bad = List[String]()
    bad.append("")
    bad.append("1.2.3")
    bad.append("1.2.3.256")
    bad.append("1.2.3.4.5")
    bad.append(":::")
    bad.append("1::2::3")
    bad.append("12345::")
    bad.append("g::")
    bad.append("host.example")
    for text in bad:
        assert_false(Bool(IpAddress.parse(text)), text)


def main() raises:
    test_the_refused_ranges_are_exactly_the_non_public_ones()
    test_ipv6_forms_of_ipv4_addresses_are_judged_by_the_ipv4_address()
    test_the_hardened_ranges_are_refused_with_their_public_neighbours()
    test_every_class_names_itself()
    test_an_address_prints_as_the_rust_standard_library_prints_it()
    print("test_address_class: PASS")
