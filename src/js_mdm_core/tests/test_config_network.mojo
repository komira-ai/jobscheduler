# =============================================================================
# test_config_network.mojo: the networks, names and directories of the settings.
#
# Ports these tests of crates/js-mdm-core/tests/config.rs, in its order:
# an_address_is_inside_a_network_by_its_prefix_bits,
# names_with_hyphens_digits_and_underscores_are_taken,
# directories_that_equal_nest_or_surround_each_other_are_refused,
# a_network_of_zero_or_thirty_two_bits_does_not_overflow and
# a_lan_network_stays_inside_its_private_block. The file is `config.example`, which BUCK
# stages as `golden/config.example`.
#
# Tests with no Rust counterpart: a_network_text_is_an_address_a_slash_and_a_prefix (the
# reader of `10.0.0.0/24`) and a_bind_address_must_be_a_private_address_of_the_lan.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import Cidr, Ipv4, MdmConfig, lan_address
from js_mdm_core.testing import with_


def _refusal(text: String) raises -> String:
    try:
        _ = MdmConfig.parse(text)
    except e:
        return String(e)
    raise Error("accepted a bad setting")


def _ip(text: String) raises -> Ipv4:
    return Ipv4.parse(text).value()


def test_an_address_is_inside_a_network_by_its_prefix_bits() raises:
    var net = Cidr(Ipv4.new(10, 1, 0, 0), UInt8(24))
    assert_true(net.contains(Ipv4.new(10, 1, 0, 255)))
    assert_true(net.contains(Ipv4.new(10, 1, 0, 1)))
    assert_false(net.contains(Ipv4.new(10, 1, 1, 0)))
    var wide = Cidr(Ipv4.new(10, 0, 0, 0), UInt8(8))
    assert_true(wide.contains(Ipv4.new(10, 255, 0, 1)))
    var texts: List[String] = ["172.16.0.1", "172.31.255.1", "172.32.0.1", "192.168.0.1", "100.64.0.1"]
    var private: List[Bool] = [True, True, False, True, False]
    for i in range(len(texts)):
        assert_equal(Bool(lan_address(texts[i])), private[i], texts[i])


def test_names_with_hyphens_digits_and_underscores_are_taken() raises:
    var text = (
        with_("MDM_DNS_NAME", "mdm-1.example2.com")
        .replace("MDM_USER=js-mdm", "MDM_USER=_js_mdm-2")
        .replace("MDM_UNIT_PREFIX=js-mdm\n", "")
        .replace("MDM_SLICE=js-mdm.slice\n", "")
    ) + "MDM_UNIT_PREFIX=js-mdm-2\n"
    var c = MdmConfig.parse(text)
    assert_equal(c.dns_name, "mdm-1.example2.com")
    assert_equal(c.user, "_js_mdm-2")
    assert_equal(c.slice, "js-mdm-2.slice")


def test_directories_that_equal_nest_or_surround_each_other_are_refused() raises:
    var keys: List[String] = ["MDM_ETC", "MDM_ETC", "MDM_ETC", "MDM_BIN", "MDM_BIN", "MDM_BIN", "MDM_BIN", "MDM_STATE", "MDM_STATE"]
    var values: List[String] = [
        "/var/lib/js-mdm",
        "/var/lib/js-mdm/etc",
        "/var",
        "/var/lib/js-mdm",
        "/var/lib/js-mdm/bin",
        "/etc/js-mdm",
        "/etc/js-mdm/bin",
        "/opt",
        "/etc/js-mdm/state",
    ]
    var clashes: List[String] = ["MDM_ETC", "MDM_ETC", "MDM_ETC", "MDM_BIN", "MDM_BIN", "MDM_BIN", "MDM_BIN", "MDM_BIN", "MDM_ETC"]
    for i in range(len(keys)):
        var got = _refusal(with_(keys[i], values[i]))
        assert_true(got.startswith(clashes[i] + "="), keys[i] + "=" + values[i] + ": " + got)
        assert_true(got.find("equal to, inside or around MDM_").or_else(-1) >= 0, got)
    var c = MdmConfig.parse(with_("MDM_ETC", "/var/lib/js-mdm-etc"))
    assert_equal(c.etc.as_str(), "/var/lib/js-mdm-etc")


def test_a_network_of_zero_or_thirty_two_bits_does_not_overflow() raises:
    var any = Cidr(Ipv4.new(10, 0, 0, 0), UInt8(0))
    assert_true(any.contains(Ipv4.new(8, 8, 8, 8)))
    var one = Cidr(Ipv4.new(10, 0, 0, 7), UInt8(32))
    assert_true(one.contains(Ipv4.new(10, 0, 0, 7)))
    assert_false(one.contains(Ipv4.new(10, 0, 0, 8)))


def test_a_lan_network_stays_inside_its_private_block() raises:
    var binds: List[String] = ["10.0.0.10", "10.0.0.10", "172.16.0.5", "172.31.255.5", "172.20.1.5", "192.168.1.5", "192.168.1.5"]
    var nets: List[String] = ["10.0.0.0/8", "10.0.0.8/30", "172.16.0.0/12", "172.16.0.0/12", "172.20.0.0/16", "192.168.0.0/16", "192.168.1.0/24"]
    for i in range(len(binds)):
        var text = with_("MDM_BIND", binds[i]).replace("MDM_LAN_CIDR=10.0.0.0/24", "MDM_LAN_CIDR=" + nets[i])
        var c = MdmConfig.parse(text)
        assert_equal(String(c.lan), nets[i], binds[i] + " " + nets[i])


def test_a_network_text_is_an_address_a_slash_and_a_prefix() raises:
    var c = MdmConfig.parse(with_("MDM_LAN_CIDR", "10.0.0.8/30"))
    assert_equal(String(c.lan.addr), "10.0.0.8")
    assert_equal(c.lan.bits, UInt8(30))
    # A prefix is read as `u8::from_str` reads it: a plus sign and leading zeros are taken.
    assert_equal(String(MdmConfig.parse(with_("MDM_LAN_CIDR", "10.0.0.0/+24")).lan), "10.0.0.0/24")
    assert_equal(String(MdmConfig.parse(with_("MDM_LAN_CIDR", "10.0.0.0/024")).lan), "10.0.0.0/24")
    var bad: List[String] = ["10.0.0.0/", "/24", "10.0.0.0/24/1", "10.0.0/24", "10.0.0.0 /24", "10.0.0.0/-1", "10.0.0.0/256"]
    for i in range(len(bad)):
        var got = _refusal(with_("MDM_LAN_CIDR", bad[i]))
        assert_true(got.startswith("MDM_LAN_CIDR=" + bad[i]), got)
    assert_equal(String(Cidr(_ip("192.168.4.0"), UInt8(22))), "192.168.4.0/22")


def test_a_bind_address_must_be_a_private_address_of_the_lan() raises:
    var private: List[String] = ["10.0.0.10", "10.0.0.11", "10.0.0.254"]
    for i in range(len(private)):
        assert_equal(String(lan_address(private[i]).value()), private[i])
    var no: List[String] = ["", "10.0.0", "10.0.0.256", "010.0.0.1", "127.0.0.1", "0.0.0.0", "10.0.0.1 ", "[::1]"]
    for i in range(len(no)):
        assert_false(Bool(lan_address(no[i])), no[i])


def main() raises:
    test_an_address_is_inside_a_network_by_its_prefix_bits()
    test_names_with_hyphens_digits_and_underscores_are_taken()
    test_directories_that_equal_nest_or_surround_each_other_are_refused()
    test_a_network_of_zero_or_thirty_two_bits_does_not_overflow()
    test_a_lan_network_stays_inside_its_private_block()
    test_a_network_text_is_an_address_a_slash_and_a_prefix()
    test_a_bind_address_must_be_a_private_address_of_the_lan()
    print("test_config_network: PASS")
