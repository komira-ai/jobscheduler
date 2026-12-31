# =============================================================================
# test_profile_golden.mojo: the enrollment profile, byte for byte.
#
# Ports these tests of crates/js-mdm-core/tests/profile.rs, in its order:
# the_enrollment_profile_is_the_golden_bytes and
# values_stay_inside_their_strings_and_the_identity_is_the_scep_payload. The golden is
# `enroll.mobileconfig` of crates/js-mdm-core/tests/golden/example, which BUCK stages as
# `golden/example/enroll.mobileconfig`; `config.example` is staged as
# `golden/config.example`.
#
# Differences from the Rust test: Rust reads the output back with `plist::Value::from_reader_xml`,
# and this test with komira's `read_plist_xml`; `enrollment` returns the text (UTF-8 bytes).
#
# Tests with no Rust counterpart: the_profile_is_written_with_tabs_in_the_order_the_keys_were_set
# (the layout the golden shows, key by key, which pins the order of a writer that has no
# sorted keys), a_plist_that_is_read_back_has_the_integers_the_golden_has and
# a_challenge_or_value_with_markup_is_escaped.
# =============================================================================

from plist import PlistKind, read_plist_xml
from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import Challenge, MdmConfig, Topic, enrollment
from js_mdm_core.testing import config, golden, with_

comptime TOPIC = "com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d"
comptime CHALLENGE = "0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0"


def _bytes(c: MdmConfig) raises -> String:
    return enrollment(c, Topic.parse(TOPIC), Challenge.parse(CHALLENGE))


def test_the_enrollment_profile_is_the_golden_bytes() raises:
    var c = config()
    var got = _bytes(c)
    assert_equal(got, golden("example/enroll.mobileconfig"))
    assert_equal(got, _bytes(c))
    assert_true(got.startswith('<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist'))
    assert_true(got.endswith("</plist>\n"))


def test_values_stay_inside_their_strings_and_the_identity_is_the_scep_payload() raises:
    var text = with_("MDM_ORG", "A & B <C>").replace(
        "MDM_PROFILE_DISPLAY_NAME=Example MDM", "MDM_PROFILE_DISPLAY_NAME=Macs of <A>"
    )
    var c = MdmConfig.parse(text)
    var out = enrollment(c, Topic.parse(TOPIC), Challenge.parse("a-b_C9"))
    var v = read_plist_xml(out.as_bytes())
    assert_true(v.kind() == PlistKind.DICTIONARY)
    assert_equal(v.get("PayloadOrganization").as_string(), "A & B <C>")
    assert_equal(v.get("PayloadDisplayName").as_string(), "Macs of <A>")
    assert_equal(v.get("PayloadIdentifier").as_string(), "com.example.mdm")
    var payloads = v.get("PayloadContent").copy()
    assert_equal(len(payloads), 2)
    var scep = payloads.at(0).copy()
    var mdm = payloads.at(1).copy()
    var inner = scep.get("PayloadContent").copy()
    assert_equal(inner.get("Challenge").as_string(), "a-b_C9")
    assert_true(mdm.get("IdentityCertificateUUID") == scep.get("PayloadUUID"))
    assert_equal(mdm.get("Topic").as_string(), TOPIC)
    assert_equal(mdm.get("ServerURL").as_string(), "https://mdm.example.com/mdm")


def test_the_profile_is_written_with_tabs_in_the_order_the_keys_were_set() raises:
    var text = _bytes(config())
    var lines = text.split("\n")
    assert_equal(lines[0], '<?xml version="1.0" encoding="UTF-8"?>')
    assert_equal(lines[2], '<plist version="1.0">')
    assert_equal(lines[3], "<dict>")
    assert_equal(lines[4], "\t<key>PayloadContent</key>")
    var order = List[String]()
    var v = read_plist_xml(text.as_bytes())
    var keys = v.keys()
    for i in range(len(keys)):
        order.append(keys[i])
    var in_text = List[Int]()
    for i in range(len(order)):
        in_text.append(text.find("\n\t<key>" + order[i] + "</key>\n").or_else(-1))
    for i in range(1, len(in_text)):
        assert_true(in_text[i] > in_text[i - 1], order[i])
    assert_true(text.find("\n\t\t\t\t<key>Key Usage</key>\n\t\t\t\t<integer>5</integer>\n").or_else(-1) >= 0)
    assert_false(text.find("\n <").or_else(-1) >= 0)
    assert_equal(len(order), 7)
    assert_equal(order[0], "PayloadContent")
    assert_equal(order[6], "PayloadVersion")


def test_a_plist_that_is_read_back_has_the_integers_the_golden_has() raises:
    var v = read_plist_xml(golden("example/enroll.mobileconfig").as_bytes())
    assert_equal(v.get("PayloadVersion").as_signed(), Int64(1))
    var payloads = v.get("PayloadContent").copy()
    var scep = payloads.at(0).copy()
    var inner = scep.get("PayloadContent").copy()
    assert_equal(inner.get("Key Usage").as_signed(), Int64(5))
    assert_equal(inner.get("Keysize").as_signed(), Int64(2048))
    var mdm = payloads.at(1).copy()
    assert_equal(mdm.get("AccessRights").as_signed(), Int64(8191))
    assert_true(mdm.get("SignMessage").kind() == PlistKind.BOOLEAN)


def test_a_challenge_or_value_with_markup_is_escaped() raises:
    var c = MdmConfig.parse(with_("MDM_ORG", "Tom's \"Labs\" & <Co>"))
    var out = _bytes(c)
    assert_true(out.find("<string>Tom&apos;s &quot;Labs&quot; &amp; &lt;Co&gt;</string>").or_else(-1) >= 0)
    assert_false(out.find("<Co>").or_else(-1) >= 0)


def main() raises:
    test_the_enrollment_profile_is_the_golden_bytes()
    test_values_stay_inside_their_strings_and_the_identity_is_the_scep_payload()
    test_the_profile_is_written_with_tabs_in_the_order_the_keys_were_set()
    test_a_plist_that_is_read_back_has_the_integers_the_golden_has()
    test_a_challenge_or_value_with_markup_is_escaped()
    print("test_profile_golden: PASS")
