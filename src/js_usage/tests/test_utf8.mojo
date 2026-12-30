# =============================================================================
# test_utf8.mojo: `is_utf8` and `text_of` of js_usage/_utf8.mojo against the
# cases Rust's `String::from_utf8` decides: valid sequences of one to four
# bytes, overlong forms, surrogates, code points above U+10FFFF, truncated
# sequences and stray continuation bytes.
#
# There is no Rust test this ports: the rule is std's, and the row codec
# relies on it to refuse texts Rust refuses.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_usage._utf8 import is_utf8, text_of


def _b(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def test_valid_sequences_of_every_length_are_utf8() raises:
    """The empty text and the edge code points of one to four bytes are UTF-8.

    Catches a check that refuses a valid text.
    """
    assert_true(is_utf8(_b()))
    assert_true(is_utf8(_b(0x00)))
    assert_true(is_utf8(_b(0x7F)))
    assert_true(is_utf8(_b(0xC2, 0x80)))
    assert_true(is_utf8(_b(0xDF, 0xBF)))
    assert_true(is_utf8(_b(0xE0, 0xA0, 0x80)))
    assert_true(is_utf8(_b(0xED, 0x9F, 0xBF)))
    assert_true(is_utf8(_b(0xEE, 0x80, 0x80)))
    assert_true(is_utf8(_b(0xEF, 0xBF, 0xBF)))
    assert_true(is_utf8(_b(0xF0, 0x90, 0x80, 0x80)))
    assert_true(is_utf8(_b(0xF4, 0x8F, 0xBF, 0xBF)))
    assert_true(is_utf8(_b(0x61, 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80)))


def test_overlong_forms_are_refused() raises:
    """Two, three and four byte encodings of a smaller code point are not UTF-8.

    Catches a check that takes a longer form than the shortest.
    """
    assert_false(is_utf8(_b(0xC0, 0x80)))
    assert_false(is_utf8(_b(0xC1, 0xBF)))
    assert_false(is_utf8(_b(0xE0, 0x80, 0x80)))
    assert_false(is_utf8(_b(0xE0, 0x9F, 0xBF)))
    assert_false(is_utf8(_b(0xF0, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(_b(0xF0, 0x8F, 0xBF, 0xBF)))


def test_surrogates_are_refused() raises:
    """U+D800 and U+DFFF, and so every code point between, are not UTF-8.

    Catches a check that takes a surrogate as a character.
    """
    assert_false(is_utf8(_b(0xED, 0xA0, 0x80)))
    assert_false(is_utf8(_b(0xED, 0xBF, 0xBF)))


def test_code_points_above_the_last_are_refused() raises:
    """U+110000 and the lead bytes beyond 0xF4 are not UTF-8.

    Catches a check that takes a four byte form above U+10FFFF.
    """
    assert_false(is_utf8(_b(0xF4, 0x90, 0x80, 0x80)))
    assert_false(is_utf8(_b(0xF5, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(_b(0xF8, 0x88, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(_b(0xFF)))
    assert_false(is_utf8(_b(0xFE)))


def test_truncated_and_stray_bytes_are_refused() raises:
    """A lead byte without all its continuation bytes, a continuation byte
    alone and a lead byte followed by an ASCII byte are not UTF-8.

    Catches a check that reads past the end or takes a broken sequence.
    """
    assert_false(is_utf8(_b(0xC3)))
    assert_false(is_utf8(_b(0xE2, 0x82)))
    assert_false(is_utf8(_b(0xF0, 0x9F, 0x98)))
    assert_false(is_utf8(_b(0x80)))
    assert_false(is_utf8(_b(0xBF)))
    assert_false(is_utf8(_b(0xC3, 0x41)))
    assert_false(is_utf8(_b(0xE2, 0x82, 0x41)))
    assert_false(is_utf8(_b(0xF0, 0x9F, 0x98, 0x41)))
    assert_false(is_utf8(_b(0x61, 0xC3)))


def test_text_of_answers_the_text_or_none() raises:
    """`text_of` answers the text of valid bytes and None for invalid ones.

    Catches a text read from bytes that are not UTF-8.
    """
    var ok = text_of(_b(0x61, 0xC3, 0xA9))
    assert_true(Bool(ok))
    assert_equal(ok.value(), String("a") + String(chr(0xE9)))
    assert_equal(text_of(_b()).value(), "")
    assert_false(Bool(text_of(_b(0xED, 0xA0, 0x80))))


def main() raises:
    test_valid_sequences_of_every_length_are_utf8()
    test_overlong_forms_are_refused()
    test_surrogates_are_refused()
    test_code_points_above_the_last_are_refused()
    test_truncated_and_stray_bytes_are_refused()
    test_text_of_answers_the_text_or_none()
    print("test_utf8: PASS")
