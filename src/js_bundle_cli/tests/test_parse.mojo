# =============================================================================
# test_parse.mojo: how the command line is read: the version, the one
# positional `<LAYOUT>` wherever it stands among the flags, the `--name=value`
# spelling, `--` and the streams of a run that cannot write.
#
# These are the cases of clap that `cli_flags` has no word for (no positional
# argument, one help layout), which the program reads itself as `js` does. The
# text of every refusal is held by test_help_goldens.mojo.
# =============================================================================

from std.sys import argv
from std.testing import assert_equal, assert_true

from js_bundle_cli import MemoryOutput, arguments_after_name, program_args, run_with
from js_bundle_cli.testing import (
    FakeServices,
    Scratch,
    TreeFlag,
    fs_exists,
    fs_mkdir,
    make_tree,
    pack_args,
    packed,
    run,
    words,
)


def test_version_prints_the_name_and_the_version() raises:
    """`--version` and `-V` are `js-bundle 0.1.0` on stdout, exit 0, stderr empty."""
    for flag in words("--version", "-V"):
        var ran = run(words(flag))
        assert_equal(ran.status, 0, flag)
        assert_equal(ran.out, "js-bundle 0.1.0\n", flag)
        assert_equal(ran.err, "", flag)


def test_the_layout_may_stand_before_or_after_the_flags() raises:
    """`inspect` prints the same manifest for `<layout> --digest D`,
    `--digest D <layout>`, `--digest=D <layout>` and `--digest D -- <layout>`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var first = run(words("inspect", made.layout, "--digest", made.digest))
    assert_equal(first.status, 0, first.err)
    assert_true(first.out.startswith("manifest " + made.digest + "\n"), first.out)
    assert_equal(run(words("inspect", "--digest", made.digest, made.layout)).out, first.out)
    assert_equal(run(words("inspect", "--digest=" + made.digest, made.layout)).out, first.out)
    assert_equal(run(words("inspect", "--digest", made.digest, "--", made.layout)).out, first.out)
    work.remove()


def test_a_flag_may_be_spelled_with_an_equals_sign() raises:
    """`--scratch=PATH` for `verify` and `--tree=NAME=DIR` for `pack` read as the
    two-word spellings; the value of `--tree` is split at its first `=` only."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var scratch = work.join("scratch")
    var verified = run(words("verify", made.layout, "--scratch=" + scratch))
    assert_equal(verified.status, 0, verified.err)
    var tree = work.join("tree2")
    fs_mkdir(tree)
    make_tree(tree, "a")
    var out = work.join("out2")
    var args = words(
        "pack", "--out=" + out, "--name=sample", "--bundle-version=1.0.0", "--os-version=14.0",
        "--tree=main=" + tree, "--license=main=MIT", "--source-url=main=https://example.invalid/main?a=b",
    )
    var ran = run(args)
    assert_equal(ran.status, 0, ran.err)
    assert_true(fs_exists(out))
    work.remove()


def test_help_is_taken_wherever_it_stands() raises:
    """`--help` after other flags and values of a verb prints that verb's help, exit 0."""
    var ran = run(words("pack", "--out", "o", "--help"))
    assert_equal(ran.status, 0, ran.err)
    assert_true(ran.out.find("Usage: js-bundle pack").or_else(-1) >= 0, ran.out)
    var verify = run(words("verify", "somewhere", "-h"))
    assert_equal(verify.status, 0, verify.err)
    assert_true(verify.out.find("Usage: js-bundle verify").or_else(-1) >= 0, verify.out)


def test_a_pack_with_the_flags_in_another_order_gives_the_same_digest() raises:
    """Flags may come in any order: the same bundle, the flags reversed by
    pair, has the same digest."""
    var work = Scratch()
    var tree = work.join("tree")
    fs_mkdir(tree)
    make_tree(tree, "a")
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("main", tree))
    var forward = run(pack_args(work.join("f"), trees))
    var args = words(
        "pack",
        "--source-url", "main=https://example.invalid/main",
        "--license", "main=MIT",
        "--tree", "main=" + tree,
        "--os-version", "14.0",
        "--bundle-version", "1.0.0",
        "--name", "sample",
        "--out", work.join("b"),
    )
    var backward = run(args)
    assert_equal(forward.status, 0, forward.err)
    assert_equal(backward.status, 0, backward.err)
    assert_equal(forward.out, backward.out)
    work.remove()


def test_a_stdout_that_cannot_be_written_is_a_failure_line_and_status_1() raises:
    """A pack whose digest cannot be written to stdout fails with one
    `js-bundle: ` line on stderr naming the reason, exit 1."""
    var work = Scratch()
    var tree = work.join("tree")
    fs_mkdir(tree)
    make_tree(tree, "a")
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("main", tree))
    var stderr = MemoryOutput()
    var services = FakeServices()
    var status = run_with(pack_args(work.join("out"), trees), MemoryOutput.closed("closed"), stderr.copy(), services)
    assert_equal(status, 1)
    assert_true(stderr.text().startswith("js-bundle: "), stderr.text())
    assert_true(stderr.text().find("closed").or_else(-1) >= 0, stderr.text())
    assert_true(stderr.text().endswith("\n"))
    work.remove()


def test_a_stderr_that_cannot_be_written_does_not_change_the_status() raises:
    """Whatever cannot be reported, the status is still the parser's (2) or the failure's (1)."""
    var work = Scratch()
    var services = FakeServices()
    assert_equal(run_with(words("frob"), MemoryOutput(), MemoryOutput.closed("closed"), services), 2)
    var missing = work.join("missing-layout")
    assert_equal(run_with(words("inspect", missing), MemoryOutput(), MemoryOutput.closed("closed"), services), 1)
    work.remove()


def test_the_program_arguments_are_those_after_its_name() raises:
    """The arguments of a command line are all but its first word, in order, spaces and dashes kept; a line of the name
    alone or of nothing has none; `program_args` is that of the process's own line."""
    var line: List[String] = ["js-bundle", "pack", "--out", "a b", "-", "--", ""]
    var rest = arguments_after_name(line)
    var expected: List[String] = ["pack", "--out", "a b", "-", "--", ""]
    assert_equal(len(rest), len(expected))
    for i in range(len(expected)):
        assert_equal(rest[i], expected[i])
    var alone: List[String] = ["js-bundle"]
    assert_equal(len(arguments_after_name(alone)), 0)
    assert_equal(len(arguments_after_name(List[String]())), 0)
    var own = argv()
    var own_rest = program_args()
    assert_equal(len(own_rest) + 1, len(own))
    for i in range(len(own_rest)):
        assert_equal(own_rest[i], String(own[i + 1]))


def test_a_lone_dash_is_a_value_for_an_option() raises:
    """`--password-file -` parses (clap takes `-` as a value) and fails later on the file `-`, exit 1, not as a usage
    error."""
    var work = Scratch()
    var made = packed(work, "layout", "one")
    var ran = run(words("push", made.layout, "--to", "127.0.0.1:1/t/b:1", "--user", "u", "--password-file", "-"))
    assert_equal(ran.status, 1, ran.err)
    assert_equal(ran.err, "js-bundle: -: No such file or directory (os error 2)\n")
    work.remove()


def main() raises:
    test_a_lone_dash_is_a_value_for_an_option()
    test_version_prints_the_name_and_the_version()
    test_the_layout_may_stand_before_or_after_the_flags()
    test_a_flag_may_be_spelled_with_an_equals_sign()
    test_help_is_taken_wherever_it_stands()
    test_a_pack_with_the_flags_in_another_order_gives_the_same_digest()
    test_a_stdout_that_cannot_be_written_is_a_failure_line_and_status_1()
    test_a_stderr_that_cannot_be_written_does_not_change_the_status()
    test_the_program_arguments_are_those_after_its_name()
    print("test_parse: PASS")
