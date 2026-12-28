# =============================================================================
# test_text.mojo: the Rust text rules the host agent's messages rest on
# (js_agent_host.text).
#
# Ports the behaviour of `str::lines`, `str::trim`, `String::from_utf8`'s
# validity rule, `{:04o}` and `{:?}` of a `&str`, which flags_file.rs,
# cli/host_id.rs and the id errors of js-types lean on.
#
# Catches: a line split that keeps the `\r` of a CRLF line or invents a last
# empty line, a trim that misses a Unicode white space (or strips a byte that
# is not white space, such as U+200B), a UTF-8 check that takes an overlong
# form, a surrogate, a value above U+10FFFF or a cut sequence, an octal mode
# that loses its zero padding, and a quoted text that leaves a control byte,
# a quote or a backslash unescaped.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_host.text import debug_quoted, is_utf8, octal, rust_lines, rust_trim


def _bytes(*values: Int) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _text(*values: Int) -> String:
    """The text of the UTF-8 bytes `values`."""
    var raw = List[UInt8]()
    for v in values:
        raw.append(UInt8(v))
    return String(unsafe_from_utf8=Span(raw))


def _utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are UTF-8."""
    return is_utf8(Span(bytes))


def _show(lines: List[String]) -> String:
    """The lines as `<a>|<b>`, so one equality shows every line and its place."""
    var out = String()
    for i in range(len(lines)):
        if i > 0:
            out += "|"
        out += "<" + lines[i] + ">"
    return out^


# ---- rust_lines -------------------------------------------------------------


def test_lines_of_nothing_are_none() raises:
    """The empty text has no line, not one empty line.

    Catches: a split that answers `[""]` for an empty flags file."""
    assert_equal(len(rust_lines("")), 0)


def test_a_final_newline_does_not_make_a_last_empty_line() raises:
    """`a\\n` is one line and `a\\nb\\n` two, but `a\\n\\n` is `a` and an empty line.

    Catches: a split that counts the text after the last newline."""
    assert_equal(_show(rust_lines("a\n")), "<a>")
    assert_equal(_show(rust_lines("a\nb\n")), "<a>|<b>")
    assert_equal(_show(rust_lines("a\n\n")), "<a>|<>")
    assert_equal(_show(rust_lines("\n")), "<>")


def test_a_text_without_a_newline_is_one_line() raises:
    """The text of one unfinished line is that line.

    Catches: a last line dropped because no newline ends it."""
    assert_equal(_show(rust_lines("a")), "<a>")
    assert_equal(_show(rust_lines("--pool=p")), "<--pool=p>")


def test_empty_lines_between_lines_are_kept_in_place() raises:
    """`a\\n\\nb` is three lines, so a line number counts the blank ones.

    Catches: blank lines skipped here, which shifts the line number a flags
    file error names."""
    assert_equal(_show(rust_lines("a\n\nb")), "<a>|<>|<b>")
    assert_equal(_show(rust_lines("\n\n\nx")), "<>|<>|<>|<x>")


def test_a_carriage_return_before_the_newline_is_dropped() raises:
    """`\\r\\n` ends a line like `\\n` does.

    Catches: a CRLF flags file whose every word ends in `\\r`."""
    assert_equal(_show(rust_lines("a\r\nb\r\n")), "<a>|<b>")
    assert_equal(_show(rust_lines("a\r\n\r\nb")), "<a>|<>|<b>")


def test_only_one_carriage_return_goes_and_only_before_a_newline() raises:
    """A `\\r` inside a line stays, and two before a newline leave one.

    Catches: a strip of every trailing `\\r`, and a `\\r` in the middle taken
    for a line end."""
    assert_equal(_show(rust_lines("a\rb\n")), "<a\rb>")
    assert_equal(_show(rust_lines("a\r\r\n")), "<a\r>")
    assert_equal(_show(rust_lines("\r\n")), "<>")


def test_other_line_breaks_are_not_line_ends() raises:
    """Only `\\n` splits: a vertical tab, a form feed and U+2028 stay in a line.

    Catches: a split on every white space or on Unicode line separators."""
    assert_equal(len(rust_lines("a" + _text(0x0B) + "b" + _text(0x0C) + "c")), 1)
    assert_equal(len(rust_lines("a" + _text(0xE2, 0x80, 0xA8) + "b")), 1)


# ---- rust_trim --------------------------------------------------------------


def test_trim_removes_ascii_white_space_from_both_ends() raises:
    """Space, tab, newline, vertical tab, form feed and carriage return go
    from both ends, and nothing inside.

    Catches: a trim of the front only, one that forgets `\\x0B` or `\\x0C`,
    and one that collapses the space inside."""
    assert_equal(rust_trim("  a b  "), "a b")
    var odd = "\t\n" + _text(0x0B, 0x0C) + "\r "
    assert_equal(rust_trim(odd + "a" + odd), "a")
    assert_equal(rust_trim("a  b"), "a  b")
    assert_equal(rust_trim("a"), "a")
    assert_equal(rust_trim(""), "")


def test_trim_of_only_white_space_is_empty() raises:
    """A text of white space alone trims to the empty text.

    Catches: a trim that leaves a byte of a whitespace-only line, so a blank
    line of a flags file is taken for a flag."""
    assert_equal(rust_trim(" \t\r\n"), "")
    assert_equal(rust_trim(" "), "")
    assert_equal(rust_trim(_text(0x20, 0xE3, 0x80, 0x80, 0x20)), "")


def test_trim_removes_each_unicode_white_space() raises:
    """Each character of Rust's White_Space set not in ASCII goes from both
    ends: U+0085, U+00A0, U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F,
    U+205F and U+3000.

    Catches: a trim of ASCII only, or a set with one member missing."""
    var each = List[List[Int]]()
    each.append(_ints(0xC2, 0x85))
    each.append(_ints(0xC2, 0xA0))
    each.append(_ints(0xE1, 0x9A, 0x80))
    for low in range(0x80, 0x8B):
        each.append(_ints(0xE2, 0x80, low))
    each.append(_ints(0xE2, 0x80, 0xA8))
    each.append(_ints(0xE2, 0x80, 0xA9))
    each.append(_ints(0xE2, 0x80, 0xAF))
    each.append(_ints(0xE2, 0x81, 0x9F))
    each.append(_ints(0xE3, 0x80, 0x80))
    assert_equal(len(each), 19)
    for i in range(len(each)):
        var space = _from(each[i])
        assert_equal(rust_trim(space + "x" + space), "x", String(i))
        assert_equal(rust_trim(String(space, space)), "", String(i))


def test_trim_keeps_characters_that_are_not_white_space() raises:
    """U+200B, U+180E and U+FEFF look like blanks and are not white space in
    Rust, so they stay; so does a neighbour of each range.

    Catches: a range written one code point too wide at either end."""
    var keep = List[List[Int]]()
    keep.append(_ints(0xE2, 0x80, 0x8B))
    keep.append(_ints(0xE1, 0xA0, 0x8E))
    keep.append(_ints(0xEF, 0xBB, 0xBF))
    keep.append(_ints(0xE2, 0x80, 0x8C))
    keep.append(_ints(0xE2, 0x80, 0xAE))
    keep.append(_ints(0xE2, 0x81, 0xA0))
    keep.append(_ints(0xE3, 0x80, 0x81))
    keep.append(_ints(0xE1, 0x9A, 0x81))
    keep.append(_ints(0xC2, 0x86))
    keep.append(_ints(0xC2, 0xA1))
    for i in range(len(keep)):
        var mark = _from(keep[i])
        assert_equal(rust_trim(mark + "x"), mark + "x", String(i))
        assert_equal(rust_trim("x" + mark), "x" + mark, String(i))


def test_trim_keeps_multibyte_text_inside() raises:
    """A letter beyond ASCII next to white space is kept whole.

    Catches: a trim by bytes that cuts a multibyte character."""
    assert_equal(rust_trim("  café  "), "café")
    assert_equal(rust_trim(" 😀 "), "😀")


def _ints(*values: Int) -> List[Int]:
    """The integers `values`."""
    var out = List[Int]()
    for v in values:
        out.append(v)
    return out^


def _from(values: List[Int]) -> String:
    """The text of the UTF-8 bytes `values`."""
    var raw = List[UInt8]()
    for i in range(len(values)):
        raw.append(UInt8(values[i]))
    return String(unsafe_from_utf8=Span(raw))


# ---- is_utf8 ----------------------------------------------------------------


def test_text_that_is_whole_utf8_is_taken() raises:
    """The empty text, ASCII, and the first and last code point of each
    length (U+0080, U+07FF, U+0800, U+D7FF, U+E000, U+FFFF, U+10000,
    U+10FFFF) are UTF-8.

    Catches: a bound written as an exclusive one, refusing an edge code point."""
    assert_true(_utf8(_bytes()))
    assert_true(_utf8(_bytes(0x00, 0x41, 0x7F)))
    assert_true(_utf8(_bytes(0xC2, 0x80)))
    assert_true(_utf8(_bytes(0xDF, 0xBF)))
    assert_true(_utf8(_bytes(0xE0, 0xA0, 0x80)))
    assert_true(_utf8(_bytes(0xED, 0x9F, 0xBF)))
    assert_true(_utf8(_bytes(0xEE, 0x80, 0x80)))
    assert_true(_utf8(_bytes(0xEF, 0xBF, 0xBF)))
    assert_true(_utf8(_bytes(0xF0, 0x90, 0x80, 0x80)))
    assert_true(_utf8(_bytes(0xF4, 0x8F, 0xBF, 0xBF)))


def test_a_byte_that_starts_no_sequence_is_refused() raises:
    """0x80 alone, 0xFF, 0xFE and 0xF8 start nothing.

    Catches: a lone continuation byte or an impossible lead taken as text."""
    assert_false(_utf8(_bytes(0x80)))
    assert_false(_utf8(_bytes(0xBF)))
    assert_false(_utf8(_bytes(0xFF)))
    assert_false(_utf8(_bytes(0xFE)))
    assert_false(_utf8(_bytes(0xF8, 0x88, 0x80, 0x80, 0x80)))
    assert_false(_utf8(_bytes(0xF5, 0x80, 0x80, 0x80)))


def test_an_overlong_form_is_refused() raises:
    """A code point written in more bytes than it needs is not UTF-8.

    Catches: `C0 80` for NUL, `C1 81` for `A`, `E0 80 80`, `E0 9F BF` and
    `F0 80 80 80` taken as text."""
    assert_false(_utf8(_bytes(0xC0, 0x80)))
    assert_false(_utf8(_bytes(0xC1, 0x81)))
    assert_false(_utf8(_bytes(0xE0, 0x80, 0x80)))
    assert_false(_utf8(_bytes(0xE0, 0x9F, 0xBF)))
    assert_false(_utf8(_bytes(0xF0, 0x80, 0x80, 0x80)))
    assert_false(_utf8(_bytes(0xF0, 0x8F, 0xBF, 0xBF)))


def test_a_surrogate_and_a_value_past_u10ffff_are_refused() raises:
    """U+D800 and U+DFFF are surrogates, and `F4 90 80 80` is U+110000.

    Catches: a check of the shape of the bytes only."""
    assert_false(_utf8(_bytes(0xED, 0xA0, 0x80)))
    assert_false(_utf8(_bytes(0xED, 0xBF, 0xBF)))
    assert_false(_utf8(_bytes(0xF4, 0x90, 0x80, 0x80)))
    assert_false(_utf8(_bytes(0xF4, 0xBF, 0xBF, 0xBF)))


def test_a_cut_or_broken_sequence_is_refused() raises:
    """A sequence that ends early, or whose continuation byte is not one, is
    refused wherever it sits in the text.

    Catches: a validator that reads past the end or accepts a lead followed
    by a plain byte."""
    assert_false(_utf8(_bytes(0xC2)))
    assert_false(_utf8(_bytes(0xE2, 0x82)))
    assert_false(_utf8(_bytes(0xF0, 0x90, 0x80)))
    assert_false(_utf8(_bytes(0xC2, 0x41)))
    assert_false(_utf8(_bytes(0xE2, 0x41, 0x82)))
    assert_false(_utf8(_bytes(0xE2, 0x82, 0x41)))
    assert_false(_utf8(_bytes(0xF0, 0x90, 0x80, 0x41)))
    assert_false(_utf8(_bytes(0x61, 0x62, 0xE2, 0x82)))
    assert_false(_utf8(_bytes(0xE2, 0x82, 0xAC, 0xE2)))


# ---- octal ------------------------------------------------------------------


def test_octal_pads_with_zeros_to_the_width() raises:
    """A mode shows as four octal digits: 0o644 as `0644`, 0 as `0000`, 7 as
    `0007`.

    Catches: a mode printed without its padding, which reads as another mode."""
    assert_equal(octal(0o644, 4), "0644")
    assert_equal(octal(0o664, 4), "0664")
    assert_equal(octal(0o602, 4), "0602")
    assert_equal(octal(0, 4), "0000")
    assert_equal(octal(7, 4), "0007")
    assert_equal(octal(0o7777, 4), "7777")


def test_octal_does_not_cut_a_value_wider_than_the_width() raises:
    """A value of more digits than the width shows whole; a width of 1 pads
    nothing.

    Catches: a padding that truncates, hiding the setuid and sticky bits."""
    assert_equal(octal(0o17777, 4), "17777")
    assert_equal(octal(8, 1), "10")
    assert_equal(octal(0o755, 1), "755")
    assert_equal(octal(0, 1), "0")
    assert_equal(octal(0o10, 4), "0010")


# ---- debug_quoted -----------------------------------------------------------


def test_a_plain_text_is_quoted_as_it_is() raises:
    """Text with nothing to escape is put between double quotes; the empty text
    gives two.

    Catches: a quote left off, which makes an id error unreadable."""
    assert_equal(debug_quoted("web-04"), "\"web-04\"")
    assert_equal(debug_quoted(""), "\"\"")
    assert_equal(debug_quoted("Web 04"), "\"Web 04\"")


def test_a_quote_and_a_backslash_are_escaped() raises:
    """`\"` and a backslash get a backslash before them; a single quote does
    not (Rust escapes it for a `char`, not for a `str`).

    Catches: a quote that ends the shown text early, and an over-escaped `'`."""
    assert_equal(debug_quoted("a\"b"), "\"a\\\"b\"")
    assert_equal(debug_quoted("a\\b"), "\"a\\\\b\"")
    assert_equal(debug_quoted("it's"), "\"it's\"")
    assert_equal(debug_quoted("\\\""), "\"\\\\\\\"\"")


def test_a_line_break_a_tab_and_a_nul_have_names() raises:
    """Newline, carriage return, tab and NUL show as `\\n`, `\\r`, `\\t`, `\\0`.

    Catches: a raw line break inside an error message."""
    assert_equal(debug_quoted("a\nb"), "\"a\\nb\"")
    assert_equal(debug_quoted("a\rb"), "\"a\\rb\"")
    assert_equal(debug_quoted("a\tb"), "\"a\\tb\"")
    assert_equal(debug_quoted(_text(0x61, 0x00, 0x62)), "\"a\\0b\"")


def test_other_control_bytes_show_as_a_braced_lower_case_hex_escape() raises:
    """0x01 shows as `\\u{1}`, 0x1B as `\\u{1b}`, 0x1F as `\\u{1f}` and DEL as
    `\\u{7f}`, with no padding and in lower case.

    Catches: padded or upper-case hex, and DEL left raw."""
    assert_equal(debug_quoted(_text(0x01)), "\"\\u{1}\"")
    assert_equal(debug_quoted(_text(0x1B)), "\"\\u{1b}\"")
    assert_equal(debug_quoted(_text(0x1F)), "\"\\u{1f}\"")
    assert_equal(debug_quoted(_text(0x7F)), "\"\\u{7f}\"")
    assert_equal(debug_quoted(_text(0x08)), "\"\\u{8}\"")
    assert_equal(debug_quoted(_text(0x0B)), "\"\\u{b}\"")


def test_a_printable_character_is_not_escaped() raises:
    """0x20 and 0x7E are the bounds of what stays; text beyond ASCII stays as
    it is.

    Catches: an escape range that takes the space or `~`, or non-ASCII text."""
    assert_equal(debug_quoted(" ~"), "\" ~\"")
    assert_equal(debug_quoted("café"), "\"café\"")
    assert_equal(debug_quoted("😀"), "\"😀\"")


def main() raises:
    test_lines_of_nothing_are_none()
    test_a_final_newline_does_not_make_a_last_empty_line()
    test_a_text_without_a_newline_is_one_line()
    test_empty_lines_between_lines_are_kept_in_place()
    test_a_carriage_return_before_the_newline_is_dropped()
    test_only_one_carriage_return_goes_and_only_before_a_newline()
    test_other_line_breaks_are_not_line_ends()
    test_trim_removes_ascii_white_space_from_both_ends()
    test_trim_of_only_white_space_is_empty()
    test_trim_removes_each_unicode_white_space()
    test_trim_keeps_characters_that_are_not_white_space()
    test_trim_keeps_multibyte_text_inside()
    test_text_that_is_whole_utf8_is_taken()
    test_a_byte_that_starts_no_sequence_is_refused()
    test_an_overlong_form_is_refused()
    test_a_surrogate_and_a_value_past_u10ffff_are_refused()
    test_a_cut_or_broken_sequence_is_refused()
    test_octal_pads_with_zeros_to_the_width()
    test_octal_does_not_cut_a_value_wider_than_the_width()
    test_a_plain_text_is_quoted_as_it_is()
    test_a_quote_and_a_backslash_are_escaped()
    test_a_line_break_a_tab_and_a_nul_have_names()
    test_other_control_bytes_show_as_a_braced_lower_case_hex_escape()
    test_a_printable_character_is_not_escaped()
    print("test_text: PASS")
