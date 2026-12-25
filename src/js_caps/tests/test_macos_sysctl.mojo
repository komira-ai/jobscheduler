# =============================================================================
# test_macos_sysctl.mojo: the `sysctl hw.optional` reader, through its public
# entry point.
#
# The ported tests of crates/js-caps/tests/macos_sysctl.rs:
# rejects_malformed_lines, reads_features_and_aliases, requires_arm64. The
# rest covers the blank-line skip, the key given twice by its value, the
# line number in the message and a key with a value that is not 1.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CpuCaps, ParseError


def _error(text: String) -> Optional[ParseError]:
    """The error `CpuCaps.from_macos_sysctl` raises for `text`, or None."""
    try:
        _ = CpuCaps.from_macos_sysctl(text)
    except e:
        return Optional[ParseError](e^)
    return None


def test_rejects_malformed_lines() raises:
    var bad: List[String] = [
        "hw.optional.neon",
        "kern.version: 1",
        "hw.optional.neon: yes",
        "hw.optional.: 1",
    ]
    for i in range(len(bad)):
        var found = _error(bad[i])
        assert_true(Bool(found))
        assert_true(found.value().is_sysctl_line())
        assert_equal(found.value().line, 1)
        assert_equal(found.value().text, bad[i])
    var duplicate = _error("hw.optional.neon: 1\nhw.optional.neon: 0")
    assert_true(
        duplicate.value() == ParseError.SysctlDuplicate(String("hw.optional.neon"))
    )


def test_reads_features_and_aliases() raises:
    var got = CpuCaps.from_macos_sysctl(
        "hw.optional.arm64: 1\nhw.optional.neon: 1\n\nhw.optional.arm.FEAT_AES: 1\n"
        "hw.optional.arm.FEAT_SME: 0\nhw.optional.unknown_key: 1\n"
    )
    var features = got.features().to_list()
    var want: List[String] = ["FEAT_AES", "aes", "arm64", "asimd", "neon", "unknown_key"]
    assert_equal(len(features), len(want))
    for i in range(len(want)):
        assert_equal(features[i], want[i])


def test_requires_arm64() raises:
    var found = _error("hw.optional.avx2_0: 1\n")
    assert_true(found.value() == ParseError.NotArm64Mac())
    assert_false(Bool(_error("hw.optional.arm64: 1\n")))


def test_a_message_names_the_line_and_the_text() raises:
    var found = _error("hw.optional.arm64: 1\nbogus\n")
    assert_equal(found.value().line, 2)
    assert_equal(
        String(found.value()),
        "sysctl line 2: expected `hw.optional.<key>: <integer>`, got \"bogus\"",
    )
    var duplicate = _error("hw.optional.neon: 1\nhw.optional.neon: 0")
    assert_equal(String(duplicate.value()), 'sysctl key "hw.optional.neon" appears more than once')
    assert_equal(
        String(ParseError.NotArm64Mac()),
        "sysctl text has no `hw.optional.arm64: 1`; only Apple silicon Macs are supported",
    )


def test_a_key_with_a_value_other_than_one_is_not_a_feature() raises:
    var got = CpuCaps.from_macos_sysctl(
        "hw.optional.arm64: 1\nhw.optional.watchpoint: 4\nhw.optional.neon: 0\n"
        "hw.optional.arm.FEAT_LSE: 1\n"
    )
    assert_false(got.has("watchpoint"))
    assert_false(got.has("neon"))
    assert_true(got.has("FEAT_LSE"))
    assert_true(got.has("atomics"))
    assert_true(got.has("arm64"))


def test_a_value_may_carry_a_plus_and_spaces_around_it() raises:
    var got = CpuCaps.from_macos_sysctl("hw.optional.arm64:  +1  \nhw.optional.floatingpoint: 1\r\n")
    assert_true(got.has("arm64"))
    assert_true(got.has("fp"))
    assert_true(got.has("floatingpoint"))


def test_a_final_line_without_a_newline_keeps_its_carriage_return() raises:
    var found = _error("hw.optional.bad\r")
    assert_true(found.value().is_sysctl_line())
    assert_equal(found.value().line, 1)
    assert_equal(found.value().text, "hw.optional.bad\r")
    assert_equal(
        String(found.value()),
        'sysctl line 1: expected `hw.optional.<key>: <integer>`, got "hw.optional.bad\\r"',
    )


def main() raises:
    test_rejects_malformed_lines()
    test_reads_features_and_aliases()
    test_requires_arm64()
    test_a_message_names_the_line_and_the_text()
    test_a_key_with_a_value_other_than_one_is_not_a_feature()
    test_a_value_may_carry_a_plus_and_spaces_around_it()
    test_a_final_line_without_a_newline_keeps_its_carriage_return()
    print("test_macos_sysctl: PASS")
