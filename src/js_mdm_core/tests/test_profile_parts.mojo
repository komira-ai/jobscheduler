# =============================================================================
# test_profile_parts.mojo: the topic, the challenge, the payload UUIDs and the write
# failure of the enrollment profile.
#
# Ports these tests of crates/js-mdm-core/tests/profile.rs, in its order:
# a_topic_is_an_mdm_topic, a_challenge_is_a_word_and_hides_itself_from_debug,
# payload_uuids_are_derived_from_the_profile_identifier and
# uuid_v5_matches_the_reference_for_every_padding_length. `config.example` is staged as
# `golden/config.example`.
#
# Replaces a_failing_writer_is_an_error_not_a_panic. That Rust test hands `enrollment_to` a
# writer that fails after some bytes; the Mojo `enrollment` returns the text and has no
# writer to fail, so the behaviour the Rust test keeps (a write failure is a
# `ProfileError`, not a crash) is held by the one refusal the writer has: a value the XML
# writer cannot carry, a control character. Both tests below set such a value in a
# settings value the parser would have refused (the fields are public) and assert the
# `Write` error. This is a replacement of a mechanism Mojo does not have, not a weaker
# assertion.
#
# Differences from the Rust tests: Rust's `Debug` of a challenge is the `Writable` of the
# Mojo `Challenge` (there is no `Debug` in Mojo), and `Challenge` has no Rust `Display`.
#
# Tests with no Rust counterpart: every_profile_error_says_what_is_wrong and
# a_challenge_is_taken_by_its_characters_not_its_bytes.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import Challenge, ProfileError, Topic, enrollment, payload_uuids, uuid_v5
from js_mdm_core.testing import config

comptime TOPIC = "com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d"
comptime CHALLENGE = "0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0"


def _rep(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _topic_refusal(text: String) raises -> ProfileError:
    try:
        _ = Topic.parse(text)
    except e:
        return e^
    raise Error("accepted: " + text)


def _challenge_refusal(text: String) raises -> ProfileError:
    try:
        _ = Challenge.parse(text)
    except e:
        return e^
    raise Error("accepted: " + text)


def test_a_topic_is_an_mdm_topic() raises:
    var t = Topic.parse(TOPIC)
    assert_equal(String(t), TOPIC)
    assert_equal(t.as_str(), TOPIC)
    var bad: List[String] = [
        "",
        "com.apple.mgmt.External.",
        "com.apple.mgmt.Internal.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d",
        "com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5",
        "com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d0",
        "com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5g",
        "com.apple.mgmt.External.0a1b2c3d4e5f-6a7b-8c9d-0e1f-2a3b4c5d0000",
        "com.apple.mgmt.External.0a1b2c3d-4e5f6a7b-8c9d-0e1f2a3b4c5d-",
        "com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d",
        "com.apple.mgmt.External.0a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d",
    ]
    for i in range(len(bad)):
        assert_true(_topic_refusal(bad[i]) == ProfileError.topic(bad[i]), bad[i])
    assert_true(String(ProfileError.topic("x")).find("com.apple.mgmt.External").or_else(-1) >= 0)


def test_a_challenge_is_a_word_and_hides_itself_from_debug() raises:
    var s = Challenge.parse(CHALLENGE)
    assert_equal(s.expose(), CHALLENGE)
    assert_equal(String(s), "Challenge(..)")
    assert_false(String(s).find(CHALLENGE).or_else(-1) >= 0)
    var bad: List[String] = ["", "a b", "a</string>", 'a"b', "a'b", "a\nb", "\u00e9"]
    for i in range(len(bad)):
        assert_true(_challenge_refusal(bad[i]) == ProfileError.challenge(), bad[i])
    assert_true(String(ProfileError.challenge()).find("challenge").or_else(-1) >= 0)


def test_payload_uuids_are_derived_from_the_profile_identifier() raises:
    var a = payload_uuids("com.example.mdm")
    assert_equal(a.profile, "E4B877DF-1340-5821-9BA6-1D6F56C71FA3")
    assert_equal(a.scep, "6B16C231-042A-5BEF-A128-3C0EF8217615")
    assert_equal(a.mdm, "0163031F-C163-594F-9610-567832E15734")
    assert_true(a == payload_uuids("com.example.mdm"))
    var b = payload_uuids("com.example.kbf-mdm")
    assert_equal(b.profile, "DDA11057-29F5-5E29-92E4-BC45B3B192E6")
    assert_equal(b.scep, "90229A97-619A-5239-B41C-3D9AD41C95B7")
    assert_equal(b.mdm, "FE1BDA4B-D1B6-5616-AD82-16090768F47E")
    assert_false(a == b)
    var text = enrollment(config(), Topic.parse(TOPIC), Challenge.parse(CHALLENGE))
    assert_true(text.find("<string>" + a.profile + "</string>").or_else(-1) >= 0, a.profile)
    assert_true(text.find("<string>" + a.scep + "</string>").or_else(-1) >= 0, a.scep)
    assert_true(text.find("<string>" + a.mdm + "</string>").or_else(-1) >= 0, a.mdm)


def test_uuid_v5_matches_the_reference_for_every_padding_length() raises:
    var dns: List[UInt8] = [0x6B, 0xA7, 0xB8, 0x10, 0x9D, 0xAD, 0x11, 0xD1, 0x80, 0xB4, 0x00, 0xC0, 0x4F, 0xD4, 0x30, 0xC8]
    assert_equal(uuid_v5(dns, "www.example.com"), "2ED6657D-E927-568B-95E1-2665A8AEA6A2")
    var lengths: List[Int] = [0, 1, 39, 40, 47, 48, 100, 200]
    var want: List[String] = [
        "4EBD0208-8328-5D69-8C44-EC50939C0967",
        "4F3F2898-69E3-5A0D-820A-C4E87987DBCE",
        "5824F981-4282-59D4-9716-ACB6D741350E",
        "39F39C20-DB47-5131-8879-62F8F67F9014",
        "660C273C-8A00-5941-B6F4-8D0AFED88966",
        "7280CC42-274A-5C4A-91FC-AE23F853EEB7",
        "56596F37-716C-57A9-A735-2561F8608390",
        "FE30BFA6-EF90-59B3-B108-118411D0F0AB",
    ]
    for i in range(len(lengths)):
        assert_equal(uuid_v5(dns, _rep("a", lengths[i])), want[i], String(lengths[i]))


def test_a_control_character_in_the_organisation_is_a_write_error_not_a_crash() raises:
    var c = config()
    c.org = "a" + chr(1) + "b"
    var said = String()
    try:
        _ = enrollment(c, Topic.parse(TOPIC), Challenge.parse(CHALLENGE))
    except e:
        said = String(e)
    assert_true(said.startswith("cannot write the enrollment profile: "), said)
    assert_true(said.find("control character").or_else(-1) >= 0, said)
    c.org = "Example"
    assert_true(enrollment(c, Topic.parse(TOPIC), Challenge.parse(CHALLENGE)).byte_length() > 0)


def test_a_control_character_in_the_display_name_is_a_write_error_not_a_crash() raises:
    var c = config()
    c.profile_display_name = "Macs" + chr(0x7F)
    var said = String()
    try:
        _ = enrollment(c, Topic.parse(TOPIC), Challenge.parse(CHALLENGE))
    except e:
        said = String(e)
    assert_true(said.startswith("cannot write the enrollment profile: "), said)
    assert_true(said.find("control character").or_else(-1) >= 0, said)


def test_every_profile_error_says_what_is_wrong() raises:
    assert_equal(
        String(ProfileError.challenge()),
        "the SCEP challenge is empty or holds a character other than letters, digits, _ and -",
    )
    assert_equal(String(ProfileError.write("full")), "cannot write the enrollment profile: full")
    assert_equal(String(ProfileError.topic("x\ny")), 'topic "x\\ny" is not com.apple.mgmt.External.<uuid>')
    assert_equal(String(ProfileError.json("boom")), "the ADE profile is not the JSON this kit reads: boom")
    assert_equal(
        String(ProfileError.url("https://a/enroll", "https://b/enroll")),
        'the ADE profile sends devices to "https://a/enroll", not "https://b/enroll"',
    )
    assert_equal(
        String(ProfileError.not_supervised()),
        "the ADE profile is not supervised (is_supervised): an unsupervised Mac takes no erase or lock",
    )
    assert_equal(
        String(ProfileError.not_mandatory()),
        "the ADE profile is not mandatory (is_mandatory): Setup Assistant would let a person skip it",
    )
    assert_equal(
        String(ProfileError.removable()),
        "the ADE profile is removable (is_mdm_removable): a person could remove the MDM from the Mac",
    )
    assert_true(ProfileError.json("x").is_json())
    assert_false(ProfileError.removable().is_json())
    assert_false(ProfileError.json("x") == ProfileError.json("y"))


def test_a_challenge_is_taken_by_its_characters_not_its_bytes() raises:
    assert_equal(Challenge.parse("Z").expose(), "Z")
    assert_equal(Challenge.parse("a-b_C9").expose(), "a-b_C9")
    assert_equal(Challenge.parse(_rep("x", 500)).expose(), _rep("x", 500))
    var bad: List[String] = ["\u0661", "a\u200bb", "a\u00a0b", "a/b", "a=b", "a+b", "a.b", "a\tb"]
    for i in range(len(bad)):
        assert_true(_challenge_refusal(bad[i]) == ProfileError.challenge(), bad[i])


def main() raises:
    test_a_topic_is_an_mdm_topic()
    test_a_challenge_is_a_word_and_hides_itself_from_debug()
    test_payload_uuids_are_derived_from_the_profile_identifier()
    test_uuid_v5_matches_the_reference_for_every_padding_length()
    test_a_control_character_in_the_organisation_is_a_write_error_not_a_crash()
    test_a_control_character_in_the_display_name_is_a_write_error_not_a_crash()
    test_every_profile_error_says_what_is_wrong()
    test_a_challenge_is_taken_by_its_characters_not_its_bytes()
    print("test_profile_parts: PASS")
