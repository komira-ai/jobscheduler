# =============================================================================
# test_ade.mojo: the ADE profile, built from the settings, written as Apple takes it and
# read back with the checks that keep a device in the MDM.
#
# Ports these tests of crates/js-mdm-core/tests/profile.rs, in its order:
# an_ade_profile_a_device_could_leave_is_refused and
# the_ade_profile_is_built_from_the_settings_and_passes_its_own_checks. The golden is
# `ade_profile.json` of crates/js-mdm-core/tests/golden/example, which BUCK stages as
# `golden/example/ade_profile.json`; `config.example` is staged as `golden/config.example`.
#
# Differences from the Rust tests: the Rust test also reads the JSON back with serde
# (`serde_json::from_slice`); here `AdeProfile.parse` is the only reader, and the round trip
# is parse(to_json(p)) == p. `to_json` returns the text (UTF-8 bytes). The text of a JSON
# refusal is the package's own, as the Rust tests assert only the sentence before it.
#
# Tests with no Rust counterpart: a_profile_without_a_field_or_with_a_repeated_one_is_refused
# (serde refuses both; every field is required), a_string_is_written_as_serde_json_writes_it
# (the escapes of the writer the package carries, because komira's JSON writer is compact only),
# the_profile_is_pretty_json_in_field_order and a_profile_may_be_written_compact_or_spaced.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import AdeProfile, MdmConfig, ProfileError
from js_mdm_core.testing import config, golden, with_

comptime DNS = "mdm.example.com"


def _edited(replaced: String, by: String) raises -> String:
    var text = golden("example/ade_profile.json")
    assert_true(text.find(replaced).or_else(-1) >= 0, "the profile holds " + replaced)
    return text.replace(replaced, by)


def _refusal(text: String) raises -> ProfileError:
    try:
        _ = AdeProfile.parse(text, DNS)
    except e:
        return e^
    raise Error("accepted a profile a device could leave")


def test_an_ade_profile_a_device_could_leave_is_refused() raises:
    var removable = _edited('"is_mdm_removable": false', '"is_mdm_removable": true')
    assert_true(_refusal(removable) == ProfileError.removable())
    var unsupervised = _edited('"is_supervised": true', '"is_supervised": false')
    assert_true(_refusal(unsupervised) == ProfileError.not_supervised())
    var optional = _edited('"is_mandatory": true', '"is_mandatory": false')
    assert_true(_refusal(optional) == ProfileError.not_mandatory())
    var elsewhere = _edited("https://mdm.example.com/enroll", "https://mdm.example.org/enroll")
    assert_true(_refusal(elsewhere) == ProfileError.url("https://mdm.example.org/enroll", "https://mdm.example.com/enroll"))
    var replaced: List[String] = ['"is_mdm_removable"', '"is_supervised": true', "{"]
    var by: List[String] = ['"is_mdm_removeable"', '"is_supervised": "yes"', "["]
    for i in range(len(replaced)):
        assert_true(_refusal(_edited(replaced[i], by[i])).is_json(), replaced[i])
    assert_true(String(_refusal(_edited("{", "["))).find("not the JSON this kit reads").or_else(-1) >= 0)
    assert_true(String(_refusal(removable)).find("is_mdm_removable").or_else(-1) >= 0)
    assert_true(String(_refusal(unsupervised)).find("is_supervised").or_else(-1) >= 0)
    assert_true(String(_refusal(optional)).find("is_mandatory").or_else(-1) >= 0)
    assert_true(String(_refusal(_edited("https://mdm.example.com/enroll", "https://x/enroll"))).find("sends devices to").or_else(-1) >= 0)


def test_the_ade_profile_is_built_from_the_settings_and_passes_its_own_checks() raises:
    var c = config()
    var p = AdeProfile.from_config(c)
    var json = p.to_json()
    assert_equal(json, golden("example/ade_profile.json"))
    assert_equal(json, AdeProfile.from_config(c).to_json())
    assert_true(AdeProfile.parse(json, c.dns_name) == p)
    assert_true(json.endswith("}\n"))

    var custom = (
        with_("MDM_ADE_PROFILE_NAME", 'Site "A"')
        .replace("MDM_LANGUAGE=en", "MDM_LANGUAGE=fr")
        .replace("MDM_REGION=US", "MDM_REGION=CA")
        .replace("MDM_ADE_ORG_MAGIC=js-mdm", "MDM_ADE_ORG_MAGIC=site.a")
    )
    var c2 = MdmConfig.parse(custom)
    var q = AdeProfile.from_config(c2)
    assert_equal(q.profile_name, 'Site "A"')
    assert_equal(q.org_magic, "site.a")
    assert_equal(q.language, "fr")
    assert_equal(q.region, "CA")
    assert_true(q.is_supervised and q.is_mandatory and not q.is_mdm_removable)
    var text = q.to_json()
    assert_true(text.find('"profile_name": "Site \\"A\\""').or_else(-1) >= 0, text)
    assert_true(AdeProfile.parse(text, c2.dns_name) == q)


def test_a_profile_without_a_field_or_with_a_repeated_one_is_refused() raises:
    var without_region = _edited('  "region": "US",\n', "")
    assert_true(_refusal(without_region).is_json())
    var twice = _edited('  "region": "US",\n', '  "region": "US",\n  "region": "US",\n')
    assert_true(_refusal(twice).is_json())
    var wrong_type = _edited('"anchor_certs": []', '"anchor_certs": "none"')
    assert_true(_refusal(wrong_type).is_json())
    var wrong_item = _edited('"Siri"', "7")
    assert_true(_refusal(wrong_item).is_json())
    assert_true(_refusal("").is_json())
    assert_true(_refusal("null").is_json())
    assert_true(_refusal(golden("example/ade_profile.json") + "x").is_json())


def test_a_string_is_written_as_serde_json_writes_it() raises:
    var p = AdeProfile.from_config(config())
    p.profile_name = 'q"b\\s/ n\nt\tr\rbs' + chr(8) + "ff" + chr(12) + "nul" + chr(0) + "us" + chr(0x1F) + "del" + chr(0x7F) + "\u00e9\u2028"
    var text = p.to_json()
    var line = '  "profile_name": "q\\"b\\\\s/ n\\nt\\tr\\rbs\\bff\\fnul\\u0000us\\u001fdel' + chr(0x7F) + '\u00e9\u2028",\n'
    assert_true(text.find(line).or_else(-1) >= 0, text)
    assert_true(AdeProfile.parse(text, DNS) == p)


def test_the_profile_is_pretty_json_in_field_order() raises:
    var text = AdeProfile.from_config(config()).to_json()
    var names: List[String] = [
        "profile_name",
        "url",
        "is_supervised",
        "is_mandatory",
        "is_mdm_removable",
        "await_device_configured",
        "auto_advance_setup",
        "org_magic",
        "language",
        "region",
        "anchor_certs",
        "skip_setup_items",
    ]
    var last = -1
    for i in range(len(names)):
        var at = text.find('\n  "' + names[i] + '": ').or_else(-1)
        assert_true(at > last, names[i])
        last = at
    assert_true(text.startswith('{\n  "profile_name"'))
    assert_true(text.find('"anchor_certs": [],\n').or_else(-1) >= 0)
    assert_true(text.find('"skip_setup_items": [\n    "Accessibility",\n').or_else(-1) >= 0)
    assert_true(text.endswith('    "Wallpaper"\n  ]\n}\n'))
    var empty = AdeProfile.from_config(config())
    empty.skip_setup_items = List[String]()
    assert_true(empty.to_json().endswith('"skip_setup_items": []\n}\n'))


def test_a_profile_may_be_written_compact_or_spaced() raises:
    var p = AdeProfile.from_config(config())
    var compact = golden("example/ade_profile.json").replace("\n  ", "").replace(": ", ":").replace("\n", "")
    assert_false(compact.find("\n").or_else(-1) >= 0)
    assert_true(AdeProfile.parse(compact, DNS) == p)
    var spaced = golden("example/ade_profile.json").replace(",\n", " ,\n\t\t")
    assert_true(AdeProfile.parse(spaced, DNS) == p)


def main() raises:
    test_an_ade_profile_a_device_could_leave_is_refused()
    test_the_ade_profile_is_built_from_the_settings_and_passes_its_own_checks()
    test_a_profile_without_a_field_or_with_a_repeated_one_is_refused()
    test_a_string_is_written_as_serde_json_writes_it()
    test_the_profile_is_pretty_json_in_field_order()
    test_a_profile_may_be_written_compact_or_spaced()
    print("test_ade: PASS")
