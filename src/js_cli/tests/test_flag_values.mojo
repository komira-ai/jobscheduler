# =============================================================================
# test_flag_values.mojo: `parse_duration` and `flag_value`: the JSON of each
# kind of flag value and every refusal text, ported from `cli.rs` and the test
# `every_kind_reads_its_value_or_says_what_it_takes` of `jobs/mod.rs`, with the
# boundaries of each integer width.
# =============================================================================

from std.testing import assert_equal

from js_cli import flag_value, parse_duration
from js_job_surface import Choice, Kind

comptime DURATION = " is not a positive duration such as 90, 90s, 15m or 2h"


def _shades() -> List[Choice]:
    return [Choice("dark-grey", "SHADE_DARK_GREY"), Choice("light", "SHADE_LIGHT")]


def _read(kind: Kind, text: String) -> String:
    """The JSON of `text` as a value of `kind`, or the refusal text."""
    try:
        return flag_value(kind, text).serialize()
    except e:
        return String(e)


def _scalar(code: Int, text: String) -> String:
    return _read(Kind.scalar(code), text)


def _seconds(text: String) -> String:
    try:
        return String(parse_duration(text))
    except e:
        return String(e)


def test_a_duration_is_whole_seconds_with_an_optional_unit() raises:
    assert_equal(_seconds("90"), "90")
    assert_equal(_seconds("90s"), "90")
    assert_equal(_seconds("15m"), "900")
    assert_equal(_seconds("2h"), "7200")
    assert_equal(_seconds("007"), "7")
    assert_equal(_seconds("18446744073709551615"), "18446744073709551615")
    assert_equal(_seconds("5124095576030431h"), "18446744073709551600")


def test_a_duration_that_is_zero_is_refused() raises:
    assert_equal(_seconds("0"), '"0"' + DURATION)
    assert_equal(_seconds("0s"), '"0s"' + DURATION)
    assert_equal(_seconds("000h"), '"000h"' + DURATION)


def test_a_duration_that_is_not_a_count_and_a_known_unit_is_refused() raises:
    assert_equal(_seconds(""), '""' + DURATION)
    assert_equal(_seconds("s"), '"s"' + DURATION)
    assert_equal(_seconds("-5"), '"-5"' + DURATION)
    assert_equal(_seconds("+5"), '"+5"' + DURATION)
    assert_equal(_seconds("5d"), '"5d"' + DURATION)
    assert_equal(_seconds("5 s"), '"5 s"' + DURATION)
    assert_equal(_seconds("5ss"), '"5ss"' + DURATION)
    assert_equal(_seconds("1.5h"), '"1.5h"' + DURATION)
    assert_equal(_seconds("5H"), '"5H"' + DURATION)
    assert_equal(_seconds("x"), '"x"' + DURATION)


def test_a_duration_that_overflows_is_refused() raises:
    assert_equal(_seconds("18446744073709551616"), '"18446744073709551616"' + DURATION)
    assert_equal(_seconds("99999999999999999999"), '"99999999999999999999"' + DURATION)
    assert_equal(_seconds("5124095576030432h"), '"5124095576030432h"' + DURATION)
    assert_equal(_seconds("307445734561825861m"), '"307445734561825861m"' + DURATION)


def test_a_duration_with_a_control_character_is_refused_with_it_escaped() raises:
    assert_equal(_seconds("5\n"), '"5\\n"' + DURATION)


def test_a_bool_is_true_or_false_and_nothing_else() raises:
    assert_equal(_scalar(Kind.BOOL, "true"), "true")
    assert_equal(_scalar(Kind.BOOL, "false"), "false")
    assert_equal(_scalar(Kind.BOOL, "yes"), '"yes" is not true or false')
    assert_equal(_scalar(Kind.BOOL, "True"), '"True" is not true or false')
    assert_equal(_scalar(Kind.BOOL, ""), '"" is not true or false')


def test_a_32_bit_integer_is_a_json_number_within_its_range() raises:
    assert_equal(_scalar(Kind.I32, "-4"), "-4")
    assert_equal(_scalar(Kind.I32, "+4"), "4")
    assert_equal(_scalar(Kind.I32, "0"), "0")
    assert_equal(_scalar(Kind.I32, "-0"), "0")
    assert_equal(_scalar(Kind.I32, "2147483647"), "2147483647")
    assert_equal(_scalar(Kind.I32, "-2147483648"), "-2147483648")
    assert_equal(_scalar(Kind.I32, "2147483648"), '"2147483648" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, "-2147483649"), '"-2147483649" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, "x"), '"x" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, ""), '"" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, "-"), '"-" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, "+"), '"+" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, "1.5"), '"1.5" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, " 1"), '" 1" is not a 32-bit integer')
    assert_equal(_scalar(Kind.I32, "99999999999999999999"), '"99999999999999999999" is not a 32-bit integer')


def test_a_64_bit_integer_is_a_json_string_within_its_range() raises:
    assert_equal(_scalar(Kind.I64, "-9000000000"), '"-9000000000"')
    assert_equal(_scalar(Kind.I64, "9223372036854775807"), '"9223372036854775807"')
    assert_equal(_scalar(Kind.I64, "-9223372036854775808"), '"-9223372036854775808"')
    assert_equal(
        _scalar(Kind.I64, "9223372036854775808"),
        '"9223372036854775808" is not a 64-bit integer',
    )
    assert_equal(
        _scalar(Kind.I64, "-9223372036854775809"),
        '"-9223372036854775809" is not a 64-bit integer',
    )
    assert_equal(_scalar(Kind.I64, "x"), '"x" is not a 64-bit integer')


def test_a_u32_is_a_json_number_below_2_to_the_32() raises:
    assert_equal(_scalar(Kind.U32, "7"), "7")
    assert_equal(_scalar(Kind.U32, "+7"), "7")
    assert_equal(_scalar(Kind.U32, "4294967295"), "4294967295")
    assert_equal(_scalar(Kind.U32, "4294967296"), '"4294967296" is not a whole number below 2^32')
    assert_equal(_scalar(Kind.U32, "-1"), '"-1" is not a whole number below 2^32')
    assert_equal(_scalar(Kind.U32, "-0"), '"-0" is not a whole number below 2^32')
    assert_equal(_scalar(Kind.U32, "x"), '"x" is not a whole number below 2^32')


def test_a_u64_is_a_json_string_below_2_to_the_64() raises:
    assert_equal(_scalar(Kind.U64, "7"), '"7"')
    assert_equal(_scalar(Kind.U64, "18446744073709551615"), '"18446744073709551615"')
    assert_equal(
        _scalar(Kind.U64, "18446744073709551616"),
        '"18446744073709551616" is not a whole number below 2^64',
    )
    assert_equal(_scalar(Kind.U64, "-1"), '"-1" is not a whole number below 2^64')
    assert_equal(_scalar(Kind.U64, ""), '"" is not a whole number below 2^64')


def test_a_float_is_a_json_string_when_rust_reads_it() raises:
    var texts: List[String] = ["1.5", "-1.5", "+2", "1e3", "1E-3", "1.", ".5", "5e+2", "inf", "-Infinity", "NaN", "+nan", "007"]
    for text in texts:
        assert_equal(_scalar(Kind.F32, text), '"' + text + '"')
        assert_equal(_scalar(Kind.F64, text), '"' + text + '"')


def test_a_float_that_rust_does_not_read_is_refused() raises:
    var texts: List[String] = ["z", "", ".", "e5", "1e", "1e+", "1.5.2", "1_0", " 1", "1 ", "0x10", "--1", "infx", "i", "+", "-", "1e5x"]
    for text in texts:
        assert_equal(_scalar(Kind.F32, text), '"' + text + '" is not a number')
        assert_equal(_scalar(Kind.F64, text), '"' + text + '" is not a number')


def test_text_is_a_json_string_as_it_is() raises:
    assert_equal(_scalar(Kind.TEXT, "a b"), '"a b"')
    assert_equal(_scalar(Kind.TEXT, ""), '""')
    assert_equal(_scalar(Kind.TEXT, "--fast"), '"--fast"')
    assert_equal(_scalar(Kind.TEXT, 'q"'), '"q\\""')


def test_a_file_flag_holds_its_path_as_a_json_string() raises:
    assert_equal(_read(Kind.file(), "ports.json"), '"ports.json"')


def test_seconds_are_a_json_number_of_a_duration() raises:
    assert_equal(_read(Kind.seconds(), "2m"), "120")
    assert_equal(_read(Kind.seconds(), "45"), "45")
    assert_equal(_read(Kind.seconds(), "0"), '"0"' + DURATION)
    assert_equal(_read(Kind.seconds(), "1d"), '"1d"' + DURATION)


def test_an_enum_is_the_value_name_of_a_short_name() raises:
    assert_equal(_read(Kind.enumeration(_shades()), "dark-grey"), '"SHADE_DARK_GREY"')
    assert_equal(_read(Kind.enumeration(_shades()), "light"), '"SHADE_LIGHT"')


def test_an_enum_that_is_not_a_short_name_says_what_the_names_are() raises:
    assert_equal(_read(Kind.enumeration(_shades()), "pink"), '"pink" is not one of dark-grey, light')
    assert_equal(_read(Kind.enumeration(_shades()), "SHADE_LIGHT"), '"SHADE_LIGHT" is not one of dark-grey, light')
    assert_equal(
        _read(Kind.enumeration([Choice("dark-grey", "SHADE_DARK_GREY")]), "pink"),
        '"pink" is not one of dark-grey',
    )


def test_a_pair_is_an_object_of_one_member() raises:
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), "a=b"), '{"a":"b"}')
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), "a="), '{"a":""}')
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), "=b"), '{"":"b"}')
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), "a=b=c"), '{"a":"b=c"}')


def test_a_pair_key_is_the_text_of_its_json() raises:
    assert_equal(_read(Kind.pair(Kind.U32, Kind.ENUM, _shades()), "3=dark-grey"), '{"3":"SHADE_DARK_GREY"}')
    assert_equal(_read(Kind.pair(Kind.I32, Kind.TEXT, List[Choice]()), "-3=a"), '{"-3":"a"}')
    assert_equal(_read(Kind.pair(Kind.BOOL, Kind.TEXT, List[Choice]()), "true=a"), '{"true":"a"}')
    assert_equal(_read(Kind.pair(Kind.U64, Kind.TEXT, List[Choice]()), "+7=a"), '{"+7":"a"}')


def test_a_pair_value_is_read_as_its_own_kind() raises:
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.U32, List[Choice]()), "a=7"), '{"a":7}')
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.SECONDS, List[Choice]()), "a=2m"), '{"a":120}')
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.I64, List[Choice]()), "a=-5"), '{"a":"-5"}')


def test_a_pair_without_an_equals_sign_is_refused() raises:
    assert_equal(
        _read(Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), "no-equals"),
        '"no-equals" is not KEY=VALUE',
    )
    assert_equal(_read(Kind.pair(Kind.TEXT, Kind.TEXT, List[Choice]()), ""), '"" is not KEY=VALUE')


def test_a_pair_names_the_part_that_is_wrong() raises:
    assert_equal(
        _read(Kind.pair(Kind.U32, Kind.TEXT, List[Choice]()), "x=a"),
        '"x" is not a whole number below 2^32',
    )
    assert_equal(
        _read(Kind.pair(Kind.TEXT, Kind.U32, List[Choice]()), "a=x"),
        '"x" is not a whole number below 2^32',
    )
    assert_equal(
        _read(Kind.pair(Kind.U32, Kind.U32, List[Choice]()), "x=y"),
        '"x" is not a whole number below 2^32',
    )
    assert_equal(
        _read(Kind.pair(Kind.TEXT, Kind.ENUM, _shades()), "a=pink"),
        '"pink" is not one of dark-grey, light',
    )


def main() raises:
    test_a_duration_is_whole_seconds_with_an_optional_unit()
    test_a_duration_that_is_zero_is_refused()
    test_a_duration_that_is_not_a_count_and_a_known_unit_is_refused()
    test_a_duration_that_overflows_is_refused()
    test_a_duration_with_a_control_character_is_refused_with_it_escaped()
    test_a_bool_is_true_or_false_and_nothing_else()
    test_a_32_bit_integer_is_a_json_number_within_its_range()
    test_a_64_bit_integer_is_a_json_string_within_its_range()
    test_a_u32_is_a_json_number_below_2_to_the_32()
    test_a_u64_is_a_json_string_below_2_to_the_64()
    test_a_float_is_a_json_string_when_rust_reads_it()
    test_a_float_that_rust_does_not_read_is_refused()
    test_text_is_a_json_string_as_it_is()
    test_a_file_flag_holds_its_path_as_a_json_string()
    test_seconds_are_a_json_number_of_a_duration()
    test_an_enum_is_the_value_name_of_a_short_name()
    test_an_enum_that_is_not_a_short_name_says_what_the_names_are()
    test_a_pair_is_an_object_of_one_member()
    test_a_pair_key_is_the_text_of_its_json()
    test_a_pair_value_is_read_as_its_own_kind()
    test_a_pair_without_an_equals_sign_is_refused()
    test_a_pair_names_the_part_that_is_wrong()
