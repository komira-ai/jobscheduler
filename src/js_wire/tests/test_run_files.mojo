# =============================================================================
# test_run_files.mojo: run files on a start (`RunFile`, `validate_files`).
#
# The port of crates/js-agent-wire/tests/run_files.rs, the parts that need no
# `JobSpec`: the bounds at their edges, the secrecy of the contents and the
# shape of a file on the wire.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.error import Rule, ValidationError
from js_wire.files import RunFile, validate_files
from js_wire.limits import (
    MAX_ROOT_NAME_LEN,
    MAX_RUN_FILE_LEN,
    MAX_RUN_FILE_NAME_LEN,
    MAX_RUN_FILES,
    MAX_RUN_FILES_TOTAL_BYTES,
)
from js_wire.refusal import INVALID_FILE


def _long(n: Int) -> String:
    return String("a") * n


def _fault(files: List[RunFile]) -> Optional[ValidationError]:
    try:
        validate_files(files)
    except e:
        return Optional[ValidationError](e)
    return None


def _one(name: String, contents: String) -> List[RunFile]:
    var files = List[RunFile]()
    files.append(RunFile(name.copy(), contents.copy()))
    return files^


def _passes(files: List[RunFile]) raises:
    assert_true(not Bool(_fault(files)))


def _refused(files: List[RunFile], rule: Rule) raises:
    var fault = _fault(files)
    assert_true(Bool(fault))
    var e = fault.value()
    assert_equal(String(e.field), "files")
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(INVALID_FILE))


def test_the_number_of_files_is_bounded() raises:
    """The cap on the number of files passes and one over is `too-many` under
    `invalid-file`."""
    var many = List[RunFile]()
    for i in range(MAX_RUN_FILES):
        many.append(RunFile(String("f") + String(i), "x"))
    _passes(many)
    many.append(RunFile("last", "x"))
    _refused(many, Rule.TooMany)


def test_names_follow_the_root_name_grammar() raises:
    """A name follows the grammar of a mount root name: `[A-Za-z0-9._-]`,
    leading alphanumeric, at most the cap; the cap passes and one over, an
    empty name, a path separator, a dot-dot, a leading dot or dash, a space, a
    NUL and a backslash are refused."""
    assert_equal(MAX_RUN_FILE_NAME_LEN, MAX_ROOT_NAME_LEN)
    _passes(_one(_long(MAX_RUN_FILE_NAME_LEN), "x"))
    _passes(_one("put-url_1.txt", "x"))
    _refused(_one(_long(MAX_RUN_FILE_NAME_LEN + 1), "x"), Rule.TooLong)
    _refused(_one("", "x"), Rule.Empty)
    var bad: List[String] = [
        "a/b",
        "..",
        ".hidden",
        "-x",
        "a b",
        String("a") + chr(0) + "b",
        "/etc/passwd",
        "a\\b",
    ]
    for name in bad:
        _refused(_one(name, "x"), Rule.BadChars)


def test_a_name_is_unique() raises:
    """A name used twice is a duplicate."""
    var files = List[RunFile]()
    files.append(RunFile("a", "1"))
    files.append(RunFile("b", "2"))
    files.append(RunFile("a", "3"))
    _refused(files, Rule.Duplicate)


def test_names_differing_only_in_case_are_duplicates() raises:
    """Names that differ only in case are duplicates (`Token` and `token`),
    while two names that differ in more than case pass."""
    var files = List[RunFile]()
    files.append(RunFile("Token", "1"))
    files.append(RunFile("token", "2"))
    _refused(files, Rule.Duplicate)
    var apart = List[RunFile]()
    apart.append(RunFile("token", "1"))
    apart.append(RunFile("token2", "2"))
    _passes(apart)


def test_one_file_is_bounded_and_holds_no_nul() raises:
    """One file's contents: the cap passes, one over is refused, and a NUL is
    refused at any position; text that is not printable is allowed."""
    _passes(_one("a", _long(MAX_RUN_FILE_LEN)))
    _refused(_one("a", _long(MAX_RUN_FILE_LEN + 1)), Rule.TooLong)
    var nul = chr(0)
    var texts: List[String] = [nul, "ab" + nul, nul + "ab", "a" + nul + "b"]
    for text in texts:
        _refused(_one("a", text), Rule.BadChars)
    _passes(_one("a", "line\n\ttab"))


def test_the_total_is_bounded() raises:
    """The sum of all contents: exactly the cap passes (files of the
    single-file cap), one byte more is refused although every file is within
    its own cap."""
    var each = MAX_RUN_FILE_LEN
    var n = MAX_RUN_FILES_TOTAL_BYTES // each
    assert_equal(n * each, MAX_RUN_FILES_TOTAL_BYTES)
    var at_cap = List[RunFile]()
    for i in range(n):
        at_cap.append(RunFile(String("f") + String(i), _long(each)))
    _passes(at_cap)
    var over = List[RunFile]()
    for i in range(n - 1):
        over.append(RunFile(String("f") + String(i), _long(each)))
    over.append(RunFile("last", _long(each - 1)))
    over.append(RunFile("one-more", "xx"))
    _refused(over, Rule.TooLong)


def test_the_standalone_check_agrees_with_the_spec() raises:
    """The standalone check gives `invalid-file` for a repeated name and passes
    an empty list."""
    var bad = List[RunFile]()
    bad.append(RunFile("a", "1"))
    bad.append(RunFile("a", "2"))
    _refused(bad, Rule.Duplicate)
    _passes(List[RunFile]())


def test_debug_never_shows_the_contents() raises:
    """The text of a file holds its name and the length of its contents and
    never the contents; the error text of a bad file repeats neither the name
    nor the contents."""
    var secret = "https://store.example/put?sig=SECRET-VALUE-123"
    var file = RunFile("put-url", secret)
    var shown = String(file)
    assert_equal(
        shown,
        String('RunFile { name: "put-url", contents_len: ')
        + String(secret.byte_length())
        + ", .. }",
    )
    assert_true("SECRET-VALUE" not in shown)
    var quoted = String(RunFile('a"b', ""))
    assert_equal(quoted, 'RunFile { name: "a\\"b", contents_len: 0, .. }')
    var fault = _fault(_one("secret-name", secret + chr(0)))
    var text = String(fault.value())
    assert_equal(text, "files holds a character that is not allowed")
    assert_true("SECRET-VALUE" not in text)
    assert_true("secret-name" not in text)


def test_a_file_reads_and_writes_its_two_members() raises:
    """A file encodes as `{"name":..,"contents":..}` in that order, reads
    back, ignores an unknown member, and is refused when either member is
    absent or not a string, or when it is not an object."""
    var file = RunFile("a", 'x"y')
    var buf = List[UInt8]()
    file.write_json(buf)
    assert_equal(text_of(buf), '{"name":"a","contents":"x\\"y"}')
    var back = RunFile.from_json(parse_document(text_of(buf)))
    assert_equal(back.name, "a")
    assert_equal(back.contents, 'x"y')
    var later = RunFile.from_json(parse_document('{"name":"a","contents":"","later":1}'))
    assert_equal(later.contents, "")
    var bodies: List[String] = [
        '{"name":"a"}',
        '{"contents":"x"}',
        '{"name":1,"contents":"x"}',
        '{"name":"a","contents":null}',
        "[]",
    ]
    for body in bodies:
        var refused = False
        try:
            _ = RunFile.from_json(parse_document(body))
        except e:
            refused = True
        assert_true(refused)


def main() raises:
    test_the_number_of_files_is_bounded()
    test_names_follow_the_root_name_grammar()
    test_a_name_is_unique()
    test_names_differing_only_in_case_are_duplicates()
    test_one_file_is_bounded_and_holds_no_nul()
    test_the_total_is_bounded()
    test_the_standalone_check_agrees_with_the_spec()
    test_debug_never_shows_the_contents()
    test_a_file_reads_and_writes_its_two_members()
    print("test_run_files: PASS")
