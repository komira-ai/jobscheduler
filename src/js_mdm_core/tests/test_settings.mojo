# =============================================================================
# test_settings.mojo: the settings file format, a closed `KEY=VALUE` set.
#
# Ports the tests of crates/js-mdm-core/tests/settings.rs, in its order:
# unknown_repeated_and_malformed_lines_are_refused,
# comments_blank_lines_and_one_pair_of_quotes_are_handled and
# require_and_get_or_refuse_an_empty_value.
#
# Tests with no Rust counterpart: a_file_with_windows_line_endings_is_read_by_its_lines
# (the line rule of `lines_of`) and a_key_is_an_upper_case_word_of_letters_digits_and_underscores.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import Settings, SettingsError

def _keys() -> List[String]:
    return ["MDM_A", "MDM_B_2", "MDM_C"]


def _refusal(text: String) raises -> SettingsError:
    """The error `Settings.parse` gives `text`; fails the test when it is accepted."""
    try:
        _ = Settings.parse(text, _keys())
    except e:
        return e^
    raise Error("accepted: " + text)


def _parsed(text: String) raises -> Settings:
    return Settings.parse(text, _keys())


def test_unknown_repeated_and_malformed_lines_are_refused() raises:
    assert_true(_refusal("MDM_AA=a\n") == SettingsError.unknown(1, "MDM_AA"))
    assert_true(_refusal("MDM_A=1\n# c\nMDM_A=2\n") == SettingsError.repeated(3, "MDM_A", 1))
    var texts: List[String] = ["MDM_A 64\n", "\nmdm_a=64\n", "1MDM=1\n", "MDM-A=1\n", "=1\n", " MDM_A=1\n"]
    var lines: List[Int] = [1, 2, 1, 1, 1, 1]
    for i in range(len(texts)):
        assert_true(_refusal(texts[i]) == SettingsError.malformed(lines[i]), texts[i])
    assert_equal(String(_refusal("MDM_A 64\n")), "line 1: not KEY=VALUE")
    assert_equal(String(_refusal("MDM_AA=a\n")), "line 1: unknown key MDM_AA")
    assert_equal(String(_refusal("MDM_A=1\n# c\nMDM_A=2\n")), "line 3: MDM_A is already set on line 1")


def test_comments_blank_lines_and_one_pair_of_quotes_are_handled() raises:
    var s = _parsed('# comment\n\nMDM_A=plain\nMDM_B_2="two words"\nMDM_C="open\n')
    assert_equal(s.get("MDM_A").value(), "plain")
    assert_equal(s.get("MDM_B_2").value(), "two words")
    assert_equal(s.get("MDM_C").value(), '"open')
    var t = _parsed('MDM_A=a=b\nMDM_C=""\n')
    assert_equal(t.get("MDM_A").value(), "a=b")
    assert_equal(t.get("MDM_C").value(), "")
    assert_false(Bool(t.get("MDM_B_2")))


def test_require_and_get_or_refuse_an_empty_value() raises:
    var s = _parsed("MDM_A=x\nMDM_C=\n")
    assert_equal(s.require("MDM_A"), "x")
    var keys: List[String] = ["MDM_C", "MDM_B_2"]
    for i in range(len(keys)):
        var refused = False
        try:
            _ = s.require(keys[i])
        except e:
            refused = e == SettingsError.missing(keys[i])
        assert_true(refused, keys[i])
    assert_equal(s.get_or("MDM_A", "d"), "x")
    assert_equal(s.get_or("MDM_B_2", "d"), "d")
    var empty_refused = False
    try:
        _ = s.get_or("MDM_C", "d")
    except e:
        empty_refused = e == SettingsError.missing("MDM_C")
    assert_true(empty_refused)
    assert_equal(String(SettingsError.missing("MDM_C")), "MDM_C is not set (settings file)")


def test_a_file_with_windows_line_endings_is_read_by_its_lines() raises:
    var s = _parsed("MDM_A=1\r\n# c\r\nMDM_C=3\r\n")
    assert_equal(s.get("MDM_A").value(), "1")
    assert_equal(s.get("MDM_C").value(), "3")
    assert_true(_refusal("MDM_A=1\r\nMDM_AA=2\r\n") == SettingsError.unknown(2, "MDM_AA"))
    # A line separator of Mojo's text that is not a newline stays inside the value.
    var odd = chr(0x2028) + "x" + chr(11)
    assert_equal(_parsed("MDM_A=" + odd + "\nMDM_C=1\n").get("MDM_A").value(), odd)


def test_a_key_is_an_upper_case_word_of_letters_digits_and_underscores() raises:
    var s = _parsed("MDM_B_2=1\n")
    assert_equal(s.get("MDM_B_2").value(), "1")
    var bad: List[String] = ["MDm_A=1\n", "_MDM_A=1\n", "MDM A=1\n", "MDM_\u00c9=1\n", "MDM_A =1\n"]
    for i in range(len(bad)):
        assert_true(_refusal(bad[i]) == SettingsError.malformed(1), bad[i])
    assert_true(SettingsError.unknown(1, "K").is_unknown())
    assert_true(SettingsError.repeated(2, "K", 1).is_repeated())
    assert_false(SettingsError.malformed(1).is_unknown())


def main() raises:
    test_unknown_repeated_and_malformed_lines_are_refused()
    test_comments_blank_lines_and_one_pair_of_quotes_are_handled()
    test_require_and_get_or_refuse_an_empty_value()
    test_a_file_with_windows_line_endings_is_read_by_its_lines()
    test_a_key_is_an_upper_case_word_of_letters_digits_and_underscores()
    print("test_settings: PASS")
