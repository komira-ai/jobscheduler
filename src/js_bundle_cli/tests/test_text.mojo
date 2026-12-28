# =============================================================================
# test_text.mojo: what may not appear in an annotation, and how `inspect`
# prints text from a layout someone else wrote.
#
# The Rust crate checks `forbidden` and `escape` (src/text.rs) only through the
# annotation and inspect tests; these tests state the character classes and the
# escapes themselves, on both sides of every range.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle_cli.text import escape, forbidden


def _forbid_range(low: Int, high: Int) raises:
    """Both ends of `low..=high` are forbidden, and so is the middle; the character
    after the range is not, and the one before it is not unless the caller says the
    range follows another forbidden one (U+202A follows U+2029)."""
    assert_true(forbidden(low), String(low))
    assert_true(forbidden(high), String(high))
    assert_true(forbidden((low + high) // 2), String(low))
    if low != 0x202A:
        assert_false(forbidden(low - 1), String(low - 1))
    assert_false(forbidden(high + 1), String(high + 1))


def test_control_characters_are_forbidden() raises:
    """U+0000..U+001F and U+007F..U+009F are controls; a space, `~` and U+00A0 are not."""
    for code in range(0x20):
        assert_true(forbidden(code), String(code))
    for code in range(0x7F, 0xA0):
        assert_true(forbidden(code), String(code))
    assert_false(forbidden(0x20))
    assert_false(forbidden(0x7E))
    assert_false(forbidden(0xA0))
    assert_false(forbidden(ord("a")))


def test_invisible_and_bidirectional_characters_are_forbidden() raises:
    """The soft hyphen, the Arabic letter mark, the zero-width and direction
    marks, the byte-order mark, the word joiner, the tag characters, the line and
    paragraph separators, the embeddings and the isolates are forbidden."""
    assert_true(forbidden(0xAD))
    assert_true(forbidden(0x61C))
    _forbid_range(0x200B, 0x200F)
    assert_true(forbidden(0xFEFF))
    assert_true(forbidden(0x2060))
    _forbid_range(0xE0000, 0xE007F)
    assert_true(forbidden(0x2028))
    assert_true(forbidden(0x2029))
    _forbid_range(0x202A, 0x202E)
    _forbid_range(0x2066, 0x2069)
    assert_false(forbidden(0xAC))
    assert_false(forbidden(0x61B))
    assert_false(forbidden(0x61D))
    assert_false(forbidden(0xFEFE))
    assert_false(forbidden(0xFF00))
    assert_false(forbidden(0x2061))
    assert_false(forbidden(0x205F))
    assert_false(forbidden(0x2027))


def test_ordinary_text_is_printed_as_it_is() raises:
    """Letters, spaces, punctuation and non-ASCII letters are printed unchanged."""
    assert_equal(escape("plain text: a-b_c/d"), "plain text: a-b_c/d")
    assert_equal(escape(chr(0xE9) + chr(0x4E2D)), chr(0xE9) + chr(0x4E2D))
    assert_equal(escape(""), "")


def test_a_backslash_is_doubled() raises:
    """One backslash is printed as two, so an escape in the text cannot pass for ours."""
    assert_equal(escape("a\\b"), "a\\\\b")
    assert_equal(escape("\\u{0041}"), "\\\\u{0041}")


def test_a_forbidden_character_is_written_as_a_four_digit_lowercase_escape() raises:
    """A forbidden character is `\\u{` and its code in lowercase hex of at least
    four digits and `}`; a character above U+FFFF has more digits."""
    assert_equal(escape(chr(0x1B)), "\\u{001b}")
    assert_equal(escape("a\nb"), "a\\u{000a}b")
    assert_equal(escape(chr(0x202E)), "\\u{202e}")
    assert_equal(escape(chr(0x7F)), "\\u{007f}")
    assert_equal(escape(chr(0xE0041)), "\\u{e0041}")


def main() raises:
    test_control_characters_are_forbidden()
    test_invisible_and_bidirectional_characters_are_forbidden()
    test_ordinary_text_is_printed_as_it_is()
    test_a_backslash_is_doubled()
    test_a_forbidden_character_is_written_as_a_four_digit_lowercase_escape()
    print("test_text: PASS")
