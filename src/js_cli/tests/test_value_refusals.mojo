# =============================================================================
# test_value_refusals.mojo: a flag's text is held to the kind the flag takes, and
# a refusal says why in the words of the Rust program (crates/js-cli/src/
# jobs/mod.rs `value`, src/cli.rs `parse_duration`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_cli.request import is_number, value_refusal
from js_job_surface import Choice, Kind


def _refusal(kind: Kind, text: String) -> String:
    var reason = value_refusal(kind, text)
    if reason:
        return reason.value()
    return String("<accepted>")


def _scalar(code: Int, text: String) -> String:
    return _refusal(Kind.scalar(code), text)


def test_a_bool_is_true_or_false_and_nothing_else() raises:
    assert_equal(_scalar(Kind.BOOL, "true"), "<accepted>")
    assert_equal(_scalar(Kind.BOOL, "false"), "<accepted>")
    assert_equal(_scalar(Kind.BOOL, "yes"), '"yes" is not true or false')
    assert_equal(_scalar(Kind.BOOL, "True"), '"True" is not true or false')
    assert_equal(_scalar(Kind.BOOL, ""), '"" is not true or false')


def test_a_32_bit_integer_holds_both_ends_of_its_range() raises:
    var _texts1: List[String] = ["0", "7", "+7", "-3", "007", "2147483647", "-2147483648", "+2147483647", "-0"]
    for _at1 in range(len(_texts1)):
        var text = _texts1[_at1]
        assert_equal(_scalar(Kind.I32, text), "<accepted>")
    var _texts2: List[String] = ["2147483648", "-2147483649", "12345678901", "", "-", "+", "1.5", "1e3", " 1", "1 ", "x", "--1", "+-1"]
    for _at2 in range(len(_texts2)):
        var text = _texts2[_at2]
        assert_equal(_scalar(Kind.I32, text), String('"', text, '" is not a 32-bit integer'))


def test_a_64_bit_integer_holds_both_ends_of_its_range() raises:
    var _texts3: List[String] = ["0", "-1", "9223372036854775807", "-9223372036854775808", "+9223372036854775807"]
    for _at3 in range(len(_texts3)):
        var text = _texts3[_at3]
        assert_equal(_scalar(Kind.I64, text), "<accepted>")
    var _texts4: List[String] = ["9223372036854775808", "-9223372036854775809", "99999999999999999999", "", "a"]
    for _at4 in range(len(_texts4)):
        var text = _texts4[_at4]
        assert_equal(_scalar(Kind.I64, text), String('"', text, '" is not a 64-bit integer'))


def test_an_unsigned_integer_refuses_a_minus_sign_and_what_is_too_large() raises:
    var _texts5: List[String] = ["0", "4294967295", "+4294967295", "00004294967295"]
    for _at5 in range(len(_texts5)):
        var text = _texts5[_at5]
        assert_equal(_scalar(Kind.U32, text), "<accepted>")
    var _texts6: List[String] = ["4294967296", "-1", "-0", "", "many", "1.0"]
    for _at6 in range(len(_texts6)):
        var text = _texts6[_at6]
        assert_equal(_scalar(Kind.U32, text), String('"', text, '" is not a whole number below 2^32'))
    var _texts7: List[String] = ["0", "18446744073709551615", "+1"]
    for _at7 in range(len(_texts7)):
        var text = _texts7[_at7]
        assert_equal(_scalar(Kind.U64, text), "<accepted>")
    var _texts8: List[String] = ["18446744073709551616", "-1", "", "x", "100000000000000000000"]
    for _at8 in range(len(_texts8)):
        var text = _texts8[_at8]
        assert_equal(_scalar(Kind.U64, text), String('"', text, '" is not a whole number below 2^64'))


def test_a_float_is_a_number_as_rust_reads_one() raises:
    var _texts9: List[String] = ["0", "1", "-1", "+1", "1.5", "-.5", "5.", "1e3", "1E-3", "2.5e+10", "inf", "-inf", "Infinity", "NaN", "nan", "+NAN"]
    for _at9 in range(len(_texts9)):
        var text = _texts9[_at9]
        assert_true(is_number(text))
        assert_equal(_scalar(Kind.F64, text), "<accepted>")
        assert_equal(_scalar(Kind.F32, text), "<accepted>")
    var _texts10: List[String] = ["", ".", "-", "e5", "1e", "1e+", "1.2.3", "0x10", "1,5", "in", "infinit", "1 ", "--1"]
    for _at10 in range(len(_texts10)):
        var text = _texts10[_at10]
        assert_false(is_number(text))
        assert_equal(_scalar(Kind.F64, text), String('"', text, '" is not a number'))
        assert_equal(_scalar(Kind.F32, text), String('"', text, '" is not a number'))


def test_a_text_and_a_file_path_are_always_a_value() raises:
    var _texts11: List[String] = ["", "x", "-x", "a b", "--"]
    for _at11 in range(len(_texts11)):
        var text = _texts11[_at11]
        assert_equal(_scalar(Kind.TEXT, text), "<accepted>")
        assert_equal(_refusal(Kind.file(), text), "<accepted>")


def test_a_duration_is_a_count_with_a_unit_of_seconds_minutes_or_hours() raises:
    var _texts12: List[String] = ["90", "90s", "15m", "2h", "1", "0090", "18446744073709551615", "5124095576030431h"]
    for _at12 in range(len(_texts12)):
        var text = _texts12[_at12]
        assert_equal(_refusal(Kind.seconds(), text), "<accepted>")
    var why = " is not a positive duration such as 90, 90s, 15m or 2h"
    var _texts13: List[String] = ["", "0", "0s", "soon", "5x", "5 m", "m", "-5", "1.5h", "1d", "18446744073709551616", "18446744073709551615m", "5124095576030432h"]
    for _at13 in range(len(_texts13)):
        var text = _texts13[_at13]
        assert_equal(_refusal(Kind.seconds(), text), String('"', text, '"', why))


def test_a_refusal_quotes_the_text_as_rust_debug_does() raises:
    assert_equal(_scalar(Kind.BOOL, 'a"b'), '"a\\"b" is not true or false')
    assert_equal(_scalar(Kind.BOOL, "a\\b"), '"a\\\\b" is not true or false')
    assert_equal(_scalar(Kind.BOOL, "a\nb\tc"), '"a\\nb\\tc" is not true or false')


def test_an_enum_value_is_one_of_its_short_names() raises:
    var choices: List[Choice] = [Choice("unspecified", "SHADE_UNSPECIFIED"), Choice("dark-grey", "SHADE_DARK_GREY")]
    var kind = Kind.enumeration(choices^)
    assert_equal(_refusal(kind, "dark-grey"), "<accepted>")
    assert_equal(_refusal(kind, "pink"), '"pink" is not one of unspecified, dark-grey')
    assert_equal(_refusal(kind, "SHADE_DARK_GREY"), '"SHADE_DARK_GREY" is not one of unspecified, dark-grey')


def test_a_pair_is_checked_in_its_key_and_in_its_value() raises:
    var text = Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]())
    assert_equal(_refusal(text, "A=b"), "<accepted>")
    assert_equal(_refusal(text, "A="), "<accepted>")
    assert_equal(_refusal(text, "=b"), "<accepted>")
    assert_equal(_refusal(text, "B=x=y"), "<accepted>")
    assert_equal(_refusal(text, "NOEQ"), '"NOEQ" is not KEY=VALUE')
    assert_equal(_refusal(text, ""), '"" is not KEY=VALUE')
    var numbers = Kind.pair(Kind.U32, Kind.I32, List[Choice]())
    assert_equal(_refusal(numbers, "7=-3"), "<accepted>")
    assert_equal(_refusal(numbers, "x=1"), '"x" is not a whole number below 2^32')
    assert_equal(_refusal(numbers, "1=y"), '"y" is not a 32-bit integer')
    var choices: List[Choice] = [Choice("on", "MODE_ON"), Choice("off", "MODE_OFF")]
    var modes = Kind.pair(Kind.TEXT, Kind.ENUM, choices^)
    assert_equal(_refusal(modes, "a=on"), "<accepted>")
    assert_equal(_refusal(modes, "a=maybe"), '"maybe" is not one of on, off')


def main() raises:
    test_a_bool_is_true_or_false_and_nothing_else()
    test_a_32_bit_integer_holds_both_ends_of_its_range()
    test_a_64_bit_integer_holds_both_ends_of_its_range()
    test_an_unsigned_integer_refuses_a_minus_sign_and_what_is_too_large()
    test_a_float_is_a_number_as_rust_reads_one()
    test_a_text_and_a_file_path_are_always_a_value()
    test_a_duration_is_a_count_with_a_unit_of_seconds_minutes_or_hours()
    test_a_refusal_quotes_the_text_as_rust_debug_does()
    test_an_enum_value_is_one_of_its_short_names()
    test_a_pair_is_checked_in_its_key_and_in_its_value()
