# =============================================================================
# test_help_goldens.mojo: the help of every command of `js` equals the text the
# Rust program prints, byte for byte.
#
# The goldens are crates/js-cli/tests/cli/goldens/job_help/*.txt, staged from
# `//crates/js-cli:job_help.*`: the `--help` output of the program, of each
# group and of each command, which the Rust test `job_help_text_matches_goldens`
# holds the Rust program to.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_cli import help_text

comptime _DIR = "golden/job_help/"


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


@fieldwise_init
struct _Golden(Copyable, Movable):
    """A command's words and the file holding its help."""

    var words: List[String]
    var file: String


def _goldens() -> List[_Golden]:
    var all = List[_Golden]()
    all.append(_Golden([], "js.txt"))
    all.append(_Golden(["job"], "js-job.txt"))
    all.append(_Golden(["job", "submit"], "js-job-submit.txt"))
    all.append(_Golden(["job", "get"], "js-job-get.txt"))
    all.append(_Golden(["job", "list"], "js-job-list.txt"))
    all.append(_Golden(["job", "cancel"], "js-job-cancel.txt"))
    all.append(_Golden(["job", "result"], "js-job-result.txt"))
    all.append(_Golden(["job", "logs"], "js-job-logs.txt"))
    all.append(_Golden(["job", "wait"], "js-job-wait.txt"))
    all.append(_Golden(["job", "follow"], "js-job-follow.txt"))
    all.append(_Golden(["job", "run"], "js-job-run.txt"))
    all.append(_Golden(["host"], "js-host.txt"))
    all.append(_Golden(["host", "list"], "js-host-list.txt"))
    all.append(_Golden(["host", "cordon"], "js-host-cordon.txt"))
    all.append(_Golden(["host", "uncordon"], "js-host-uncordon.txt"))
    all.append(_Golden(["host", "host-taint"], "js-host-host-taint.txt"))
    all.append(_Golden(["host", "retire"], "js-host-retire.txt"))
    all.append(_Golden(["pool"], "js-pool.txt"))
    all.append(_Golden(["pool", "list"], "js-pool-list.txt"))
    all.append(_Golden(["provider"], "js-provider.txt"))
    all.append(_Golden(["provider", "list"], "js-provider-list.txt"))
    all.append(_Golden(["usage"], "js-usage.txt"))
    all.append(_Golden(["call"], "js-call.txt"))
    return all^


def test_every_help_text_equals_the_rust_golden() raises:
    var all = _goldens()
    assert_equal(len(all), 23)
    for i in range(len(all)):
        var difference = _first_difference(help_text(all[i].words), _read(String(_DIR, all[i].file)))
        if difference.byte_length() > 0:
            raise Error(String(_DIR, all[i].file, ": ", difference))


def test_a_difference_is_named_by_its_first_line() raises:
    assert_equal(_first_difference("a\nb\n", "a\nb\n"), "")
    assert_equal(_first_difference("a\nx\nc\n", "a\nb\nc\n"), "line 2: got 'x', want 'b'")
    assert_equal(_first_difference("a\nb", "a\nb\n"), "line 3: got 2 lines, want 3")
    assert_true(_first_difference("a\nb \n", "a\nb\n").byte_length() > 0)


def test_the_help_of_a_word_that_names_no_command_is_empty() raises:
    assert_equal(help_text(["lease"]), "")
    assert_equal(help_text(["job", "lease"]), "")
    assert_equal(help_text(["job", "get", "extra"]), "")


def test_a_help_text_has_no_line_but_its_notes_with_only_spaces() raises:
    # clap separates a flag's notes from its text with a line of ten spaces,
    # and writes no other line of spaces.
    var text = help_text(["job", "follow"])
    var lines = _lines(text)
    var spaces = 0
    for i in range(len(lines)):
        if lines[i].byte_length() > 0 and lines[i].strip().byte_length() == 0:
            assert_equal(lines[i], "          ")
            spaces += 1
    assert_equal(spaces, 1)
    assert_false("\r" in text)


def main() raises:
    test_every_help_text_equals_the_rust_golden()
    test_a_difference_is_named_by_its_first_line()
    test_the_help_of_a_word_that_names_no_command_is_empty()
    test_a_help_text_has_no_line_but_its_notes_with_only_spaces()
