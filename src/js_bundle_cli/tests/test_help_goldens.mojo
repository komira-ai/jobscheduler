# =============================================================================
# test_help_goldens.mojo: the help pages and the usage errors of `js-bundle`
# equal the text the Rust program prints, byte for byte.
#
# The goldens are crates/js-bundle-cli/tests/goldens/{help,usage}/*.txt, staged
# from `//crates/js-bundle-cli:help.*` and `usage.*`: what clap prints for each
# command line below, which the Rust test `help_pages_and_usage_errors_match_the_goldens`
# (tests/help.rs) holds the Rust program to, with the same table. A help page
# (`--help`, `-h`, `help <verb>`) is on stdout with exit 0 and nothing on
# stderr; a usage error is on stderr with exit 2 and nothing on stdout.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle_cli.testing import run, words

comptime _DIR = "golden/"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _lines(text: String) -> List[String]:
    """The lines of `text`, split at each line feed (the text after the last one is the final line)."""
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
    """Empty when equal, else the number of the first differing line and both lines."""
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
struct _Case(Copyable, Movable):
    """The words after the program's name, the file holding what it prints, and whether that is a help page."""

    var golden: String
    var args: List[String]
    var help: Bool


def _pack(*flags: String) -> List[String]:
    """`pack` with its four required flags and then `flags`, so the flag under test is the one refused."""
    var args = words("pack", "--out", "o", "--name", "n", "--bundle-version", "1.0.0", "--os-version", "14.0")
    for k in range(len(flags)):
        args.append(flags[k])
    return args^


def _cases() -> List[_Case]:
    var cases = List[_Case]()
    cases.append(_Case("help/js-bundle.txt", words("--help"), True))
    cases.append(_Case("help/js-bundle-pack.txt", words("pack", "--help"), True))
    cases.append(_Case("help/js-bundle-inspect.txt", words("inspect", "--help"), True))
    cases.append(_Case("help/js-bundle-verify.txt", words("verify", "--help"), True))
    cases.append(_Case("help/js-bundle-push.txt", words("push", "--help"), True))
    cases.append(_Case("help/js-bundle.short.txt", words("-h"), True))
    cases.append(_Case("help/js-bundle-pack.short.txt", words("pack", "-h"), True))
    cases.append(_Case("help/js-bundle-inspect.short.txt", words("inspect", "-h"), True))
    cases.append(_Case("help/js-bundle-verify.short.txt", words("verify", "-h"), True))
    cases.append(_Case("help/js-bundle-push.short.txt", words("push", "-h"), True))
    cases.append(_Case("help/help-pack.txt", words("help", "pack"), True))
    cases.append(_Case("help/help-push.txt", words("help", "push"), True))
    cases.append(_Case("help/help.txt", words("help"), True))
    cases.append(_Case("usage/no-verb.txt", List[String](), False))
    cases.append(_Case("usage/unknown-verb.txt", words("frob"), False))
    cases.append(_Case("usage/unknown-flag.txt", words("pack", "--bogus"), False))
    cases.append(_Case("usage/pack-missing-required.txt", words("pack"), False))
    cases.append(_Case("usage/inspect-no-layout.txt", words("inspect"), False))
    cases.append(_Case("usage/inspect-two-layouts.txt", words("inspect", "a", "b"), False))
    cases.append(_Case("usage/verify-no-scratch.txt", words("verify", "x"), False))
    cases.append(_Case("usage/push-no-to.txt", words("push", "x"), False))
    cases.append(_Case("usage/push-user-without-password-file.txt", words("push", "x", "--to", "r/p:1", "--user", "u"), False))
    cases.append(_Case("usage/push-password-file-without-user.txt", words("push", "x", "--to", "r/p:1", "--password-file", "f"), False))
    cases.append(_Case("usage/pack-env-unknown-op.txt", _pack("--env", "frob:X=1"), False))
    cases.append(_Case("usage/pack-env-no-op.txt", _pack("--env", "nothing"), False))
    cases.append(_Case("usage/pack-env-no-value.txt", _pack("--env", "set"), False))
    cases.append(_Case("usage/pack-read-unknown.txt", _pack("--read", "disk"), False))
    cases.append(_Case("usage/pack-network-unknown.txt", _pack("--network", "wide"), False))
    cases.append(_Case("usage/pack-entrypoint-shape.txt", _pack("--entrypoint", "tool"), False))
    cases.append(_Case("usage/pack-tree-shape.txt", _pack("--tree", "main"), False))
    cases.append(_Case("usage/pack-license-shape.txt", _pack("--license", "MIT"), False))
    cases.append(_Case("usage/pack-annotation-shape.txt", _pack("--annotation", "k"), False))
    cases.append(_Case("usage/pack-out-twice.txt", _pack("--out", "p"), False))
    cases.append(_Case("usage/pack-network-twice.txt", _pack("--network", "on", "--network", "off"), False))
    cases.append(_Case("usage/inspect-digest-without-value.txt", words("inspect", "x", "--digest"), False))
    cases.append(_Case("usage/verify-scratch-without-value.txt", words("verify", "x", "--scratch"), False))
    return cases^


def test_every_help_page_and_usage_error_is_its_golden() raises:
    """Each of the 36 command lines prints its golden: a help page on stdout, exit 0, stderr empty;
    a usage error on stderr, exit 2, stdout empty."""
    var cases = _cases()
    assert_equal(len(cases), 36)
    var differing = List[String]()
    for one in cases:
        var want = _read(_DIR + one.golden)
        assert_true(want.byte_length() > 0, one.golden + " is empty")
        var ran = run(one.args)
        var got = ran.out if one.help else ran.err
        var other = ran.err if one.help else ran.out
        assert_equal(ran.status, 0 if one.help else 2, one.golden)
        assert_equal(other, "", one.golden)
        var difference = _first_difference(got, want)
        if difference.byte_length() > 0:
            differing.append(one.golden + " " + difference)
    assert_equal(len(differing), 0, "\n".join(differing))


def test_the_program_help_names_the_program_and_ends_in_a_line_feed() raises:
    """The program's help starts with its one-line description, its `Usage:` names `js-bundle`, and it ends in a line feed."""
    var ran = run(words("--help"))
    assert_true(ran.out.startswith("`js-bundle`: pack a directory into a darwin bundle"), ran.out)
    assert_true(ran.out.find("Usage: js-bundle <COMMAND>").or_else(-1) >= 0, ran.out)
    assert_true(ran.out.endswith("\n"))
    assert_equal(ran.status, 0)


def test_help_of_a_verb_is_the_same_whichever_way_it_is_asked() raises:
    """`help pack` and `pack --help` print the same page; `-h` prints the short
    page, which for the program is shorter than `--help`'s (its first paragraph
    only, no second paragraph and no long option help), and for a verb whose
    flags have one-line texts is the same page."""
    assert_equal(run(words("help", "pack")).out, run(words("pack", "--help")).out)
    assert_equal(run(words("help", "push")).out, run(words("push", "--help")).out)
    var long = run(words("--help")).out
    var short = run(words("-h")).out
    assert_true(long.byte_length() > short.byte_length())
    assert_true(long.find("A bundle lives in an OCI image-layout directory").or_else(-1) >= 0, long)
    assert_true(short.find("A bundle lives in an OCI image-layout directory").or_else(-1) < 0, short)
    assert_equal(run(words("inspect", "-h")).out, run(words("inspect", "--help")).out)
    assert_equal(run(words("pack", "-h")).out, _read(_DIR + "help/js-bundle-pack.short.txt"))


def main() raises:
    test_every_help_page_and_usage_error_is_its_golden()
    test_the_program_help_names_the_program_and_ends_in_a_line_feed()
    test_help_of_a_verb_is_the_same_whichever_way_it_is_asked()
    print("test_help_goldens: PASS")
