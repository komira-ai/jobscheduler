# =============================================================================
# test_text.mojo: `hidden`, the predicate for the characters no text a person
# or a log may read is allowed to hold: a control character, a format
# character, U+2028 and U+2029.
#
# The port of the cases the Rust crate holds against `hidden` in
# crates/js-types/tests/path.rs (`hidden_is_a_control_or_a_format_character`)
# and of the check `FORMAT_RANGES` in crates/js-types/src/text.rs names for
# itself: a code point at both ends of every range and one just outside it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types.text import hidden


def _hidden(code: UInt32) -> Bool:
    """Whether `hidden` holds for the code point `code` (a valid scalar value)."""
    return hidden(Codepoint.from_u32(code).value())


# The ranges of format characters `hidden` refuses, as (low, high) pairs.
def _lows() -> List[UInt32]:
    return [
        0x00AD, 0x0600, 0x061C, 0x06DD, 0x070F, 0x0890, 0x08E2, 0x180E,
        0x200B, 0x2028, 0x2060, 0x2066, 0xFEFF, 0xFFF9, 0x110BD, 0x110CD,
        0x13430, 0x1BCA0, 0x1D173, 0xE0001, 0xE0020,
    ]


def _highs() -> List[UInt32]:
    return [
        0x00AD, 0x0605, 0x061C, 0x06DD, 0x070F, 0x0891, 0x08E2, 0x180E,
        0x200F, 0x202E, 0x2064, 0x206F, 0xFEFF, 0xFFFB, 0x110BD, 0x110CD,
        0x1343F, 0x1BCA3, 0x1D17A, 0xE0001, 0xE007F,
    ]


def test_hidden_is_a_control_or_a_format_character() raises:
    """A control character (NUL, a line feed, DEL), a format character at each
    end of a range (U+00AD, U+202E, U+E007F) and U+2028 are hidden; a letter,
    a space and the code points just outside a range (U+00AC, U+00AE) are
    not."""
    var yes: List[UInt32] = [0x0, 0x0A, 0x7F, 0xAD, 0x202E, 0x2028, 0xE007F]
    for i in range(len(yes)):
        assert_true(_hidden(yes[i]), String(yes[i]))
    var no: List[UInt32] = [0x61, 0x20, 0xAC, 0xAE, 0xE9]
    for i in range(len(no)):
        assert_false(_hidden(no[i]), String(no[i]))


def test_the_c0_and_c1_controls_are_hidden_and_their_neighbours_are_not() raises:
    """Every code point 0x00 to 0x1F and 0x7F to 0x9F is hidden; 0x20, 0x7E
    and 0xA0 are not."""
    for c in range(0x20):
        assert_true(_hidden(UInt32(c)), String(c))
    for c in range(0x7F, 0xA0):
        assert_true(_hidden(UInt32(c)), String(c))
    assert_false(_hidden(0x20))
    assert_false(_hidden(0x7E))
    assert_false(_hidden(0xA0))


def test_both_ends_of_every_format_range_are_hidden() raises:
    """The first and the last code point of each of the 21 format ranges are
    hidden."""
    var lows = _lows()
    var highs = _highs()
    assert_equal(len(lows), 21)
    assert_equal(len(highs), 21)
    for i in range(len(lows)):
        assert_true(_hidden(lows[i]), String(lows[i]))
        assert_true(_hidden(highs[i]), String(highs[i]))


def test_the_code_point_just_outside_every_format_range_is_not_hidden() raises:
    """The code point just below the start of each format range and the one
    just above its end are not hidden."""
    var lows = _lows()
    var highs = _highs()
    for i in range(len(lows)):
        assert_false(_hidden(lows[i] - 1), String(lows[i] - 1))
        assert_false(_hidden(highs[i] + 1), String(highs[i] + 1))


def test_every_code_point_inside_a_format_range_is_hidden() raises:
    """The whole of the wider ranges (U+2028 to U+202E, U+2066 to U+206F,
    U+E0020 to U+E007F) is hidden, not only its ends."""
    var lows = _lows()
    var highs = _highs()
    for i in range(len(lows)):
        var c = lows[i]
        while c <= highs[i]:
            assert_true(_hidden(c), String(c))
            c += 1


def test_ordinary_text_is_not_hidden() raises:
    """Letters, digits, punctuation, a space, a non-ASCII letter and an
    emoji draw a glyph and are not hidden."""
    var plain: List[UInt32] = [0x41, 0x7A, 0x30, 0x2E, 0x2F, 0xE9, 0x4F8B, 0x1F600, 0x2027, 0x202F, 0x2065]
    for i in range(len(plain)):
        assert_false(_hidden(plain[i]), String(plain[i]))


def main() raises:
    test_hidden_is_a_control_or_a_format_character()
    test_the_c0_and_c1_controls_are_hidden_and_their_neighbours_are_not()
    test_both_ends_of_every_format_range_are_hidden()
    test_the_code_point_just_outside_every_format_range_is_not_hidden()
    test_every_code_point_inside_a_format_range_is_hidden()
    test_ordinary_text_is_not_hidden()
    print("test_text: PASS")
