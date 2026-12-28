# =============================================================================
# test_text.mojo: the text rules the settings files and the templates share, where Rust's
# and Mojo's standard text differ.
#
# No Rust counterpart: the Rust crate reads these rules from the standard library
# (`str::lines`, `char::is_whitespace`, `char::is_control`, `{:?}` and `u16::from_str`), and
# Mojo's standard text splits and classifies differently (`splitlines` also breaks at
# U+000B, U+000C, U+001C to U+001E, U+0085, U+2028 and U+2029). The package carries each
# rule as a function, and this file holds each to the Rust behaviour.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mdm_core import debug_quote, is_control, is_space, lines_of, parse_u16, parse_u32


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_lines_end_at_a_newline_and_nothing_else() raises:
    var empty: List[String] = []
    _same(lines_of(""), empty)
    _same(lines_of("a"), ["a"])
    _same(lines_of("a\n"), ["a"])
    _same(lines_of("a\nb"), ["a", "b"])
    _same(lines_of("a\n\nb\n"), ["a", "", "b"])
    _same(lines_of("\n"), [""])
    _same(lines_of("\n\n"), ["", ""])


def test_a_carriage_return_before_the_newline_is_part_of_the_line_ending() raises:
    _same(lines_of("a\r\nb\r\n"), ["a", "b"])
    _same(lines_of("a\r\n\r\nb"), ["a", "", "b"])
    _same(lines_of("a\rb\n"), ["a\rb"])
    _same(lines_of("a\r\r\n"), ["a\r"])


def test_other_separators_of_mojos_text_do_not_split_a_line() raises:
    var vt = chr(11)
    var ff = chr(12)
    var fs = chr(0x1C)
    var nel = chr(0x85)
    var ls = chr(0x2028)
    var ps = chr(0x2029)
    var text = "a" + vt + "b" + ff + "c" + fs + "d" + nel + "e" + ls + "f" + ps + "g\nh\n"
    _same(lines_of(text), ["a" + vt + "b" + ff + "c" + fs + "d" + nel + "e" + ls + "f" + ps + "g", "h"])


def test_white_space_is_the_unicode_white_space_property() raises:
    var spaces: List[Int] = [9, 10, 11, 12, 13, 32, 0x85, 0xA0, 0x1680, 0x2000, 0x2005, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]
    for i in range(len(spaces)):
        assert_true(is_space(spaces[i]), String(spaces[i]))
    var others: List[Int] = [0, 8, 14, 31, 33, 0x7F, 0x84, 0x86, 0x9F, 0xA1, 0x180E, 0x1FFF, 0x200B, 0x2027, 0x202A, 0x202E, 0x2060, 0x3001, 0xFEFF, 65, 0x1F600]
    for i in range(len(others)):
        assert_false(is_space(others[i]), String(others[i]))


def test_a_control_character_is_one_of_the_two_blocks_of_cc() raises:
    for cp in range(0, 32):
        assert_true(is_control(cp), String(cp))
    assert_false(is_control(32))
    assert_false(is_control(126))
    assert_true(is_control(127))
    assert_true(is_control(0x80))
    assert_true(is_control(0x9F))
    assert_false(is_control(0xA0))
    assert_false(is_control(0xE9))
    assert_false(is_control(0x2028))


def test_a_quoted_text_is_written_as_rust_debug_writes_a_string() raises:
    assert_equal(debug_quote("a"), '"a"')
    assert_equal(debug_quote(""), '""')
    assert_equal(debug_quote('a"b'), '"a\\"b"')
    assert_equal(debug_quote("a\\b"), '"a\\\\b"')
    assert_equal(debug_quote("a\nb\r\tc"), '"a\\nb\\r\\tc"')
    assert_equal(debug_quote("a" + chr(0) + "b"), '"a\\0b"')
    assert_equal(debug_quote("a" + chr(7) + "b"), '"a\\u{7}b"')
    assert_equal(debug_quote("a" + chr(127) + "b"), '"a\\u{7f}b"')
    assert_equal(debug_quote("caf\u00e9 \u2603"), '"caf\u00e9 \u2603"')
    assert_equal(debug_quote("it's"), '"it\'s"')
    assert_equal(debug_quote("a\u00a0b"), '"a\\u{a0}b"')
    assert_equal(debug_quote("e\u0301"), '"e\\u{301}"')
    assert_equal(debug_quote("\u3000\u2003\u1680"), '"\\u{3000}\\u{2003}\\u{1680}"')
    assert_equal(debug_quote("\ue000"), '"\\u{e000}"')
    assert_equal(debug_quote("\u00a1\u00ac\u00ae"), '"\u00a1\u00ac\u00ae"')
    assert_equal(debug_quote("\u0378\U0001f600"), '"\\u{378}\U0001f600"')


def test_a_port_is_read_as_rust_reads_a_u16() raises:
    assert_equal(parse_u16("0").value(), UInt16(0))
    assert_equal(parse_u16("80").value(), UInt16(80))
    assert_equal(parse_u16("00080").value(), UInt16(80))
    assert_equal(parse_u16("+5").value(), UInt16(5))
    assert_equal(parse_u16("65535").value(), UInt16(65535))
    var bad: List[String] = ["", "+", "-", "-1", "+-1", "65536", "99999999999999999999", "x", "1x", " 1", "1 ", "1_0", "0x10", "++1", "\u0661"]
    for i in range(len(bad)):
        assert_false(Bool(parse_u16(bad[i])), bad[i])


def test_a_count_is_read_as_rust_reads_a_u32() raises:
    assert_equal(parse_u32("0").value(), UInt32(0))
    assert_equal(parse_u32("+30").value(), UInt32(30))
    assert_equal(parse_u32("4294967295").value(), UInt32(4294967295))
    var bad: List[String] = ["", "+", "-1", "4294967296", "x", "1x", "1 "]
    for i in range(len(bad)):
        assert_false(Bool(parse_u32(bad[i])), bad[i])


def main() raises:
    test_lines_end_at_a_newline_and_nothing_else()
    test_a_carriage_return_before_the_newline_is_part_of_the_line_ending()
    test_other_separators_of_mojos_text_do_not_split_a_line()
    test_white_space_is_the_unicode_white_space_property()
    test_a_control_character_is_one_of_the_two_blocks_of_cc()
    test_a_quoted_text_is_written_as_rust_debug_writes_a_string()
    test_a_port_is_read_as_rust_reads_a_u16()
    test_a_count_is_read_as_rust_reads_a_u32()
    print("test_text: PASS")
