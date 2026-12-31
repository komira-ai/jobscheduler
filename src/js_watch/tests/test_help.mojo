# =============================================================================
# test_help.mojo: the help and the version of `js-watch` equal what the Rust
# program prints.
#
# The port of `the_program_answers_version` of crates/js-watch/tests/binary.rs
# (in process: a library test cannot start the program; `main.mojo` only
# forwards to `main_program`, and `buck2 build //src/js_watch:js-watch` builds
# it), and the Mojo half of crates/js-watch/tests/help.rs: the goldens are
# crates/js-watch/tests/goldens/*.txt, staged from `//crates/js-watch:tests/goldens/*`,
# the `--help` output of the program, of `run` and of `abort`, which the Rust
# test `help_text_matches_goldens` holds the Rust program to.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_watch import MemoryOutput, RecordingSleeper, run_with

comptime _DIR = "golden/help/"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _lines(text: String) -> List[String]:
    """The lines of `text`, split at each line feed (the text after the last
    one is the final line, empty when the text ends in one)."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == 10:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte=start : len(bytes)]))
    return out^


def _first_difference(got: String, want: String) -> String:
    """What differs between `got` and `want`: empty when they are equal, else
    the number of the first differing line and both lines."""
    if got == want:
        return String()
    var g = _lines(got)
    var w = _lines(want)
    var n = min(len(g), len(w))
    for i in range(n):
        if g[i] != w[i]:
            return String("line ", i + 1, ": got ", repr(g[i]), ", want ", repr(w[i]))
    return String("line ", n + 1, ": got ", len(g), " lines, want ", len(w))


def _args(*words: String) -> List[String]:
    var all = List[String]()
    for word in words:
        all.append(word.copy())
    return all^


@fieldwise_init
struct _Said(Copyable, Movable):
    var code: Int
    var out: String
    var err: String


def _run(args: List[String]) -> _Said:
    var out = MemoryOutput()
    var err = MemoryOutput()
    var sleeper = RecordingSleeper()
    var code = run_with(args.copy(), out.copy(), err.copy(), sleeper)
    return _Said(code, out.text(), err.text())


def _check(args: List[String], file: String) raises:
    var said = _run(args)
    assert_equal(said.code, 0, file)
    assert_equal(said.err, "", file)
    var difference = _first_difference(said.out, _read(String(_DIR, file)))
    if difference.byte_length() > 0:
        raise Error(String(_DIR, file, ": ", difference))


def test_every_help_text_equals_the_rust_golden() raises:
    _check(_args("--help"), "js-watch.txt")
    _check(_args("run", "--help"), "js-watch-run.txt")
    _check(_args("abort", "--help"), "js-watch-abort.txt")


def test_the_short_flag_and_the_help_command_print_the_same_help() raises:
    var long = _run(_args("--help"))
    var short = _run(_args("-h"))
    assert_equal(short.code, 0)
    assert_equal(short.out, long.out)
    var run = _run(_args("run", "-h"))
    assert_equal(run.out, _run(_args("run", "--help")).out)


def test_a_difference_is_named_by_its_first_line() raises:
    assert_equal(_first_difference("a\nb\n", "a\nb\n"), "")
    assert_equal(_first_difference("a\nx\nc\n", "a\nb\nc\n"), "line 2: got 'x', want 'b'")
    assert_equal(_first_difference("a\nb", "a\nb\n"), "line 3: got 2 lines, want 3")
    assert_true(_first_difference("a\nb \n", "a\nb\n").byte_length() > 0)


def test_the_program_answers_version() raises:
    var said = _run(_args("--version"))
    assert_equal(said.code, 0)
    assert_equal(said.err, "")
    assert_true(said.out.startswith("js-watch "), said.out)
    assert_true(said.out.endswith("\n"))
    assert_equal(len(said.out.split("\n")), 2)
    var short = _run(_args("-V"))
    assert_equal(short.out, said.out)


def test_a_help_text_has_no_carriage_return() raises:
    var said = _run(_args("abort", "--help"))
    assert_false("\r" in said.out)
    assert_true(said.out.endswith("\n"))


def main() raises:
    test_every_help_text_equals_the_rust_golden()
    test_the_short_flag_and_the_help_command_print_the_same_help()
    test_a_difference_is_named_by_its_first_line()
    test_the_program_answers_version()
    test_a_help_text_has_no_carriage_return()
    print("test_help: PASS")
