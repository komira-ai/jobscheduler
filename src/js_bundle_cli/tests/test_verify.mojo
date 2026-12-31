# =============================================================================
# test_verify.mojo: `verify`: a packed bundle passes; a layout that is not one,
# an index that cannot be trusted and a scratch directory that exists are
# refused with the reason.
#
# The port of the layout half of crates/js-bundle-cli/tests/verify.rs (13 of its
# 28 tests; the damaged blobs and documents are test_verify_damage.mojo), every
# assertion kept, run in process over `run_with`. The FIFO test makes the FIFO
# with `fs_mkfifo` (komira's libc has no mkfifo; the helper calls the C
# function).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle_cli.testing import (
    Edit,
    Ran,
    Scratch,
    TreeFlag,
    edit_json_file,
    fs_exists,
    fs_mkdir,
    fs_mkfifo,
    fs_read_text,
    fs_remove,
    fs_rename,
    fs_snapshot,
    fs_symlink,
    fs_write,
    make_tree,
    manifest_digest,
    pack_args,
    packed,
    run,
    verify_args,
    words,
)


struct _Verified(Movable):
    var ran: Ran
    var scratch: String

    def __init__(out self, var ran: Ran, var scratch: String):
        self.ran = ran^
        self.scratch = scratch^


def _verify(layout: String, work: Scratch) -> _Verified:
    var scratch = work.join("scratch")
    return _Verified(run(verify_args(layout, scratch)), scratch^)


def _refused(verified: _Verified, reason: String) raises:
    """Exit 1, `reason` on stderr, nothing on stdout, no scratch directory left."""
    assert_equal(verified.ran.status, 1, verified.ran.err)
    assert_true(verified.ran.err.find(reason).or_else(-1) >= 0, reason + ": " + verified.ran.err)
    assert_equal(verified.ran.out, "")
    assert_false(fs_exists(verified.scratch), "a refused verify left its scratch directory")


def test_a_packed_bundle_of_two_trees_verifies() raises:
    """A bundle of two trees verifies: `verified <digest> (2 layers)` on stdout,
    exit 0, and the scratch directory is gone."""
    var work = Scratch()
    var one = work.join("t1")
    var two = work.join("t2")
    fs_mkdir(one)
    fs_mkdir(two)
    make_tree(one, "one")
    make_tree(two, "two")
    var layout = work.join("layout")
    var trees = List[TreeFlag]()
    trees.append(TreeFlag("alpha", one))
    trees.append(TreeFlag("beta", two))
    var made = run(pack_args(layout, trees))
    assert_equal(made.status, 0, made.err)
    var verified = _verify(layout, work)
    assert_equal(verified.ran.status, 0, verified.ran.err)
    assert_equal(verified.ran.out, "verified " + String(made.out.strip()) + " (2 layers)\n")
    assert_false(fs_exists(verified.scratch), "verify left its scratch directory")
    work.remove()


def test_verify_takes_the_digest_pack_printed() raises:
    """`--digest` with the digest `pack` printed verifies the bundle."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var args = verify_args(made.layout, work.join("scratch"))
    args.extend(words("--digest", made.digest))
    var verified = run(args)
    assert_equal(verified.status, 0, verified.err)
    work.remove()


def test_a_digest_the_layout_does_not_list_is_refused() raises:
    """A well formed digest that index.json does not list: `not listed in index.json`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var zeros = String()
    for _ in range(64):
        zeros += "0"
    var args = verify_args(made.layout, work.join("scratch"))
    args.extend(words("--digest", "sha256:" + zeros))
    var verified = run(args)
    assert_equal(verified.status, 1)
    assert_true(verified.err.find("not listed in index.json").or_else(-1) >= 0, verified.err)
    work.remove()


def test_a_malformed_digest_is_refused() raises:
    """`--digest nonsense` is refused, and the text names it."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var args = verify_args(made.layout, work.join("scratch"))
    args.extend(words("--digest", "nonsense"))
    var verified = run(args)
    assert_equal(verified.status, 1)
    assert_true(verified.err.find("nonsense").or_else(-1) >= 0, verified.err)
    work.remove()


def test_a_layout_that_lists_two_manifests_needs_a_digest() raises:
    """An index listing two manifests is refused (`lists 2 manifests`) without
    `--digest` and verifies with it."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var edits = List[Edit]()
    edits.append(Edit.push_copy("manifests", 0))
    edit_json_file(made.layout + "/index.json", edits)
    var without = _verify(made.layout, work)
    _refused(without, "lists 2 manifests")
    var args = verify_args(made.layout, without.scratch)
    args.extend(words("--digest", made.digest))
    assert_equal(run(args).status, 0)
    work.remove()


def test_a_directory_that_is_not_a_layout_is_refused() raises:
    """An empty directory: `oci-layout`."""
    var work = Scratch()
    var empty = work.join("empty")
    fs_mkdir(empty)
    _refused(_verify(empty, work), "oci-layout")
    work.remove()


def test_a_layout_without_an_index_is_refused() raises:
    """A layout whose index.json was removed: `index.json`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    fs_remove(made.layout + "/index.json")
    _refused(_verify(made.layout, work), "index.json")
    work.remove()


def test_an_index_that_is_not_json_is_refused() raises:
    """An index.json that is `not json`: `JSON`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    fs_write(made.layout + "/index.json", "not json")
    _refused(_verify(made.layout, work), "JSON")
    work.remove()


def test_an_index_that_is_a_symlink_is_not_followed() raises:
    """An index.json that is a symlink to the real file is refused by `verify`
    and by `inspect`, both naming index.json."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var real = work.join("real-index.json")
    fs_rename(made.layout + "/index.json", real)
    fs_symlink(real, made.layout + "/index.json")
    _refused(_verify(made.layout, work), "index.json")
    var shown = run(words("inspect", made.layout))
    assert_equal(shown.status, 1)
    assert_true(shown.err.find("index.json").or_else(-1) >= 0, shown.err)
    work.remove()


def test_an_index_that_is_a_fifo_is_refused_without_blocking() raises:
    """An index.json that is a FIFO is refused as `is not a regular file`; the
    run returns, it does not wait for a writer."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    fs_remove(made.layout + "/index.json")
    fs_mkfifo(made.layout + "/index.json")
    _refused(_verify(made.layout, work), "is not a regular file")
    work.remove()


def test_a_digest_in_the_index_that_climbs_out_of_the_layout_is_refused() raises:
    """An index entry whose digest is `sha256:../../../../etc/passwd`: `is not sha256:`."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var edits = List[Edit]()
    edits.append(Edit.set("manifests/0/digest", '"sha256:../../../../etc/passwd"'))
    edit_json_file(made.layout + "/index.json", edits)
    _refused(_verify(made.layout, work), "is not sha256:")
    work.remove()


def test_an_existing_scratch_directory_is_refused_and_kept() raises:
    """A `--scratch` that exists is refused naming it, and its file is untouched."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var scratch = work.join("scratch")
    fs_mkdir(scratch)
    fs_write(scratch + "/keep", "mine")
    var verified = run(verify_args(made.layout, scratch))
    assert_equal(verified.status, 1)
    assert_true(verified.err.find(scratch).or_else(-1) >= 0, verified.err)
    assert_equal(fs_read_text(scratch + "/keep"), "mine")
    work.remove()


def test_verifying_changes_nothing_in_the_layout() raises:
    """After a verify, every file of the layout has the bytes it had, and the
    index still lists the digest pack printed."""
    var work = Scratch()
    var made = packed(work, "out", "a")
    var before = fs_snapshot(made.layout)
    var verified = _verify(made.layout, work)
    assert_equal(verified.ran.status, 0, verified.ran.err)
    assert_equal(fs_snapshot(made.layout), before)
    assert_equal(manifest_digest(made.layout), made.digest)
    work.remove()


def main() raises:
    test_a_packed_bundle_of_two_trees_verifies()
    test_verify_takes_the_digest_pack_printed()
    test_a_digest_the_layout_does_not_list_is_refused()
    test_a_malformed_digest_is_refused()
    test_a_layout_that_lists_two_manifests_needs_a_digest()
    test_a_directory_that_is_not_a_layout_is_refused()
    test_a_layout_without_an_index_is_refused()
    test_an_index_that_is_not_json_is_refused()
    test_an_index_that_is_a_symlink_is_not_followed()
    test_an_index_that_is_a_fifo_is_refused_without_blocking()
    test_a_digest_in_the_index_that_climbs_out_of_the_layout_is_refused()
    test_an_existing_scratch_directory_is_refused_and_kept()
    test_verifying_changes_nothing_in_the_layout()
    print("test_verify: PASS")
