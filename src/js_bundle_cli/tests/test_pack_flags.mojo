# =============================================================================
# test_pack_flags.mojo: `pack`: what it refuses in its flags, and what it
# leaves on disk when it fails.
#
# The port of the flag half of crates/js-bundle-cli/tests/pack.rs (13 of its 31
# tests; the tree half is test_pack.mojo), every assertion kept, run in process
# over `run_with`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle_cli.testing import (
    Ran,
    Scratch,
    TreeFlag,
    fs_count,
    fs_exists,
    fs_mkdir,
    fs_read_text,
    fs_write,
    make_tree,
    pack_args,
    run,
    words,
)

comptime _PATH_MAX = 4096
"""The longest path the system takes (Linux; the tests run on Linux)."""


def _one_tree(dir: String) -> List[TreeFlag]:
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("main", dir))
    return trees^


def _tree_in(work: Scratch) raises -> String:
    var tree = work.join("tree")
    fs_mkdir(tree)
    make_tree(tree, "a")
    return tree^


def _pack_with(extra: List[String]) raises -> Ran:
    """`pack` of the sample tree as `main` with the flags `extra` added."""
    var work = Scratch()
    var tree = _tree_in(work)
    var args = pack_args(work.join("out"), _one_tree(tree))
    args.extend(extra.copy())
    var ran = run(args)
    work.remove()
    return ran^


def _base(work: Scratch) -> List[String]:
    """The flags of a pack that are not tree flags."""
    return words("pack", "--out", work.join("out"), "--name", "sample", "--bundle-version", "1.0.0", "--os-version", "14.0")


def test_a_flag_that_names_a_tree_twice_is_refused() raises:
    """A second `--license` for `main` is refused: `--license names "main" twice`."""
    var ran = _pack_with(words("--license", "main=Apache-2.0"))
    assert_equal(ran.status, 1)
    assert_true(ran.err.find('--license names "main" twice').or_else(-1) >= 0, ran.err)


def test_a_licence_or_source_url_for_no_tree_is_refused() raises:
    """A `--license` or `--source-url` that names a tree no `--tree` makes is
    refused, naming the flag and the name."""
    var licence = _pack_with(words("--license", "ghost=MIT"))
    assert_equal(licence.status, 1)
    assert_true(licence.err.find('--license names "ghost", which is no --tree').or_else(-1) >= 0, licence.err)
    var source = _pack_with(words("--source-url", "ghost=https://example.invalid/g"))
    assert_equal(source.status, 1)
    assert_true(source.err.find('--source-url names "ghost", which is no --tree').or_else(-1) >= 0, source.err)


def test_a_failure_while_writing_leaves_no_out_directory_and_no_staging_directory() raises:
    """An out name of 250 bytes fits a file name and the 258-byte staging name
    beside it does not: the pack fails (exit 1) and leaves neither directory."""
    var work = Scratch()
    var tree = _tree_in(work)
    var name = String()
    for _ in range(250):
        name += "o"
    var out = work.join(name)
    var ran = run(pack_args(out, _one_tree(tree)))
    assert_equal(ran.status, 1, ran.err)
    assert_false(fs_exists(out), "a failed pack left its out directory")
    assert_equal(fs_count(work.path()), 1, "only the tree is left")
    work.remove()


def test_a_tree_without_a_licence_is_refused() raises:
    """A tree with a source URL and no licence: `tree "main" has no --license`."""
    var work = Scratch()
    var tree = _tree_in(work)
    var args = _base(work)
    args.extend(words("--tree", "main=" + tree, "--source-url", "main=https://example.invalid/main"))
    var ran = run(args)
    assert_equal(ran.status, 1)
    assert_true(ran.err.find('tree "main" has no --license').or_else(-1) >= 0, ran.err)
    work.remove()


def test_a_tree_without_a_source_url_is_refused() raises:
    """A tree with a licence and no source URL: `tree "main" has no --source-url`."""
    var work = Scratch()
    var tree = _tree_in(work)
    var args = _base(work)
    args.extend(words("--tree", "main=" + tree, "--license", "main=MIT"))
    var ran = run(args)
    assert_equal(ran.status, 1)
    assert_true(ran.err.find('tree "main" has no --source-url').or_else(-1) >= 0, ran.err)
    work.remove()


def test_a_bundle_with_no_tree_is_refused() raises:
    """A pack with no `--tree` is refused by the config's layer rule (`layers`)."""
    var work = Scratch()
    var ran = run(_base(work))
    assert_equal(ran.status, 1)
    assert_true(ran.err.find("layers").or_else(-1) >= 0, ran.err)
    work.remove()


def test_a_malformed_field_is_refused_with_its_name() raises:
    """A tree named `Main` is refused: `invalid tree name`."""
    var work = Scratch()
    var tree = work.join("tree")
    fs_mkdir(tree)
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("Main", tree))
    var ran = run(pack_args(work.join("out"), trees))
    assert_equal(ran.status, 1)
    assert_true(ran.err.find("invalid tree name").or_else(-1) >= 0, ran.err)
    work.remove()


def test_a_config_the_format_refuses_is_refused() raises:
    """A loader variable (`env[0].name`), a writable tree that is no tree and an
    entrypoint into a tree that is not there are each refused by the config rules."""
    var loader = _pack_with(words("--env", "set:DYLD_LIBRARY_PATH=/x"))
    assert_equal(loader.status, 1)
    assert_true(loader.err.find("env[0].name").or_else(-1) >= 0, loader.err)
    var undeclared = _pack_with(words("--writable-tree", "nowhere"))
    assert_equal(undeclared.status, 1)
    assert_true(undeclared.err.find("nowhere").or_else(-1) >= 0, undeclared.err)
    var entry = _pack_with(words("--entrypoint", "tool=${tree:other}/bin/tool"))
    assert_equal(entry.status, 1)
    assert_true(entry.err.find("other").or_else(-1) >= 0, entry.err)


def test_a_malformed_placeholder_is_refused() raises:
    """An entrypoint with `${nothing}` is refused, on one `js-bundle: ` line."""
    var ran = _pack_with(words("--entrypoint", "tool=${nothing}/bin/tool"))
    assert_equal(ran.status, 1)
    assert_true(ran.err.startswith("js-bundle: "), ran.err)


def test_locking_a_variable_no_rule_sets_is_refused() raises:
    """`--lock-env HOME` with no `--env` for it: `--lock-env "HOME" names no variable`."""
    var ran = _pack_with(words("--lock-env", "HOME"))
    assert_equal(ran.status, 1)
    assert_true(ran.err.find('--lock-env "HOME" names no variable').or_else(-1) >= 0, ran.err)


def test_a_flag_with_a_value_outside_its_vocabulary_is_a_usage_error() raises:
    """Six values the flags' parsers refuse exit 2 with their reason: an unknown
    env op, an env with no op or no value, an unknown read kind, an unknown
    network level and a name=value flag with no `=`."""
    var flags = List[List[String]]()
    var reasons = List[String]()
    flags.append(words("--env", "frob:X=1"))
    reasons.append("unknown variant")
    flags.append(words("--env", "nothing"))
    reasons.append("expected OP:NAME=VALUE")
    flags.append(words("--env", "set"))
    reasons.append("expected OP:NAME=VALUE")
    flags.append(words("--read", "disk"))
    reasons.append("unknown variant")
    flags.append(words("--network", "wide"))
    reasons.append("unknown variant")
    flags.append(words("--entrypoint", "tool"))
    reasons.append("expected NAME=VALUE")
    for k in range(len(flags)):
        var ran = _pack_with(flags[k])
        assert_equal(ran.status, 2, flags[k][0] + ": " + ran.err)
        assert_true(ran.err.find(reasons[k]).or_else(-1) >= 0, flags[k][0] + ": " + ran.err)


def test_a_staging_directory_that_already_exists_is_left_alone() raises:
    """With `.out.partial` already beside `--out`, the pack is refused naming it,
    its file is untouched and no `--out` is made."""
    var work = Scratch()
    var tree = _tree_in(work)
    var staging = work.join(".out.partial")
    fs_mkdir(staging)
    fs_write(staging + "/keep", "mine")
    var out = work.join("out")
    var ran = run(pack_args(out, _one_tree(tree)))
    assert_equal(ran.status, 1, ran.err)
    assert_true(ran.err.find(".out.partial").or_else(-1) >= 0, ran.err)
    assert_equal(fs_read_text(staging + "/keep"), "mine")
    assert_false(fs_exists(out), "a refused pack left its out directory")
    work.remove()


def test_a_failure_after_the_staging_directory_was_made_removes_both_directories() raises:
    """With a parent so deep that the staging directory fits and the blobs below
    it do not, the pack fails (exit 1) and leaves neither `out` nor `.out.partial`."""
    var work = Scratch()
    var tree = _tree_in(work)
    var target = _PATH_MAX - 85
    var parent = work.path()
    while parent.byte_length() < target:
        var room = target - parent.byte_length() - 1
        var piece = String()
        for _ in range(min(room, 200)):
            piece += "d"
        parent = parent + "/" + piece
        fs_mkdir(parent)
    var out = parent + "/out"
    var ran = run(pack_args(out, _one_tree(tree)))
    assert_equal(ran.status, 1, ran.err)
    assert_false(fs_exists(out), "a failed pack left its out directory")
    assert_false(fs_exists(parent + "/.out.partial"), "a failed pack left its staging directory")
    work.remove()


def main() raises:
    test_a_flag_that_names_a_tree_twice_is_refused()
    test_a_licence_or_source_url_for_no_tree_is_refused()
    test_a_failure_while_writing_leaves_no_out_directory_and_no_staging_directory()
    test_a_tree_without_a_licence_is_refused()
    test_a_tree_without_a_source_url_is_refused()
    test_a_bundle_with_no_tree_is_refused()
    test_a_malformed_field_is_refused_with_its_name()
    test_a_config_the_format_refuses_is_refused()
    test_a_malformed_placeholder_is_refused()
    test_locking_a_variable_no_rule_sets_is_refused()
    test_a_flag_with_a_value_outside_its_vocabulary_is_a_usage_error()
    test_a_staging_directory_that_already_exists_is_left_alone()
    test_a_failure_after_the_staging_directory_was_made_removes_both_directories()
    print("test_pack_flags: PASS")
