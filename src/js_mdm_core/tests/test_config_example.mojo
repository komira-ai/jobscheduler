# =============================================================================
# test_config_example.mojo: the documented example, the defaults and the keys that are set
# away from them.
#
# Ports these tests of crates/js-mdm-core/tests/config.rs, in its order:
# the_example_documents_every_key_and_parses_into_its_fields,
# the_defaults_are_the_values_the_example_documents,
# the_derived_defaults_follow_the_prefix_and_the_organisation and
# every_new_key_can_be_set_away_from_its_default. The file is `config.example`, which BUCK
# stages as `golden/config.example`.
#
# Tests with no Rust counterpart: the_keys_are_the_closed_list_of_the_crate (the list the
# example is compared with is held to its length and its first and last keys) and
# a_default_skip_list_is_the_eighteen_panes.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_mdm_core import DEFAULT_UNIT_PREFIX, MdmConfig, default_skip_items, keys
from js_mdm_core.testing import config, example_keys, minimal


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_the_example_documents_every_key_and_parses_into_its_fields() raises:
    _same(example_keys(), keys())
    var c = config()
    assert_equal(c.dns_name, "mdm.example.com")
    assert_equal(String(c.bind), "10.0.0.10")
    assert_equal(String(c.lan.addr), "10.0.0.0")
    assert_equal(c.lan.bits, UInt8(24))
    assert_equal(String(c.lan), "10.0.0.0/24")
    assert_equal(c.user, "js-mdm")
    assert_equal(c.state.as_str(), "/var/lib/js-mdm")
    assert_equal(c.etc.as_str(), "/etc/js-mdm")
    assert_equal(c.bin.as_str(), "/opt/js-mdm/bin")
    assert_equal(c.nanohub_port, UInt16(9004))
    assert_equal(c.scep_port, UInt16(9005))
    assert_equal(c.dep_port, UInt16(9001))
    assert_equal(c.memory_max, "1G")
    assert_equal(c.cpu_quota, "100%")
    assert_equal(c.tasks_max, "256")
    assert_equal(c.unit_prefix, "js-mdm")
    assert_equal(c.slice, "js-mdm.slice")
    assert_equal(c.dep_name, "example")
    assert_equal(c.org, "Example")
    assert_equal(c.profile_id, "com.example.mdm")
    assert_equal(c.profile_display_name, "Example MDM")
    assert_equal(c.ade.profile_name, "Example MDM")
    assert_equal(c.ade.org_magic, "js-mdm")
    assert_equal(c.ade.language, "en")
    assert_equal(c.ade.region, "US")
    _same(c.ade.skip_items, default_skip_items())
    assert_equal(c.scep_ca.common_name, "Example MDM SCEP CA")
    assert_equal(c.scep_ca.organizational_unit, "js-mdm")
    assert_equal(c.scep_ca.years, UInt32(10))
    assert_equal(c.dep_cert.common_name, "js-mdm")
    assert_equal(c.dep_cert.days, UInt32(7))
    assert_equal(c.signature_namespace, "js-mdm-erase")


def test_the_defaults_are_the_values_the_example_documents() raises:
    var defaulted = MdmConfig.parse(minimal())
    assert_true(defaulted == config())


def test_the_derived_defaults_follow_the_prefix_and_the_organisation() raises:
    var text = minimal().replace("MDM_ORG=Example\n", "") + "MDM_UNIT_PREFIX=acme-mdm\nMDM_ORG=Acme Labs\n"
    var c = MdmConfig.parse(text)
    assert_equal(c.unit_prefix, "acme-mdm")
    assert_equal(c.slice, "acme-mdm.slice")
    assert_equal(c.profile_display_name, "Acme Labs MDM")
    assert_equal(c.ade.profile_name, "Acme Labs MDM")
    assert_equal(c.ade.org_magic, "acme-mdm")
    assert_equal(c.scep_ca.common_name, "Acme Labs MDM SCEP CA")
    assert_equal(c.scep_ca.organizational_unit, "acme-mdm")
    assert_equal(c.dep_cert.common_name, "acme-mdm")
    assert_equal(c.signature_namespace, "acme-mdm-erase")


def test_every_new_key_can_be_set_away_from_its_default() raises:
    var text = minimal()
    var lines: List[String] = [
        "MDM_UNIT_PREFIX=site-a",
        "MDM_SLICE=site-a-b.slice",
        "MDM_PROFILE_DISPLAY_NAME=Site A Macs",
        "MDM_ADE_PROFILE_NAME=Site A enrollment",
        "MDM_ADE_ORG_MAGIC=site.a_1",
        'MDM_ADE_SKIP_ITEMS="Siri  TOS"',
        "MDM_LANGUAGE=de",
        "MDM_REGION=DE",
        "MDM_SCEP_CA_CN=Site A CA",
        "MDM_SCEP_CA_OU=Site A OU",
        "MDM_SCEP_CA_YEARS=30",
        "MDM_DEP_CERT_CN=site-a.cert",
        "MDM_DEP_CERT_DAYS=365",
        "MDM_SIGNATURE_NAMESPACE=site.a-erase",
    ]
    for i in range(len(lines)):
        text += lines[i] + "\n"
    var c = MdmConfig.parse(text)
    assert_equal(c.unit_prefix, "site-a")
    assert_equal(c.slice, "site-a-b.slice")
    assert_equal(c.profile_display_name, "Site A Macs")
    assert_equal(c.ade.profile_name, "Site A enrollment")
    assert_equal(c.ade.org_magic, "site.a_1")
    _same(c.ade.skip_items, ["Siri", "TOS"])
    assert_equal(c.ade.language, "de")
    assert_equal(c.ade.region, "DE")
    assert_equal(c.scep_ca.common_name, "Site A CA")
    assert_equal(c.scep_ca.organizational_unit, "Site A OU")
    assert_equal(c.scep_ca.years, UInt32(30))
    assert_equal(c.dep_cert.common_name, "site-a.cert")
    assert_equal(c.dep_cert.days, UInt32(365))
    assert_equal(c.signature_namespace, "site.a-erase")


def test_the_keys_are_the_closed_list_of_the_crate() raises:
    var list = keys()
    assert_equal(len(list), 38)
    assert_equal(list[0], "MDM_DNS_NAME")
    assert_equal(list[len(list) - 1], "MDM_ERASE_MAX_AGE")
    assert_equal(DEFAULT_UNIT_PREFIX, "js-mdm")


def test_a_default_skip_list_is_the_eighteen_panes() raises:
    var list = default_skip_items()
    assert_equal(len(list), 18)
    for i in range(len(list)):
        assert_true(list[i].byte_length() > 0)
        assert_true(list[i].find(" ").or_else(-1) < 0)


def main() raises:
    test_the_example_documents_every_key_and_parses_into_its_fields()
    test_the_defaults_are_the_values_the_example_documents()
    test_the_derived_defaults_follow_the_prefix_and_the_organisation()
    test_every_new_key_can_be_set_away_from_its_default()
    test_the_keys_are_the_closed_list_of_the_crate()
    test_a_default_skip_list_is_the_eighteen_panes()
    print("test_config_example: PASS")
