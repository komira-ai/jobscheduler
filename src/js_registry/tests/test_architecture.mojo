# Ported from crates/js-registry/tests/architecture.rs. The registry places nothing itself: it books nothing, and the
# engine of its placer places the jobs. This reads the package's own Mojo sources (BUCK stages them in the test's
# directory as registry_src/*.mojo) and fails when the code (not a comment, a docstring or a string) names one of the
# ways the registry used to place by itself:
#
#   - the first-free picker (`start_where`) and the gate that refused a class that shares a host for want of a placer
#     (`class_gate`);
#   - the deadline give-up (`keep_or_move`, `gives_up`, `give_up`) with its cap (`max_reserve_attempts`,
#     `reserve_deadline`).
#
# Difference from Rust: the scanner reads Mojo, so a comment starts with `#`, a string is `"..."` or `'...'` (which
# ends at the line's end when unterminated) or a triple-quoted block, and there are no lifetimes or raw strings.

from std.os import listdir
from std.os.path import isdir
from std.testing import assert_equal, assert_true

comptime ROOT = "registry_src"


def banned() -> List[String]:
    """The names the registry's code must not use."""
    return [
        "start_where",
        "class_gate",
        "keep_or_move",
        "gives_up",
        "give_up",
        "max_reserve_attempts",
        "reserve_deadline",
    ]


def is_ident(c: UInt8) -> Bool:
    """Whether the byte can be part of a name."""
    return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c >= 128


def line_end(bytes: Span[UInt8, _], at: Int) -> Int:
    """Where the line that holds `at` ends: at its line break, which stays code."""
    var i = at
    while i < len(bytes) and bytes[i] != 10:
        i += 1
    return i


def triple_end(bytes: Span[UInt8, _], at: Int, quote: UInt8) -> Int:
    """Just past the triple-quoted block opened at `at`."""
    var i = at + 3
    while i + 2 < len(bytes):
        if bytes[i] == 92:
            i += 2
        elif bytes[i] == quote and bytes[i + 1] == quote and bytes[i + 2] == quote:
            return i + 3
        else:
            i += 1
    return len(bytes)


def string_end(bytes: Span[UInt8, _], at: Int, quote: UInt8) -> Int:
    """Just past the string opened at `at`, or where its line ends when it is not closed."""
    var i = at + 1
    while i < len(bytes) and bytes[i] != 10:
        if bytes[i] == 92:
            i += 2
        elif bytes[i] == quote:
            return i + 1
        else:
            i += 1
    return line_end(bytes, min(i, len(bytes)))


def code_of(text: String) -> List[UInt8]:
    """`text` with its comments, docstrings and string literals blanked to spaces, line breaks kept: what is left is
    code."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var at = 0
    while at < len(bytes):
        var c = bytes[at]
        var end = -1
        if c == 35:
            end = line_end(bytes, at)
        elif c == 34 or c == 39:
            var triple = at + 2 < len(bytes) and bytes[at + 1] == c and bytes[at + 2] == c
            if triple:
                end = triple_end(bytes, at, c)
            else:
                end = string_end(bytes, at, c)
        if end < 0:
            out.append(c)
            at += 1
        else:
            end = min(end, len(bytes))
            for i in range(at, end):
                out.append(UInt8(10) if bytes[i] == 10 else UInt8(32))
            at = end
    return out^


def found_in_line(code: List[UInt8], start: Int, stop: Int, name: String, line: Int, mut found: List[String]):
    """Adds `line:name` to `found` for each use of `name` as a whole word within `code[start:stop]`."""
    var want = name.as_bytes()
    var i = start
    while i + len(want) <= stop:
        var same = True
        for k in range(len(want)):
            if code[i + k] != want[k]:
                same = False
                break
        if same:
            var before = i > start and is_ident(code[i - 1])
            var after = i + len(want) < stop and is_ident(code[i + len(want)])
            if not before and not after:
                found.append(String(line) + ":" + name)
            i += len(want)
        else:
            i += 1


def violations(text: String) -> List[String]:
    """Every banned name the code of `text` uses as a whole word, as `line:name` (line from 1), by line and, within
    a line, in the order of `banned`."""
    var code = code_of(text)
    var names = banned()
    var found = List[String]()
    var start = 0
    var line = 1
    while start <= len(code):
        var stop = start
        while stop < len(code) and code[stop] != 10:
            stop += 1
        for name in names:
            found_in_line(code, start, stop, name, line, found)
        start = stop + 1
        line += 1
    return found^


def sorted_names(var names: List[String]) -> List[String]:
    """`names` in order."""
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


def sources(dir: String, prefix: String) raises -> List[String]:
    """Every `.mojo` file under `dir`, as its path below ROOT, in path order."""
    var files = List[String]()
    for name in sorted_names(listdir(dir)):
        var path = dir + "/" + name
        var shown = prefix + name
        if isdir(path):
            files.extend(sources(path, shown + "/"))
        elif name.endswith(".mojo"):
            files.append(shown)
    return files^


def check_found(text: String, want: List[String]) raises:
    """Asserts that the violations of `text` are exactly `want`."""
    var got = violations(text)
    assert_equal(len(got), len(want), String(", ").join(got))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# (ported)
def test_the_registry_holds_no_first_free_picker_and_no_deadline_give_up() raises:
    var files = sources(ROOT, "")
    for guarded in ["registry.mojo", "placer.mojo", "whole.mojo"]:
        var read = False
        for file in files:
            if file == guarded:
                read = True
        assert_true(read, String(guarded) + " not read")
    var found = List[String]()
    for file in files:
        with open(ROOT + "/" + file, "r") as f:
            var text = f.read()
            for hit in violations(text):
                found.append(file + ":" + hit)
    assert_equal(len(found), 0, String("\n").join(found))


# (ported)
def test_a_first_free_call_or_a_give_up_in_code_is_found() raises:
    var text = String(
        "def start(book: HostBook):\n"
        "    var gate = HostBook.class_gate(classes, spec)\n"
        "    book.start_where(spec, gate, eligible)\n"
        "def pass_(): ctx.keep_or_move(id); mark.gives_up(); give_up(id)\n"
        "var cap = settings.max_reserve_attempts + reserve_deadline(wall)\n"
    )
    var want = List[String]()
    want.append("2:class_gate")
    want.append("3:start_where")
    want.append("4:keep_or_move")
    want.append("4:gives_up")
    want.append("4:give_up")
    want.append("5:max_reserve_attempts")
    want.append("5:reserve_deadline")
    check_found(text, want)


# (ported)
def test_a_banned_name_in_prose_or_inside_a_longer_name_is_not_found() raises:
    var text = String(
        "# the old start_where picker\n"
        'def f():\n    """gives_up was removed\n    keep_or_move and give_up\n    """\n'
        "var a = 1\n"
        'var s = "class_gate \\" start_where"\n'
        "var n = record.give_ups + start_where_else\n"
        "book.start_over(spec, gate, eligible)  # not start_where\n"
        "start_where()\n"
    )
    var want = List[String]()
    want.append("10:start_where")
    check_found(text, want)


# (ported)
def test_a_quote_in_a_character_literal_hides_no_code_after_it() raises:
    var text = String(
        "var q = '\"'; start_where()\n"
        "var e = '\\''; class_gate()\n"
        'var r = """keep_or_move " give_up"""; gives_up()\n'
        "var u = 'open start_where\n"
        "reserve_deadline(x)\n"
    )
    var want = List[String]()
    want.append("1:start_where")
    want.append("2:class_gate")
    want.append("3:gives_up")
    want.append("5:reserve_deadline")
    check_found(text, want)


def main() raises:
    test_the_registry_holds_no_first_free_picker_and_no_deadline_give_up()
    print("test_the_registry_holds_no_first_free_picker_and_no_deadline_give_up: PASS")
    test_a_first_free_call_or_a_give_up_in_code_is_found()
    print("test_a_first_free_call_or_a_give_up_in_code_is_found: PASS")
    test_a_banned_name_in_prose_or_inside_a_longer_name_is_not_found()
    print("test_a_banned_name_in_prose_or_inside_a_longer_name_is_not_found: PASS")
    test_a_quote_in_a_character_literal_hides_no_code_after_it()
    print("test_a_quote_in_a_character_literal_hides_no_code_after_it: PASS")
