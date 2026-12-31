# =============================================================================
# test_pack.mojo: `pack`: what it writes, that it writes the same bytes for the
# same input, and what it refuses in a tree.
#
# The port of the tree and layout half of crates/js-bundle-cli/tests/pack.rs
# (18 of its 31 tests; the flag half is test_pack_flags.mojo), every assertion
# kept, run in process over `run_with`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_not_equal, assert_true

from js_bundle_cli.testing import (
    Scratch,
    TreeFlag,
    blob_path,
    config_path,
    fs_chmod,
    fs_count,
    fs_exists,
    fs_hard_link,
    fs_mkdir,
    fs_read,
    fs_read_text,
    fs_symlink,
    fs_write,
    json_string,
    layer_digest,
    make_tree,
    manifest_digest,
    manifest_path,
    pack_args,
    packed,
    run,
)


def _one_tree(dir: String) -> List[TreeFlag]:
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("main", dir))
    return trees^


def _expect_refused(work: Scratch, tree: String, reason: String) raises:
    """`pack` of `tree` as `main` exits 1 with `reason` on stderr, prints
    nothing and leaves no layout."""
    var out = work.join("out")
    var ran = run(pack_args(out, _one_tree(tree)))
    assert_equal(ran.status, 1, ran.err)
    assert_true(ran.err.find(reason).or_else(-1) >= 0, reason + ": " + ran.err)
    assert_equal(ran.out, "")
    assert_false(fs_exists(out), "a refused pack left a layout")


def _tree_in(work: Scratch) raises -> String:
    var tree = work.join("tree")
    fs_mkdir(tree)
    return tree^


def test_pack_prints_the_manifest_digest_of_a_layout_it_made() raises:
    """`pack` prints `sha256:` and 64 hex digits, the digest the layout's index
    lists; the layout holds the exact marker file and the bundle's artifact and
    layer types; the work directory holds only the tree and the layout."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    assert_equal(fs_count(work.path()), 2, work.path())
    assert_equal(made.digest.byte_length(), String("sha256:").byte_length() + 64)
    assert_true(made.digest.startswith("sha256:"))
    assert_equal(manifest_digest(made.layout), made.digest)
    assert_equal(fs_read_text(made.layout + "/oci-layout"), '{"imageLayoutVersion":"1.0.0"}')
    var manifest = manifest_path(made.layout)
    assert_equal(json_string(manifest, "/artifactType"), "application/vnd.komira.js.bundle.v1")
    assert_equal(
        json_string(manifest, "/layers/0/mediaType"),
        "application/vnd.komira.js.bundle.layer.v1.tar+zstd",
    )
    work.remove()


def test_the_same_input_twice_gives_identical_digests_and_bytes() raises:
    """Two packs of the same tree give the same digest, the same index.json, and
    byte-equal layer blobs."""
    var work = Scratch()
    var first = packed(work, "one", "same")
    var second = packed(work, "two", "same")
    assert_equal(first.digest, second.digest)
    assert_equal(fs_read(first.layout + "/index.json"), fs_read(second.layout + "/index.json"))
    var layer = layer_digest(first.layout, 0)
    assert_equal(layer, layer_digest(second.layout, 0))
    assert_equal(fs_read(blob_path(first.layout, layer)), fs_read(blob_path(second.layout, layer)))
    work.remove()


def test_different_content_gives_a_different_digest() raises:
    """Trees that differ in a byte give different digests."""
    var work = Scratch()
    var one = packed(work, "one", "a")
    var two = packed(work, "two", "b")
    assert_not_equal(one.digest, two.digest)
    work.remove()


def test_modes_other_than_the_execute_bit_do_not_change_the_digest() raises:
    """A tree whose files are 0600 and 0700 packs to the digest of the same tree
    at 0644 and 0755."""
    var work = Scratch()
    var plain = packed(work, "one", "a")
    var tree = work.join("two-tree")
    fs_mkdir(tree)
    make_tree(tree, "a")
    fs_chmod(tree + "/lib/data.txt", 0o600)
    fs_chmod(tree + "/bin/tool", 0o700)
    var second = run(pack_args(work.join("two"), _one_tree(tree)))
    assert_equal(second.status, 0, second.err)
    assert_equal(String(second.out.strip()), plain.digest)
    work.remove()


def test_trees_become_layers_in_the_order_of_the_flags() raises:
    """Two trees given as alpha, beta and as beta, alpha give different digests,
    and the config lists the layers in the order given."""
    var work = Scratch()
    var one = work.join("t1")
    var two = work.join("t2")
    fs_mkdir(one)
    fs_mkdir(two)
    make_tree(one, "one")
    make_tree(two, "two")
    var forward = List[TreeFlag]()
    forward.append(TreeFlag("alpha", one))
    forward.append(TreeFlag("beta", two))
    var backward = List[TreeFlag]()
    backward.append(TreeFlag("beta", two))
    backward.append(TreeFlag("alpha", one))
    var first = run(pack_args(work.join("f"), forward))
    var second = run(pack_args(work.join("b"), backward))
    assert_equal(first.status, 0, first.err)
    assert_not_equal(first.out, second.out)
    var config = config_path(work.join("f"))
    assert_equal(json_string(config, "/layers/0/tree"), "alpha")
    assert_equal(json_string(config, "/layers/1/tree"), "beta")
    work.remove()


def test_a_name_with_a_space_is_refused_with_the_rule() raises:
    """A file named `a b` is refused: `has a byte outside 0x21..=0x7e`."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_write(tree + "/a b", "x")
    _expect_refused(work, tree, "has a byte outside 0x21..=0x7e")
    work.remove()


def test_an_appledouble_name_is_refused() raises:
    """A file named `._hidden` is refused: ``starts with `._` ``."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_write(tree + "/._hidden", "x")
    _expect_refused(work, tree, "starts with `._`")
    work.remove()


def test_a_finder_leftover_is_refused() raises:
    """A file named `.DS_Store` is refused: `Finder leftover`."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_write(tree + "/.DS_Store", "x")
    _expect_refused(work, tree, "Finder leftover")
    work.remove()


def test_names_that_differ_only_in_case_are_refused_where_a_volume_can_hold_both() raises:
    """`A` and `a` in one directory are refused with `differs only in case`; on a
    volume that folds case the second write replaces the first, the tree is an
    ordinary one and the pack succeeds, so the expected result follows from what
    the directory holds."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_write(tree + "/A", "x")
    fs_write(tree + "/a", "y")
    var folded = fs_count(tree) == 1
    var ran = run(pack_args(work.join("out"), _one_tree(tree)))
    assert_equal(ran.status, 0 if folded else 1, ran.err)
    assert_true(ran.err.find("" if folded else "differs only in case").or_else(-1) >= 0, ran.err)
    work.remove()


def test_a_symlinked_tree_directory_is_refused() raises:
    """A `--tree` directory that is a symlink is refused: `is a symlink`."""
    var work = Scratch()
    var tree = _tree_in(work)
    make_tree(tree, "a")
    var link = work.join("link")
    fs_symlink(tree, link)
    var out = work.join("out")
    var ran = run(pack_args(out, _one_tree(link)))
    assert_equal(ran.status, 1, ran.err)
    assert_true(ran.err.find("is a symlink").or_else(-1) >= 0, ran.err)
    assert_false(fs_exists(out))
    work.remove()


def test_a_set_id_file_is_refused() raises:
    """A file with mode 04755 is refused: `sets a set-id or sticky bit`."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_write(tree + "/su", "x")
    fs_chmod(tree + "/su", 0o4755)
    _expect_refused(work, tree, "sets a set-id or sticky bit")
    work.remove()


def test_a_hard_linked_file_is_refused() raises:
    """Two names of one file are refused: `hard links`."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_write(tree + "/one", "x")
    fs_hard_link(tree + "/one", tree + "/two")
    _expect_refused(work, tree, "hard links")
    work.remove()


def test_a_symlink_that_leaves_the_tree_is_refused() raises:
    """A symlink to `../outside` is refused: `resolves above the tree root`."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_symlink("../outside", tree + "/up")
    _expect_refused(work, tree, "resolves above the tree root")
    work.remove()


def test_an_absolute_symlink_is_refused() raises:
    """A symlink to an absolute path is refused: `is absolute`."""
    var work = Scratch()
    var tree = _tree_in(work)
    fs_symlink("/etc/passwd", tree + "/abs")
    _expect_refused(work, tree, "is absolute")
    work.remove()


def test_a_directory_that_does_not_exist_is_refused() raises:
    """A `--tree` directory that is missing is refused naming it; no layout."""
    var work = Scratch()
    var out = work.join("out")
    var ran = run(pack_args(out, _one_tree(work.join("missing"))))
    assert_equal(ran.status, 1)
    assert_true(ran.err.find("missing").or_else(-1) >= 0, ran.err)
    assert_false(fs_exists(out))
    work.remove()


def test_an_existing_out_directory_is_not_written_to() raises:
    """An `--out` that exists is refused naming it, and its file is untouched."""
    var work = Scratch()
    var tree = _tree_in(work)
    make_tree(tree, "a")
    var out = work.join("out")
    fs_mkdir(out)
    fs_write(out + "/keep", "mine")
    var ran = run(pack_args(out, _one_tree(tree)))
    assert_equal(ran.status, 1)
    assert_true(ran.err.find(out).or_else(-1) >= 0, ran.err)
    assert_equal(fs_read_text(out + "/keep"), "mine")
    assert_equal(fs_count(out), 1)
    work.remove()


def test_a_symlinked_tree_directory_is_refused_with_a_trailing_slash_too() raises:
    """`link/` is refused as `link` is."""
    var work = Scratch()
    var tree = _tree_in(work)
    make_tree(tree, "a")
    var link = work.join("link")
    fs_symlink(tree, link)
    var out = work.join("out")
    var ran = run(pack_args(out, _one_tree(link + "/")))
    assert_equal(ran.status, 1, ran.err)
    assert_true(ran.err.find("is a symlink").or_else(-1) >= 0, ran.err)
    assert_false(fs_exists(out))
    work.remove()


def test_a_symlinked_tree_directory_is_refused_with_a_trailing_dot_too() raises:
    """`link/.` and `link/./` are refused as `link` is."""
    var work = Scratch()
    var tree = _tree_in(work)
    make_tree(tree, "a")
    var link = work.join("link")
    fs_symlink(tree, link)
    var suffixes = List[String]()
    suffixes.append("/.")
    suffixes.append("/./")
    for suffix in suffixes:
        var out = work.join("out")
        var ran = run(pack_args(out, _one_tree(link + suffix)))
        assert_equal(ran.status, 1, suffix + ": " + ran.err)
        assert_true(ran.err.find("is a symlink").or_else(-1) >= 0, ran.err)
        assert_false(fs_exists(out))
    work.remove()


def main() raises:
    test_pack_prints_the_manifest_digest_of_a_layout_it_made()
    test_the_same_input_twice_gives_identical_digests_and_bytes()
    test_different_content_gives_a_different_digest()
    test_modes_other_than_the_execute_bit_do_not_change_the_digest()
    test_trees_become_layers_in_the_order_of_the_flags()
    test_a_name_with_a_space_is_refused_with_the_rule()
    test_an_appledouble_name_is_refused()
    test_a_finder_leftover_is_refused()
    test_names_that_differ_only_in_case_are_refused_where_a_volume_can_hold_both()
    test_a_symlinked_tree_directory_is_refused()
    test_a_set_id_file_is_refused()
    test_a_hard_linked_file_is_refused()
    test_a_symlink_that_leaves_the_tree_is_refused()
    test_an_absolute_symlink_is_refused()
    test_a_directory_that_does_not_exist_is_refused()
    test_an_existing_out_directory_is_not_written_to()
    test_a_symlinked_tree_directory_is_refused_with_a_trailing_slash_too()
    test_a_symlinked_tree_directory_is_refused_with_a_trailing_dot_too()
    print("test_pack: PASS")
