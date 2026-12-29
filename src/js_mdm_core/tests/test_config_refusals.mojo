# =============================================================================
# test_config_refusals.mojo: every refusal of a setting, with the key it names and why.
#
# Ports these tests of crates/js-mdm-core/tests/config.rs, in its order:
# a_bad_setting_is_refused_naming_its_key (the whole table of 102 rows),
# refusals_say_which_key_and_why, a_missing_required_key_or_an_empty_value_is_refused and
# unknown_and_repeated_keys_are_refused. The file is `config.example`, which BUCK stages
# as `golden/config.example`.
#
# Tests with no Rust counterpart: a_refusal_is_the_error_of_the_settings_or_of_a_key (the
# two kinds of `ConfigError` and their messages) and a_value_with_a_unicode_control_character_is_refused
# (the C1 block, which `char::is_control` includes) and
# test_skipped_panes_are_split_at_unicode_white_space.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import ConfigError, MdmConfig, SettingsError
from js_mdm_core.testing import example, required_keys, with_, without


def _rep(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _refusal(text: String) raises -> String:
    """The message `MdmConfig.parse` refuses `text` with; fails the test when it is accepted."""
    try:
        _ = MdmConfig.parse(text)
    except e:
        return String(e)
    raise Error("accepted a bad setting")


def _row(mut keys: List[String], mut values: List[String], key: String, value: String):
    keys.append(key)
    values.append(value)


def test_a_bad_setting_is_refused_naming_its_key() raises:
    var keys = List[String]()
    var values = List[String]()
    _row(keys, values, "MDM_DNS_NAME", "MDM.example.com")
    _row(keys, values, "MDM_DNS_NAME", "localhost")
    _row(keys, values, "MDM_DNS_NAME", "-a.example.com")
    _row(keys, values, "MDM_DNS_NAME", "a-.example.com")
    _row(keys, values, "MDM_DNS_NAME", "a..com")
    _row(keys, values, "MDM_DNS_NAME", "a_b.example.com")
    _row(keys, values, "MDM_BIND", "0.0.0.0")
    _row(keys, values, "MDM_BIND", "127.0.0.1")
    _row(keys, values, "MDM_BIND", "8.8.4.4")
    _row(keys, values, "MDM_BIND", "not-an-address")
    _row(keys, values, "MDM_BIND", "10.2.0.1")
    _row(keys, values, "MDM_LAN_CIDR", "10.0.0.0/7")
    _row(keys, values, "MDM_LAN_CIDR", "10.0.0.0/31")
    _row(keys, values, "MDM_LAN_CIDR", "10.0.0.0/99")
    _row(keys, values, "MDM_LAN_CIDR", "10.0.0.0/x")
    _row(keys, values, "MDM_LAN_CIDR", "10.0.0.0")
    _row(keys, values, "MDM_LAN_CIDR", "8.8.4.0/24")
    _row(keys, values, "MDM_USER", "Js")
    _row(keys, values, "MDM_USER", "1js")
    _row(keys, values, "MDM_USER", "js mdm")
    _row(keys, values, "MDM_USER", _rep("a", 32))
    _row(keys, values, "MDM_STATE", "/var/lib/js mdm")
    _row(keys, values, "MDM_ETC", "etc/js-mdm")
    _row(keys, values, "MDM_BIN", "/opt/../bin")
    _row(keys, values, "MDM_NANOHUB_PORT", "0")
    _row(keys, values, "MDM_SCEP_PORT", "65536")
    _row(keys, values, "MDM_DEP_PORT", "x")
    _row(keys, values, "MDM_MEMORY_MAX", "1T")
    _row(keys, values, "MDM_MEMORY_MAX", "G")
    _row(keys, values, "MDM_MEMORY_MAX", "01G")
    _row(keys, values, "MDM_CPU_QUOTA", "100")
    _row(keys, values, "MDM_CPU_QUOTA", "1x%")
    _row(keys, values, "MDM_TASKS_MAX", "0")
    _row(keys, values, "MDM_TASKS_MAX", "25%")
    _row(keys, values, "MDM_UNIT_PREFIX", "Js-mdm")
    _row(keys, values, "MDM_UNIT_PREFIX", "1js")
    _row(keys, values, "MDM_UNIT_PREFIX", "js_mdm")
    _row(keys, values, "MDM_UNIT_PREFIX", "js-")
    _row(keys, values, "MDM_UNIT_PREFIX", "js--mdm")
    _row(keys, values, "MDM_SLICE", "a--b.slice")
    _row(keys, values, "MDM_SLICE", "system.slice")
    _row(keys, values, "MDM_SLICE", "user.slice")
    _row(keys, values, "MDM_SLICE", "machine.slice")
    _row(keys, values, "MDM_SLICE", "init.slice")
    _row(keys, values, "MDM_SLICE", "system-js.slice")
    _row(keys, values, "MDM_SLICE", "-.slice")
    _row(keys, values, "MDM_SLICE", "other.slice")
    _row(keys, values, "MDM_SLICE", "js-mdmx.slice")
    _row(keys, values, "MDM_USER", "root")
    _row(keys, values, "MDM_USER", "toor")
    _row(keys, values, "MDM_LAN_CIDR", "192.168.0.0/8")
    _row(keys, values, "MDM_LAN_CIDR", "172.16.0.0/8")
    _row(keys, values, "MDM_LAN_CIDR", "172.16.0.0/11")
    _row(keys, values, "MDM_LAN_CIDR", "10.0.0.0/7")
    _row(keys, values, "MDM_DEP_NAME", "-h")
    _row(keys, values, "MDM_DEP_NAME", "-")
    _row(keys, values, "MDM_DEP_NAME", ".")
    _row(keys, values, "MDM_DEP_NAME", "..")
    _row(keys, values, "MDM_DEP_CERT_CN", "-x")
    _row(keys, values, "MDM_DEP_CERT_CN", ".x")
    _row(keys, values, "MDM_ADE_ORG_MAGIC", "-x")
    _row(keys, values, "MDM_ADE_ORG_MAGIC", ".x")
    _row(keys, values, "MDM_SIGNATURE_NAMESPACE", "-x")
    _row(keys, values, "MDM_SIGNATURE_NAMESPACE", ".x")
    _row(keys, values, "MDM_SLICE", "a-.slice")
    _row(keys, values, "MDM_UNIT_PREFIX", _rep("a", 41))
    _row(keys, values, "MDM_SLICE", "js-mdm")
    _row(keys, values, "MDM_SLICE", ".slice")
    _row(keys, values, "MDM_SLICE", "-js.slice")
    _row(keys, values, "MDM_SLICE", "Js.slice")
    _row(keys, values, "MDM_SLICE", "js mdm.slice")
    _row(keys, values, "MDM_DEP_NAME", "a b")
    _row(keys, values, "MDM_DEP_NAME", "a%n")
    _row(keys, values, "MDM_ORG", "a" + chr(7) + "b")
    _row(keys, values, "MDM_ORG", "")
    _row(keys, values, "MDM_PROFILE_ID", "Com.Example")
    _row(keys, values, "MDM_PROFILE_ID", "js-mdm")
    _row(keys, values, "MDM_PROFILE_DISPLAY_NAME", "a" + chr(7) + "b")
    _row(keys, values, "MDM_PROFILE_DISPLAY_NAME", "")
    _row(keys, values, "MDM_ADE_PROFILE_NAME", "a" + chr(7) + "b")
    _row(keys, values, "MDM_ADE_ORG_MAGIC", "a b")
    _row(keys, values, "MDM_ADE_ORG_MAGIC", "a/b")
    _row(keys, values, "MDM_ADE_SKIP_ITEMS", "   ")
    _row(keys, values, "MDM_ADE_SKIP_ITEMS", "Siri Sk-ip")
    _row(keys, values, "MDM_LANGUAGE", "EN")
    _row(keys, values, "MDM_LANGUAGE", "e")
    _row(keys, values, "MDM_LANGUAGE", "eng")
    _row(keys, values, "MDM_LANGUAGE", "e1")
    _row(keys, values, "MDM_REGION", "us")
    _row(keys, values, "MDM_REGION", "U")
    _row(keys, values, "MDM_REGION", "USA")
    _row(keys, values, "MDM_SCEP_CA_CN", "a" + chr(7) + "b")
    _row(keys, values, "MDM_SCEP_CA_OU", "a" + chr(7) + "b")
    _row(keys, values, "MDM_SCEP_CA_YEARS", "0")
    _row(keys, values, "MDM_SCEP_CA_YEARS", "31")
    _row(keys, values, "MDM_SCEP_CA_YEARS", "x")
    _row(keys, values, "MDM_SCEP_CA_YEARS", "-1")
    _row(keys, values, "MDM_DEP_CERT_CN", "a&b")
    _row(keys, values, "MDM_DEP_CERT_CN", "a b")
    _row(keys, values, "MDM_DEP_CERT_DAYS", "0")
    _row(keys, values, "MDM_DEP_CERT_DAYS", "366")
    _row(keys, values, "MDM_SIGNATURE_NAMESPACE", "a b")
    assert_equal(len(keys), 102)
    for i in range(len(keys)):
        var got = _refusal(with_(keys[i], values[i]))
        assert_true(got.startswith(keys[i]), keys[i] + "=" + values[i] + ": " + got)
        assert_true(got.startswith(keys[i] + "=" + values[i]) or values[i] == "", keys[i] + "=" + values[i] + ": " + got)


def test_refusals_say_which_key_and_why() raises:
    assert_equal(
        _refusal(with_("MDM_BIND", "10.2.0.1")),
        "MDM_BIND=10.2.0.1: not inside MDM_LAN_CIDR (a container bridge's or another network's address?)",
    )
    assert_equal(
        _refusal(with_("MDM_SCEP_CA_YEARS", "31")),
        "MDM_SCEP_CA_YEARS=31: not a whole number in the allowed range",
    )
    assert_equal(
        _refusal(with_("MDM_SLICE", "js-mdm")),
        "MDM_SLICE=js-mdm: not a slice name: lower-case letters, digits and - from a letter, then .slice",
    )
    assert_equal(_refusal(without("MDM_DNS_NAME")), "MDM_DNS_NAME is not set (settings file)")


def test_a_missing_required_key_or_an_empty_value_is_refused() raises:
    var required = required_keys()
    assert_equal(len(required), 16)
    for i in range(len(required)):
        var key = required[i]
        assert_equal(_refusal(without(key)), key + " is not set (settings file)")
        assert_equal(_refusal(with_(key, "")), key + " is not set (settings file)")
    var defaulted: List[String] = ["MDM_UNIT_PREFIX", "MDM_SLICE", "MDM_ADE_ORG_MAGIC", "MDM_SCEP_CA_YEARS", "MDM_LANGUAGE"]
    for i in range(len(defaulted)):
        assert_equal(_refusal(with_(defaulted[i], "")), defaulted[i] + " is not set (settings file)")


def test_unknown_and_repeated_keys_are_refused() raises:
    var unknown = example() + "MDM_ORGS=x\n"
    var is_unknown = False
    try:
        _ = MdmConfig.parse(unknown)
    except e:
        is_unknown = e.is_settings() and e.settings_error().is_unknown()
    assert_true(is_unknown)
    var repeated = example() + "MDM_ORG=x\n"
    var is_repeated = False
    try:
        _ = MdmConfig.parse(repeated)
    except e:
        is_repeated = e.is_settings() and e.settings_error().is_repeated()
    assert_true(is_repeated)


def test_a_refusal_is_the_error_of_the_settings_or_of_a_key() raises:
    var settings = ConfigError.settings(SettingsError.missing("MDM_ORG"))
    assert_true(settings.is_settings())
    assert_equal(String(settings), "MDM_ORG is not set (settings file)")
    var bad = ConfigError.bad("BIND", "10.2.0.1", "not inside MDM_LAN_CIDR")
    assert_false(bad.is_settings())
    assert_equal(String(bad), "MDM_BIND=10.2.0.1: not inside MDM_LAN_CIDR")
    assert_true(bad == ConfigError.bad("BIND", "10.2.0.1", "not inside MDM_LAN_CIDR"))
    assert_false(bad == settings)


def test_a_value_with_a_unicode_control_character_is_refused() raises:
    var keys: List[String] = ["MDM_ORG", "MDM_PROFILE_DISPLAY_NAME", "MDM_SCEP_CA_CN"]
    var controls: List[Int] = [0x01, 0x1F, 0x7F, 0x80, 0x9F]
    for i in range(len(keys)):
        for j in range(len(controls)):
            var got = _refusal(with_(keys[i], "a" + chr(controls[j]) + "b"))
            assert_true(got.startswith(keys[i] + "="), keys[i])
    assert_equal(MdmConfig.parse(with_("MDM_ORG", "caf\u00e9 \u00a0 \u2603")).org, "caf\u00e9 \u00a0 \u2603")


def test_skipped_panes_are_split_at_unicode_white_space() raises:
    # No Rust counterpart: Rust's `split_whitespace` splits at every Unicode White_Space character.
    var sep: List[Int] = [32, 9, 0x85, 0xA0, 0x2003, 0x3000]
    for i in range(len(sep)):
        var c = MdmConfig.parse(with_("MDM_ADE_SKIP_ITEMS", "Siri" + chr(sep[i]) + "TOS"))
        assert_equal(len(c.ade.skip_items), 2)
        assert_equal(c.ade.skip_items[0], "Siri")
        assert_equal(c.ade.skip_items[1], "TOS")
    var inside: List[Int] = [0x200B, 0x180E, 0xFEFF]
    for i in range(len(inside)):
        var got = _refusal(with_("MDM_ADE_SKIP_ITEMS", "Siri" + chr(inside[i]) + "TOS"))
        assert_true(got.startswith("MDM_ADE_SKIP_ITEMS="), got)


def main() raises:
    test_a_bad_setting_is_refused_naming_its_key()
    test_refusals_say_which_key_and_why()
    test_a_missing_required_key_or_an_empty_value_is_refused()
    test_unknown_and_repeated_keys_are_refused()
    test_a_refusal_is_the_error_of_the_settings_or_of_a_key()
    test_a_value_with_a_unicode_control_character_is_refused()
    test_skipped_panes_are_split_at_unicode_white_space()
    print("test_config_refusals: PASS")
