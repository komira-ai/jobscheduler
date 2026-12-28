# =============================================================================
# test_say.mojo: the formatting helpers the conformance suite writes its
# assertion messages with (`check`, `debug_quoted`, `debug_list`, `debug_u64s`,
# `debug_revision`, `debug_duration_ns`) produce the text Rust's `{:?}` writes.
#
# There is no Rust test this ports: the Rust suite formats with `{:?}` inline,
# and these helpers are the Mojo suite's copy of it. Every expected text is the
# exact output of Rust's `{:?}` for the same value.
# =============================================================================

from std.testing import assert_equal

from js_state import Revision
from js_state_conformance._say import (
    check,
    debug_duration_ns,
    debug_list,
    debug_quoted,
    debug_revision,
    debug_u64s,
)


def _quoted_escape(code: Int, hex: String) raises:
    """Requires that `debug_quoted` writes the one character `code` as Rust
    does: `"\\u{<hex>}"`."""
    assert_equal(
        debug_quoted(String(chr(code))),
        String('"\\u{') + hex + String('}"'),
        String("the escape of the character with the code ") + hex,
    )


def test_check_passes_a_true_condition_and_raises_the_message_of_a_false_one() raises:
    """`check(True, ..)` returns and `check(False, m)` raises an Error whose
    text is exactly `m`. Catches an assertion that swallows its message or
    raises when the condition holds."""
    check(True, "unused")
    var raised = String()
    try:
        check(False, "C0 clause: the defect it catches")
    except e:
        raised = String(e)
    assert_equal(raised, "C0 clause: the defect it catches")


def test_debug_quoted_writes_an_empty_string_and_plain_text_in_double_quotes() raises:
    """Text with nothing to escape is copied between double quotes, and the
    empty string is two quotes. Catches a missing quote or a changed
    character."""
    assert_equal(debug_quoted(String()), String('""'))
    assert_equal(debug_quoted("c5/a b"), String('"c5/a b"'))


def test_debug_quoted_escapes_the_quote_the_backslash_and_the_named_controls() raises:
    """A double quote and a backslash get a backslash before them, and newline,
    carriage return, tab and NUL are written `\\n`, `\\r`, `\\t` and `\\0`.
    Catches a control written raw into a message or as a hex escape."""
    assert_equal(debug_quoted('a"b'), String('"a\\"b"'))
    assert_equal(debug_quoted("a\\b"), String('"a\\\\b"'))
    assert_equal(debug_quoted("\n"), String('"\\n"'))
    assert_equal(debug_quoted("\r"), String('"\\r"'))
    assert_equal(debug_quoted("\t"), String('"\\t"'))
    assert_equal(debug_quoted(String(chr(0))), String('"\\0"'))


def test_debug_quoted_writes_the_other_ascii_controls_as_hex_escapes() raises:
    """A control other than the named ones and DEL are written `\\u{<hex>}`
    with lowercase digits and no leading zeros. Catches a zero-padded or
    uppercase escape."""
    _quoted_escape(0x01, "1")
    _quoted_escape(0x10, "10")
    _quoted_escape(0x1F, "1f")
    _quoted_escape(0x7F, "7f")


def test_debug_quoted_escapes_each_character_range_rust_calls_unprintable() raises:
    """One character of each range the module header names (the C1 controls,
    the spaces other than U+0020, the format characters, the unassigned
    code points below the surrogates, private use, noncharacters and the
    planes past 14) is written as `\\u{<hex>}`. Catches a range left out of
    the table, so that a message holds the raw character."""
    # C1 controls and the spaces.
    _quoted_escape(0x80, "80")
    _quoted_escape(0x9F, "9f")
    _quoted_escape(0xA0, "a0")
    _quoted_escape(0x1680, "1680")
    _quoted_escape(0x2000, "2000")
    _quoted_escape(0x200A, "200a")
    _quoted_escape(0x202F, "202f")
    _quoted_escape(0x205F, "205f")
    _quoted_escape(0x3000, "3000")
    # Format characters, line and paragraph separators.
    _quoted_escape(0xAD, "ad")
    _quoted_escape(0x600, "600")
    _quoted_escape(0x605, "605")
    _quoted_escape(0x61C, "61c")
    _quoted_escape(0x6DD, "6dd")
    _quoted_escape(0x70F, "70f")
    _quoted_escape(0x890, "890")
    _quoted_escape(0x8E2, "8e2")
    _quoted_escape(0x180E, "180e")
    _quoted_escape(0x200B, "200b")
    _quoted_escape(0x2028, "2028")
    _quoted_escape(0x2060, "2060")
    _quoted_escape(0x2066, "2066")
    _quoted_escape(0xFEFF, "feff")
    _quoted_escape(0xFFF9, "fff9")
    _quoted_escape(0x110BD, "110bd")
    _quoted_escape(0x110CD, "110cd")
    _quoted_escape(0x13430, "13430")
    _quoted_escape(0x1BCA0, "1bca0")
    _quoted_escape(0x1D173, "1d173")
    _quoted_escape(0xE0001, "e0001")
    _quoted_escape(0xE0020, "e0020")
    # Unassigned below the surrogates, private use, noncharacters, plane 15
    # onwards.
    _quoted_escape(0xD7FC, "d7fc")
    _quoted_escape(0xE000, "e000")
    _quoted_escape(0xF8FF, "f8ff")
    _quoted_escape(0xFDD0, "fdd0")
    _quoted_escape(0xFFFE, "fffe")
    _quoted_escape(0xFFFF, "ffff")
    _quoted_escape(0x10FFFF, "10ffff")
    _quoted_escape(0xF0000, "f0000")


def test_debug_quoted_copies_printable_characters_of_two_three_and_four_bytes() raises:
    """A printable character past ASCII is copied as it is, whatever its
    length in UTF-8, and one next to an escaped character is not disturbed.
    Catches an escape of a printable character or a byte lost from a
    multi-byte one."""
    var two = String(chr(0xE9))
    var three = String(chr(0x65E5))
    var four = String(chr(0x1F600))
    assert_equal(debug_quoted(two), String('"') + two + String('"'))
    assert_equal(debug_quoted(three), String('"') + three + String('"'))
    assert_equal(debug_quoted(four), String('"') + four + String('"'))
    assert_equal(
        debug_quoted(String(chr(0xFFFD))),
        String('"') + String(chr(0xFFFD)) + String('"'),
    )
    assert_equal(
        debug_quoted(String(chr(0x2010))),
        String('"') + String(chr(0x2010)) + String('"'),
    )
    assert_equal(
        debug_quoted("a" + String(chr(0xA0)) + two + "\n" + four),
        String('"a\\u{a0}') + two + String("\\n") + four + String('"'),
    )


def test_debug_list_writes_brackets_and_quoted_items_separated_by_commas() raises:
    """A list of strings is written `["a", "b"]`, with each item escaped, and
    the empty list is `[]`. Catches a missing separator, a separator after the
    last item or an unescaped item."""
    assert_equal(debug_list(List[String]()), String("[]"))
    var one = List[String]()
    one.append("c5/first")
    assert_equal(debug_list(one), String('["c5/first"]'))
    var two = List[String]()
    two.append("a")
    two.append("b\n")
    assert_equal(debug_list(two), String('["a", "b\\n"]'))


def test_debug_u64s_writes_brackets_and_numbers_separated_by_commas() raises:
    """A list of numbers is written `[1, 2]` and the empty list is `[]`.
    Catches a missing separator or a separator after the last number."""
    assert_equal(debug_u64s(List[UInt64]()), String("[]"))
    var one = List[UInt64]()
    one.append(UInt64(7))
    assert_equal(debug_u64s(one), String("[7]"))
    var two = List[UInt64]()
    two.append(UInt64(1))
    two.append(UInt64.MAX)
    assert_equal(debug_u64s(two), String("[1, 18446744073709551615]"))


def test_debug_revision_writes_the_revision_in_parentheses() raises:
    """A revision is written `Revision(7)`. Catches a revision written as a
    bare number."""
    assert_equal(debug_revision(Revision(7)), String("Revision(7)"))
    assert_equal(debug_revision(Revision.ZERO), String("Revision(0)"))


def test_debug_duration_writes_seconds_milliseconds_microseconds_and_nanoseconds() raises:
    """A span is written as Rust writes a `Duration`: the largest unit it
    reaches, the fraction without trailing zeros, and `ns` below a
    microsecond. Catches a wrong unit, a trailing zero or a lost fraction."""
    assert_equal(debug_duration_ns(UInt64(0)), String("0ns"))
    assert_equal(debug_duration_ns(UInt64(700)), String("700ns"))
    assert_equal(debug_duration_ns(UInt64(999)), String("999ns"))
    assert_equal(
        debug_duration_ns(UInt64(5_000)), String("5") + String(chr(0xB5)) + "s"
    )
    assert_equal(
        debug_duration_ns(UInt64(1_500)),
        String("1.5") + String(chr(0xB5)) + "s",
    )
    assert_equal(debug_duration_ns(UInt64(2_000_000)), String("2ms"))
    assert_equal(debug_duration_ns(UInt64(2_500_000)), String("2.5ms"))
    assert_equal(debug_duration_ns(UInt64(1_234_567)), String("1.234567ms"))
    assert_equal(debug_duration_ns(UInt64(1_000_000_000)), String("1s"))
    assert_equal(debug_duration_ns(UInt64(1_500_000_000)), String("1.5s"))
    assert_equal(debug_duration_ns(UInt64(12_000_000_001)), String("12.000000001s"))


def main() raises:
    test_check_passes_a_true_condition_and_raises_the_message_of_a_false_one()
    test_debug_quoted_writes_an_empty_string_and_plain_text_in_double_quotes()
    test_debug_quoted_escapes_the_quote_the_backslash_and_the_named_controls()
    test_debug_quoted_writes_the_other_ascii_controls_as_hex_escapes()
    test_debug_quoted_escapes_each_character_range_rust_calls_unprintable()
    test_debug_quoted_copies_printable_characters_of_two_three_and_four_bytes()
    test_debug_list_writes_brackets_and_quoted_items_separated_by_commas()
    test_debug_u64s_writes_brackets_and_numbers_separated_by_commas()
    test_debug_revision_writes_the_revision_in_parentheses()
    test_debug_duration_writes_seconds_milliseconds_microseconds_and_nanoseconds()
    print("test_say: PASS")
