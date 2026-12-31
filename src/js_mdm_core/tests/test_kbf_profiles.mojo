# =============================================================================
# test_kbf_profiles.mojo: the profiles, the pins, the tool arguments and the keys of the
# kit are those of the earlier installer.
#
# The expected side is the earlier installer's own files in crates/js-mdm-core/tests/kbf_f89ed5c
# (see test_kbf_units.mojo), staged by BUCK as `golden/kbf/<path>`.
#
# Ports these tests of crates/js-mdm-core/tests/kbf_port.rs, in its order:
# the_enrollment_profile_is_kbfs_profile, the_ade_profile_is_kbfs_profile,
# the_pins_are_kbfs_pins, the_scep_ca_and_the_dep_request_are_kbfs and
# every_key_kbf_read_is_still_accepted.
#
# Differences from the Rust tests: Rust compares the two property lists with the `plist`
# crate's `Value ==`; this test reads both with komira's `read_plist_xml` and compares them
# with `PlistValue ==`, then compares the bytes. Rust compares the two JSON documents with
# `serde_json::Value ==`; komira's JSON has no deep equality, so `_json_equal` below compares
# kind, text and members (objects without regard to member order, as serde_json's map does).
# =============================================================================

from json import JsonValue, parse_json_value
from plist import read_plist_xml
from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import (
    AdeProfile,
    BUILT_IN,
    Challenge,
    MdmConfig,
    Pins,
    Topic,
    dep_cert_request_path,
    enrollment,
    keys,
    lines_of,
    payload_uuids,
    scep_ca_init_args,
)
from js_mdm_core.testing import kbf


def _site() raises -> MdmConfig:
    return MdmConfig.parse(kbf("kbf_names.conf"))


def _json_equal(a: JsonValue, b: JsonValue) raises -> Bool:
    if a.kind != b.kind:
        return False
    if a.is_bool():
        return a.bool_val == b.bool_val
    if a.is_number() or a.is_string():
        return a.text == b.text
    if a.is_array():
        if a.array_len() != b.array_len():
            return False
        for i in range(a.array_len()):
            if not _json_equal(a.element_at(i), b.element_at(i)):
                return False
        return True
    if a.is_object():
        if a.num_members() != b.num_members():
            return False
        for i in range(a.num_members()):
            var key = a.key_at(i)
            if not b.has(key):
                return False
            if not _json_equal(a.value_at(i), b.get(key)):
                return False
        return True
    return True


def _top(text: String) -> List[String]:
    """The keys of the top level of pretty JSON: the lines that start with two spaces and a quote."""
    var out = List[String]()
    var all = lines_of(text)
    for i in range(len(all)):
        if all[i].startswith('  "'):
            out.append(String(all[i].split('"')[1]))
    return out^


def _live(text: String) -> List[String]:
    var out = List[String]()
    var all = lines_of(text)
    for i in range(len(all)):
        var line = String(all[i].strip())
        if line.byte_length() > 0 and not line.startswith("#"):
            out.append(line)
    return out^


def test_the_enrollment_profile_is_kbfs_profile() raises:
    var c = _site()
    var theirs = kbf("enroll.mobileconfig")
    var topic = Topic.parse("com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d")
    var challenge = Challenge.parse("0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0")
    var ours = enrollment(c, topic, challenge)
    var derived = payload_uuids(c.profile_id)
    var ours_uuids: List[String] = [derived.scep, derived.mdm, derived.profile]
    var kbf_uuids: List[String] = [
        "071DB849-C11F-4A24-B1E8-69113460B678",
        "25B0DB54-2EDA-4965-B430-24DB8BFC06DD",
        "5F652B4C-C5C9-4D69-B44E-493CB00C698E",
    ]
    for i in range(len(ours_uuids)):
        assert_true(ours.find(ours_uuids[i]).or_else(-1) >= 0, ours_uuids[i])
        assert_true(theirs.find(kbf_uuids[i]).or_else(-1) >= 0, kbf_uuids[i])
        assert_false(theirs.find(ours_uuids[i]).or_else(-1) >= 0, ours_uuids[i])
        ours = ours.replace(ours_uuids[i], kbf_uuids[i])
    var a = read_plist_xml(ours.as_bytes())
    var b = read_plist_xml(theirs.as_bytes())
    assert_true(a == b)
    assert_equal(ours, theirs)


def test_the_ade_profile_is_kbfs_profile() raises:
    var c = _site()
    var template = kbf("templates/dep_profile.json").replace("@ORG@", "Example").replace("@DNS_NAME@", "mdm.example.com")
    var ours = AdeProfile.from_config(c).to_json()
    assert_true(_json_equal(parse_json_value(ours), parse_json_value(template)))
    var mine = _top(ours)
    var theirs = _top(template)
    assert_equal(len(mine), len(theirs))
    for i in range(len(theirs)):
        assert_equal(mine[i], theirs[i])
    assert_equal(len(mine), 12)


def test_the_json_comparison_tells_a_changed_value_or_key_apart_and_ignores_member_order() raises:
    # No Rust counterpart: the comparison above is written here, so it is held to a negative case.
    var a = parse_json_value('{"a": [1, "x", true], "b": {"c": null}}')
    assert_true(_json_equal(a, parse_json_value('{"b": {"c": null}, "a": [1, "x", true]}')))
    assert_false(_json_equal(a, parse_json_value('{"a": [1, "x", false], "b": {"c": null}}')))
    assert_false(_json_equal(a, parse_json_value('{"a": [1, "y", true], "b": {"c": null}}')))
    assert_false(_json_equal(a, parse_json_value('{"a": [1, "x", true], "b": {"d": null}}')))
    assert_false(_json_equal(a, parse_json_value('{"a": [1, "x"], "b": {"c": null}}')))
    assert_false(_json_equal(a, parse_json_value('{"a": [1, "x", true]}')))
    assert_false(_json_equal(a, parse_json_value("[]")))
    assert_equal(len(_top('{\n  "k": 1,\n    "n": 2\n}\n')), 1)


def test_the_pins_are_kbfs_pins() raises:
    var theirs = kbf("pins.txt")
    var mine = _live(BUILT_IN)
    var old = _live(theirs)
    assert_equal(len(mine), len(old))
    for i in range(len(old)):
        assert_equal(mine[i], old[i])
    assert_true(Pins.built_in() == Pins.parse(theirs))


def test_the_scep_ca_and_the_dep_request_are_kbfs() raises:
    var c = _site()
    var want: List[String] = [
        "ca",
        "-init",
        "-depot",
        "/var/lib/kbf-mdm/scep/depot",
        "-years",
        "10",
        "-common_name",
        "kbf-mdm SCEP CA",
        "-organization",
        "Example",
        "-organizational_unit",
        "kbf-mdm",
    ]
    var got = scep_ca_init_args(c)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])
    assert_equal(dep_cert_request_path(c), "/v1/tokenpki/example?cn=kbf-mdm&validity_days=7")


def test_every_key_kbf_read_is_still_accepted() raises:
    var kbf_keys: List[String] = [
        "MDM_DNS_NAME",
        "MDM_BIND",
        "MDM_LAN_CIDR",
        "MDM_USER",
        "MDM_STATE",
        "MDM_ETC",
        "MDM_BIN",
        "MDM_ERASE_STATE",
        "MDM_NANOHUB_PORT",
        "MDM_SCEP_PORT",
        "MDM_DEP_PORT",
        "MDM_MEMORY_MAX",
        "MDM_CPU_QUOTA",
        "MDM_TASKS_MAX",
        "MDM_DEP_NAME",
        "MDM_ORG",
        "MDM_PROFILE_ID",
        "MDM_ACME_EMAIL",
        "MDM_ACME_SERVER",
        "MDM_ACME_DNS_PROVIDER",
        "MDM_ACME_RESOLVERS",
        "MDM_ACME_PROPAGATION_WAIT",
        "MDM_ERASE_NAMESPACE",
        "MDM_ERASE_PRINCIPAL",
        "MDM_ERASE_MAX_AGE",
    ]
    assert_equal(len(kbf_keys), 25)
    var ours = keys()
    for i in range(len(kbf_keys)):
        var kept = False
        for j in range(len(ours)):
            if ours[j] == kbf_keys[i]:
                kept = True
        assert_equal(kept, kbf_keys[i] != "MDM_ERASE_NAMESPACE", kbf_keys[i])
    var has_signature = False
    for j in range(len(ours)):
        if ours[j] == "MDM_SIGNATURE_NAMESPACE":
            has_signature = True
    assert_true(has_signature)
    assert_equal(len(ours), len(kbf_keys) - 1 + 14)


def main() raises:
    test_the_enrollment_profile_is_kbfs_profile()
    test_the_ade_profile_is_kbfs_profile()
    test_the_json_comparison_tells_a_changed_value_or_key_apart_and_ignores_member_order()
    test_the_pins_are_kbfs_pins()
    test_the_scep_ca_and_the_dep_request_are_kbfs()
    test_every_key_kbf_read_is_still_accepted()
    print("test_kbf_profiles: PASS")
