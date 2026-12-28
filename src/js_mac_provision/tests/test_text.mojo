# =============================================================================
# test_text.mojo: the text helpers the package's checks and messages rest on: `is_utf8`, which the flags file is
# held to before it is read as text, and `debug_str`, which quotes a refused text as Rust's `{:?}` writes it.
#
# Not a port of one Rust test: Rust has `str::from_utf8` and `{:?}` in its standard library. These tests hold the
# Mojo helpers to what those two do, case by case.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision._text import debug_str, is_utf8


def _ok(bytes: List[UInt8]) -> Bool:
    return is_utf8(Span(bytes))


def test_well_formed_sequences_of_every_length_are_utf8() raises:
    """ASCII, and two-, three- and four-byte sequences at the edges of each lead byte's range, are UTF-8. Catches: a
    lead byte whose range of first continuation bytes is too narrow, which would refuse a valid flags file."""
    assert_true(_ok([0x61, 0x7F]))
    assert_true(_ok([0xC2, 0x80, 0xDF, 0xBF]))
    assert_true(_ok([0xE0, 0xA0, 0x80, 0xED, 0x9F, 0xBF, 0xE1, 0x80, 0x80, 0xEF, 0xBF, 0xBF]))
    assert_true(_ok([0xF0, 0x90, 0x80, 0x80, 0xF1, 0x80, 0x80, 0x80, 0xF3, 0xBF, 0xBF, 0xBF, 0xF4, 0x8F, 0xBF, 0xBF]))
    assert_true(_ok(List[UInt8]()))


def test_overlong_surrogate_too_large_and_cut_sequences_are_not_utf8() raises:
    """A bare continuation byte, the overlong leads C0, C1, E0 80 and F0 80, a surrogate (ED A0), a code point above
    U+10FFFF (F4 90, F5), a sequence cut short, and a bad later continuation byte are not UTF-8, as `str::from_utf8`
    refuses them. Catches: a check that counts bytes without judging them."""
    assert_false(_ok([0x80]))
    assert_false(_ok([0xC0, 0x80]))
    assert_false(_ok([0xC1, 0xBF]))
    assert_false(_ok([0xE0, 0x80, 0x80]))
    assert_false(_ok([0xF0, 0x80, 0x80, 0x80]))
    assert_false(_ok([0xED, 0xA0, 0x80]))
    assert_false(_ok([0xF4, 0x90, 0x80, 0x80]))
    assert_false(_ok([0xF5, 0x80, 0x80, 0x80]))
    assert_false(_ok([0xF1, 0x80, 0x80]))
    assert_false(_ok([0xE1, 0x80]))
    assert_false(_ok([0xF1, 0x80, 0x7F, 0x80]))
    assert_false(_ok([0xF2, 0x80, 0x80, 0xC0]))


def test_a_text_is_quoted_as_rust_debug_quotes_it() raises:
    """`debug_str` escapes a quote, a backslash, `\\n`, `\\r`, `\\t` and NUL by name, other control characters and
    DEL as `\\u{..}` in lowercase hex, and leaves the rest, non-ASCII included, as it is. Catches: a refusal message
    that quotes a hostile name differently from the Rust crate's."""
    assert_equal(debug_str("plain"), '"plain"')
    assert_equal(debug_str('a"b\\c'), '"a\\"b\\\\c"')
    assert_equal(debug_str("\n\r\t"), '"\\n\\r\\t"')
    assert_equal(debug_str("a" + chr(0) + "b"), '"a\\0b"')
    assert_equal(debug_str(chr(1) + chr(31) + chr(127)), '"\\u{1}\\u{1f}\\u{7f}"')
    assert_equal(debug_str("é"), '"é"')
    assert_equal(debug_str(""), '""')


def main() raises:
    test_well_formed_sequences_of_every_length_are_utf8()
    test_overlong_surrogate_too_large_and_cut_sequences_are_not_utf8()
    test_a_text_is_quoted_as_rust_debug_quotes_it()
    print("test_text: PASS")
