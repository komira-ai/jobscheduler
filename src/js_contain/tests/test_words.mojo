# =============================================================================
# test_words.mojo: the words of a container that did not run, and the text
# helpers its messages are made with.
#
# Ports these tests of crates/js-contain/src/oci/words.rs:
#   crun_words_are_its_error_records and
#   the_inits_report_is_read_in_cruns_words.
#
# Differences from the Rust tests: the helpers `text_lines`, `debug_quoted`,
# `valid_utf8`, `lossy_text` and `read_text_or_empty` have no Rust unit test
# (they are `str::lines`, `{:?}` and `read_to_string(..).unwrap_or_default()`
# there); they are tested here against what Rust does with the same text. The
# file test reads scratch files made by the test.
# =============================================================================

from std.os import remove, rmdir
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_contain.words import (
    crun_words,
    debug_quoted,
    init_words,
    lossy_text,
    read_text_or_empty,
    text_lines,
    valid_utf8,
)


def _log() -> String:
    return (
        '{"level":"warning","msg":"cgroup v1 is deprecated"}\n'
        + '{"level":"error","msg":"executable file `env` not found in $PATH:'
        + ' No such file or directory"}\n'
        + "not json at all\n"
        + '{"level":"fatal","msg":"open executable: Permission denied"}\n'
    )


def test_crun_words_are_its_error_records() raises:
    # Catches a warning taken for a failure (a lease with a warning in crun's
    # log is not a runtime failure), an error record lost, and a line that is
    # not a record breaking the rest.
    assert_equal(
        crun_words(_log()),
        "crun: executable file `env` not found in $PATH: No such file or"
        + " directory; crun: open executable: Permission denied",
    )
    assert_equal(crun_words(""), "")
    assert_equal(crun_words('{"level":"warning","msg":"x"}\n'), "")
    assert_equal(crun_words('{"level":"error"}\n'), "", "no message")


def test_a_record_is_read_by_its_last_member_and_only_a_string_level_counts() raises:
    # Catches a member named twice read by its first (serde_json keeps the
    # last), a level that is not a string taken as an error, a record that is
    # not an object breaking the reading, and a message that is not text.
    assert_equal(
        crun_words('{"level":"warning","level":"error","msg":"twice"}\n'),
        "crun: twice",
    )
    assert_equal(
        crun_words('{"level":"error","level":"warning","msg":"twice"}\n'), ""
    )
    assert_equal(crun_words('{"level":7,"msg":"x"}\n'), "")
    assert_equal(crun_words('["level","error"]\n'), "")
    assert_equal(crun_words('{"level":"error","msg":7}\n'), "")
    assert_equal(
        crun_words('{"level":"error","msg":"a"}\r\n{"level":"fatal","msg":"b"}'),
        "crun: a; crun: b",
        "a CRLF line and a last line without a newline",
    )


def test_the_inits_report_is_read_in_cruns_words() raises:
    # Catches the init's report being read as anything but crun's words for
    # the same failure, and an empty line becoming a word.
    assert_equal(init_words(""), "")
    assert_equal(
        init_words(
            "open executable: Permission denied\n\nexec container process `x`:"
            + " Text file busy\n"
        ),
        "crun: open executable: Permission denied; crun: exec container"
        + " process `x`: Text file busy",
    )


def test_lines_are_split_as_str_lines_splits_them() raises:
    # Catches a final empty line, a CR kept before its LF, a bare CR dropped,
    # and a text with no newline lost.
    assert_equal(len(text_lines("")), 0)
    assert_equal(len(text_lines("\n")), 1)
    assert_equal(text_lines("\n")[0], "")
    var two = text_lines("a\nb\n")
    assert_equal(len(two), 2)
    assert_equal(two[1], "b")
    var crlf = text_lines("a\r\nb")
    assert_equal(len(crlf), 2)
    assert_equal(crlf[0], "a")
    assert_equal(crlf[1], "b")
    assert_equal(text_lines("a\rb")[0], "a\rb", "a bare CR stays")
    assert_equal(len(text_lines("a\n\nb")), 3)


def test_a_string_is_quoted_as_rust_debug_quotes_it() raises:
    # Catches an unescaped quote or newline in a message that carries a file's
    # text (the text of an error names what it found).
    assert_equal(debug_quoted("lots\n"), '"lots\\n"')
    assert_equal(debug_quoted('say "x"\\'), '"say \\"x\\"\\\\"')
    assert_equal(debug_quoted("a\tb\r"), '"a\\tb\\r"')
    assert_equal(debug_quoted(""), '""')
    assert_equal(debug_quoted(chr(1)), '"\\u{01}"')
    assert_equal(debug_quoted("é"), '"é"')


def _bytes(values: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def test_utf8_is_checked_and_replaced_as_rust_does() raises:
    # Catches a truncated sequence, an overlong one, a surrogate and a byte
    # above 0xF4 taken as text.
    assert_true(valid_utf8(_bytes([104, 105])))
    assert_true(valid_utf8(_bytes([0xC3, 0xA9])))
    assert_true(valid_utf8(_bytes([0xF0, 0x9F, 0x98, 0x80])))
    assert_true(valid_utf8(List[UInt8]()))
    assert_false(valid_utf8(_bytes([0xC3])))
    assert_false(valid_utf8(_bytes([0xC0, 0x80])))
    assert_false(valid_utf8(_bytes([0xED, 0xA0, 0x80])))
    assert_false(valid_utf8(_bytes([0xE0, 0x80, 0x80])))
    assert_false(valid_utf8(_bytes([0xF4, 0x90, 0x80, 0x80])))
    assert_false(valid_utf8(_bytes([0xFF])))
    assert_equal(lossy_text(_bytes([104, 0xFF, 105])), "h" + chr(0xFFFD) + "i")
    assert_equal(lossy_text(_bytes([0xC3, 0xA9])), "é")


def _scratch() raises -> String:
    return realpath(mkdtemp())


def test_a_report_that_is_missing_or_not_text_says_nothing() raises:
    # Catches a missing report that raises, and one that is not UTF-8 read as
    # words (Rust's read_to_string fails on it and the default is "").
    var dir = _scratch()
    assert_equal(read_text_or_empty(dir + "/absent"), "")
    with open(dir + "/good", "w") as f:
        f.write("open executable: Permission denied\n")
    assert_equal(
        init_words(read_text_or_empty(dir + "/good")),
        "crun: open executable: Permission denied",
    )
    var junk = _bytes([0x6F, 0xFF, 0x6B])
    with open(dir + "/junk", "w") as f:
        f.write_bytes(Span(junk))
    assert_equal(read_text_or_empty(dir + "/junk"), "")
    remove(dir + "/good")
    remove(dir + "/junk")
    rmdir(dir)


def main() raises:
    test_crun_words_are_its_error_records()
    test_a_record_is_read_by_its_last_member_and_only_a_string_level_counts()
    test_the_inits_report_is_read_in_cruns_words()
    test_lines_are_split_as_str_lines_splits_them()
    test_a_string_is_quoted_as_rust_debug_quotes_it()
    test_utf8_is_checked_and_replaced_as_rust_does()
    test_a_report_that_is_missing_or_not_text_says_nothing()
    print("test_words: PASS")
