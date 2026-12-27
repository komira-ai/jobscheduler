# =============================================================================
# test_help_goldens.mojo: the help of `js-mdm` and of each verb equals the text
# the Rust program prints, byte for byte.
#
# The goldens are crates/js-mdm/tests/goldens/help/*.txt, staged from
# `//crates/js-mdm:help.*`: the `--help` output of the program and of `fetch`,
# `install`, `tls` and `verify`, which the Rust test `help_text_matches_goldens`
# holds the Rust program to. Each is read from `golden/help/` and compared with
# what `cli_run` prints on stdout (exit 0, stderr empty).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_host_step import FakeHost
from js_mdm import StringOutput, cli_run
from js_mdm.fixtures import FakeNet, argv, fake_env

comptime _DIR = "golden/help/"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _lines(text: String) -> List[String]:
    """The lines of `text`, split at each line feed (the text after the last one
    is the final line, empty when the text ends in one)."""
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


def _help(words: List[String]) raises -> String:
    """What `js-mdm <words> --help` prints on stdout; it exits 0 and prints
    nothing on stderr."""
    var env = fake_env(FakeHost(1000), FakeNet.empty())
    var args = words.copy()
    args.append("--help")
    var out = StringOutput()
    var err = StringOutput()
    assert_equal(cli_run(args, env, out, err), 0, String(len(words)) + " words")
    assert_equal(err.text(), "")
    return out.text()


def _check(file: String, words: List[String]) raises:
    var want = _read(_DIR + file)
    var got = _help(words)
    var difference = _first_difference(got, want)
    assert_true(difference.byte_length() == 0, file + " " + difference)


def test_the_program_help_equals_its_golden() raises:
    _check("js-mdm.txt", List[String]())


def test_each_verb_help_equals_its_golden() raises:
    _check("js-mdm-fetch.txt", argv("fetch"))
    _check("js-mdm-install.txt", argv("install"))
    _check("js-mdm-tls.txt", argv("tls"))
    _check("js-mdm-verify.txt", argv("verify"))


def test_each_golden_names_its_command() raises:
    """Each golden holds the usage line of the command it is for, so an empty
    or swapped file is not a pass."""
    var files = argv("js-mdm.txt", "js-mdm-fetch.txt", "js-mdm-install.txt", "js-mdm-tls.txt", "js-mdm-verify.txt")
    var usage = argv(
        "Usage: js-mdm", "Usage: js-mdm fetch", "Usage: js-mdm install", "Usage: js-mdm tls", "Usage: js-mdm verify"
    )
    for i in range(len(files)):
        var text = _read(_DIR + files[i])
        assert_true(usage[i] in text, files[i] + ": " + text)


def main() raises:
    test_the_program_help_equals_its_golden()
    test_each_verb_help_equals_its_golden()
    test_each_golden_names_its_command()
