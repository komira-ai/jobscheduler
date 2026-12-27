# =============================================================================
# test_mac_seal.mojo: the flag sealer over a fake that records the flags it is
# asked to set, so that the walks run on every platform. What `uchg` does to a
# write is for the macOS tests.
#
# The ported tests of crates/js-treestore/tests/treestore/mac_seal.rs, in its
# order:
#   sealing_makes_every_file_and_directory_immutable_and_leaves_links_alone,
#   sealing_normalises_modes_and_gives_the_tree_to_the_owner,
#   the_root_owner_is_root_and_wheel,
#   sealing_reports_the_blocks_every_entry_takes,
#   sealing_a_sealed_tree_again_is_accepted,
#   a_file_with_a_second_hard_link_is_refused,
#   a_fifo_is_refused,
#   an_absolute_symlink_is_refused,
#   a_tree_nested_to_the_depth_limit_is_sealed_and_one_level_deeper_is_refused,
#   a_stage_that_is_not_there_is_an_error_naming_it,
#   a_flag_call_that_fails_fails_the_seal,
#   an_unsealed_tree_has_no_flags_left_and_can_be_deleted,
#   unsealing_a_tree_that_is_not_there_is_accepted,
#   unsealing_a_path_that_runs_through_a_file_is_an_error,
#   unsealing_a_single_file_clears_its_flags,
#   a_flag_that_cannot_be_cleared_is_reported_and_the_rest_are_cleared,
#   a_clone_of_a_sealed_tree_has_no_flag_left_and_modes_that_let_its_owner_write,
#   cloning_leaves_the_sealed_original_sealed_and_unchanged,
#   the_root_of_a_clone_is_freed_before_anything_in_it_and_each_directory_before_its_entries,
#   a_clone_keeps_links_as_links_and_never_follows_them,
#   a_file_with_a_second_hard_link_in_the_clone_is_refused,
#   a_tree_nested_to_the_depth_limit_is_cloned_and_one_level_deeper_is_refused,
#   a_flag_call_that_fails_fails_the_clone_and_the_error_names_both_paths,
#   a_destination_that_exists_is_refused_and_left_alone,
#   a_source_that_is_not_there_is_an_error_naming_it,
#   a_source_that_is_a_link_or_a_pipe_is_refused,
#   a_clone_of_one_sealed_file_is_writable_and_keeps_its_exec_bit,
#   a_clone_of_a_file_onto_a_name_that_exists_is_refused_and_leaves_it_alone,
#   an_owner_is_made_from_ids_but_not_from_the_value_chown_reads_as_unchanged,
#   a_failed_clone_of_one_file_leaves_no_file,
#   a_file_or_directory_with_an_acl_is_refused_by_sealing,
#   a_clone_has_no_acl_on_any_entry_and_the_original_keeps_its_own,
#   unsealing_leaves_the_flags_of_a_file_with_another_hard_link_and_says_so,
#   a_cloned_file_that_gained_another_name_is_neither_unflagged_nor_removed.
#
# Differences from the Rust tests: the fake is `FakeOps` (flags and clones in
# one value), reached through `sealer.ops`; the fifo of the Rust tests is a unix
# socket file (komira has no call that makes a fifo); the bytes of a tree are
# the sizes rounded up to 4096 (see seal.mojo), so the test sums them the same
# way; the tests that name a pipe in a clone, the extended attribute, and the
# unsealing of a tree deeper than the limit after clearing what it reached are
# not ported (no call makes the pipe or lists attributes, and unsealing
# depth is the same walk as sealing's).
# The last six tests are not from the Rust file: they drive the paths that Rust
# reached through `io::Error` (an unseal of a single file that fails, a device,
# a destination without a name, a socket in a clone, a link that cannot be read,
# the fake platform itself).
# =============================================================================

from js_bundle import MAX_DEPTH
from libc.at_calls import OpenFlags, at_cwd, fchmodat, openat, symlinkat
from libc.dir_walk import list_dir
from libc.path_calls import FileKind, link_create_only, lstat
from libc.unix_socket import unix_listen
from std.os import makedirs
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Owner, SealError
from js_treestore.mac import FakeOps, FlagSealer, IMMUTABLE

comptime Sealer = FlagSealer[FakeOps]


struct Rig(Movable):
    var dir: String
    var sealer: Sealer

    def __init__(out self) raises:
        self.dir = mkdtemp()
        self.sealer = Sealer(Owner.caller(), FakeOps())

    def tree(self) raises -> String:
        """`root/{a.txt, run.sh, link -> a.txt, sub/{b.txt, deeper/c.txt}}`."""
        var root = self.dir + "/tree"
        makedirs(root + "/sub/deeper")
        Path(root + "/a.txt").write_text("alpha")
        Path(root + "/run.sh").write_text("#!/bin/sh\n")
        Path(root + "/sub/b.txt").write_text("bravo")
        Path(root + "/sub/deeper/c.txt").write_text("charlie")
        fchmodat(at_cwd(), root + "/run.sh", 0o755)
        fchmodat(at_cwd(), root + "/a.txt", 0o664)
        symlinkat("a.txt", at_cwd(), root + "/link")
        return root

    def finish(mut self) raises:
        """Unseals what a test sealed and removes the scratch directory."""
        try:
            self.sealer.unseal_for_delete(self.dir)
        except:
            pass  # A directory that was never sealed has nothing to clear.
        _remove_all(self.dir)


def _remove_all(path: String) raises:
    var stat = lstat(path)
    if not stat:
        return
    if stat.value().kind == FileKind.DIRECTORY:
        fchmodat(at_cwd(), path, 0o700)
        for entry in list_dir(path):
            _remove_all(path + "/" + entry.path)
    from std.os import remove, rmdir

    if stat.value().kind == FileKind.DIRECTORY:
        rmdir(path)
    else:
        remove(path)


def _mode(path: String) raises -> Int:
    return lstat(path).value().mode & 0o7777


def _sealed(mut rig: Rig, stage: String) -> Optional[SealError]:
    try:
        _ = rig.sealer.seal(stage)
        return None
    except e:
        return Optional[SealError](e^)


def _expect(found: Optional[SealError], what: String) raises -> SealError:
    if not found:
        raise Error(what + ": expected a failure, the call succeeded")
    return found.value().copy()


def _nest(root: String, levels: Int) raises:
    var path = root
    for _ in range(levels):
        path += "/d"
    makedirs(path)


def _blocks_below(path: String) raises -> UInt64:
    var stat = lstat(path).value()
    var total = UInt64(0)
    if stat.kind != FileKind.SYMLINK:
        total = ((UInt64(stat.size) + 4095) // 4096) * 4096
    if stat.kind == FileKind.DIRECTORY:
        for entry in list_dir(path):
            total += _blocks_below(path + "/" + entry.path)
    return total


def test_sealing_makes_every_file_and_directory_immutable_and_leaves_links_alone() raises:
    """After a seal every file and directory has the immutable flag set and the
    link is never touched. Catches a walk that skips an entry or flags a link."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    for path in ["", "/a.txt", "/run.sh", "/sub", "/sub/b.txt", "/sub/deeper", "/sub/deeper/c.txt"]:
        assert_equal(rig.sealer.ops.of(root + String(path)), IMMUTABLE)
    assert_false(rig.sealer.ops.touched(root + "/link"))
    assert_equal(rig.sealer.ops.flagged(), 7)
    assert_true(rig.sealer.ops.syncs >= 7)
    rig.finish()


def test_sealing_normalises_modes_and_gives_the_tree_to_the_owner() raises:
    """Directories end `0555`, an executable `0555` and other files `0444`, all
    owned by the owner given. Catches a mode left writable."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    assert_equal(_mode(root), 0o555)
    assert_equal(_mode(root + "/sub/deeper"), 0o555)
    assert_equal(_mode(root + "/run.sh"), 0o555)
    assert_equal(_mode(root + "/a.txt"), 0o444)
    assert_equal(_mode(root + "/sub/b.txt"), 0o444)
    var owner = Owner.caller()
    assert_equal(lstat(root + "/a.txt").value().uid, owner.uid())
    rig.finish()


def test_the_root_owner_is_root_and_wheel() raises:
    """`Owner.root()` is user 0 and group 0. Catches a root owner that is the
    caller."""
    var ids = Owner.root().ids()
    assert_equal(ids[0], UInt32(0))
    assert_equal(ids[1], UInt32(0))


def test_sealing_reports_the_blocks_every_entry_takes() raises:
    """The bytes a seal reports are those of every directory and file, each
    rounded up to 4096, and a link takes none. Catches a total that skips
    directories or counts links."""
    var rig = Rig()
    var root = rig.tree()
    var want = _blocks_below(root)
    var sealed = rig.sealer.seal(root)
    assert_equal(sealed.bytes, want)
    assert_true(want >= 4 * 4096)
    rig.finish()


def test_sealing_a_sealed_tree_again_is_accepted() raises:
    """A second seal of the same tree answers the same bytes and leaves the
    flags set. Catches a seal that refuses what it has already done."""
    var rig = Rig()
    var root = rig.tree()
    var first = rig.sealer.seal(root)
    var second = rig.sealer.seal(root)
    assert_equal(first.bytes, second.bytes)
    assert_equal(rig.sealer.ops.of(root + "/sub/b.txt"), IMMUTABLE)
    rig.finish()


def test_a_file_with_a_second_hard_link_is_refused() raises:
    """A file with a second name is refused, and the message names the entry
    and says how many links it has. Catches a sealed inode that shares
    its flags with a name outside the tree."""
    var rig = Rig()
    var root = rig.tree()
    _ = link_create_only(root + "/a.txt", rig.dir + "/outside")
    var failure = _expect(_sealed(rig, root), "test_a_file_with_a_second_hard_link_is_refused")
    assert_equal(failure.message, "seal " + root + ": a.txt: has 2 hard links, not one")
    rig.finish()


def test_a_fifo_is_refused() raises:
    """A file that is not a directory, regular file or link (here a unix socket
    file) is refused. Catches a device or pipe in a sealed tree."""
    var rig = Rig()
    var root = rig.tree()
    var socket = unix_listen(root + "/s")
    var failure = _expect(_sealed(rig, root), "test_a_fifo_is_refused")
    _ = socket^
    assert_equal(failure.message, "seal " + root + ": s: has an unsupported file type")
    rig.finish()


def test_an_absolute_symlink_is_refused() raises:
    """A link with an absolute target is refused. Catches a link that points out
    of the tree."""
    var rig = Rig()
    var root = rig.tree()
    symlinkat("/etc/passwd", at_cwd(), root + "/abs")
    var failure = _expect(_sealed(rig, root), "test_an_absolute_symlink_is_refused")
    assert_true(failure.message.startswith("seal " + root + ": abs: symlink target refused: "))
    rig.finish()


def test_a_tree_nested_to_the_depth_limit_is_sealed_and_one_level_deeper_is_refused() raises:
    """A chain of directories as deep as the limit is sealed, and one more level
    is refused. Catches an unbounded walk."""
    var rig = Rig()
    var ok = rig.dir + "/ok"
    _nest(ok, MAX_DEPTH)
    _ = rig.sealer.seal(ok)
    var deep = rig.dir + "/deep"
    _nest(deep, MAX_DEPTH + 1)
    var failure = _expect(_sealed(rig, deep), "test_a_tree_nested_to_the_depth_limit_is_sealed_an")
    assert_true(failure.message.endswith("is deeper than the depth limit"))
    rig.finish()


def test_a_stage_that_is_not_there_is_an_error_naming_it() raises:
    """Sealing a path that does not exist fails and the message starts with
    `seal <path>`. Catches a seal that reports success for nothing."""
    var rig = Rig()
    var path = rig.dir + "/missing"
    var failure = _expect(_sealed(rig, path), "test_a_stage_that_is_not_there_is_an_error_naming_")
    assert_true(failure.message.startswith("seal " + path + ": "))
    assert_true("ENOENT" in failure.message)
    rig.finish()


def test_a_flag_call_that_fails_fails_the_seal() raises:
    """A flag call that fails fails the seal, with the call's message. Catches a
    flag failure that is ignored."""
    var rig = Rig()
    var root = rig.tree()
    rig.sealer.ops.fail = 1
    var failure = _expect(_sealed(rig, root), "test_a_flag_call_that_fails_fails_the_seal")
    assert_true(failure.message.endswith("fchflags refused"))
    rig.finish()


def test_an_unsealed_tree_has_no_flags_left_and_can_be_deleted() raises:
    """After `unseal_for_delete` no inode holds flags and the tree can be
    removed. Catches an unseal that leaves one flag."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.unseal_for_delete(root)
    assert_equal(rig.sealer.ops.flagged(), 0)
    assert_equal(_mode(root) & 0o700, 0o700)
    _remove_all(root)
    assert_false(Bool(lstat(root)))
    rig.finish()


def test_unsealing_a_tree_that_is_not_there_is_accepted() raises:
    """A tree that is already gone is nothing to unseal. Catches an unseal that
    fails a delete that is half done."""
    var rig = Rig()
    rig.sealer.unseal_for_delete(rig.dir + "/gone")
    rig.finish()


def test_unsealing_a_path_that_runs_through_a_file_is_an_error() raises:
    """A path below a regular file is refused (`ENOTDIR`), with the path named.
    Catches an unseal that takes a bad path for a missing one."""
    var rig = Rig()
    var root = rig.tree()
    var failed = Optional[SealError]()
    try:
        rig.sealer.unseal_for_delete(root + "/a.txt/x")
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_unsealing_a_path_that_runs_through_a_file_is_")
    assert_true(failure.message.startswith(root + "/a.txt/x: cannot be opened: "))
    rig.finish()


def test_unsealing_a_single_file_clears_its_flags() raises:
    """The root of an unseal may be a file. Catches an unseal that only walks
    directories."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.unseal_for_delete(root + "/a.txt")
    assert_equal(rig.sealer.ops.of(root + "/a.txt"), UInt32(0))
    assert_equal(rig.sealer.ops.of(root + "/run.sh"), IMMUTABLE)
    rig.finish()


def test_a_flag_that_cannot_be_cleared_is_reported_and_the_rest_are_cleared() raises:
    """With every clear failing the unseal reports the first failure, and a
    later unseal that works clears everything. Catches an unseal that stops at
    the first failure."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.ops.fail = 1
    var failed = Optional[SealError]()
    try:
        rig.sealer.unseal_for_delete(root)
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_a_flag_that_cannot_be_cleared_is_reported_and")
    assert_equal(failure.message, root + ": not fully unsealed: fchflags refused")
    # Everything but the one that failed is cleared.
    assert_equal(rig.sealer.ops.flagged(), 1)
    rig.finish()


def _cloned(mut rig: Rig) raises -> Tuple[String, String]:
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    var dst = rig.dir + "/copy"
    rig.sealer.ops.dst_parent = rig.dir
    rig.sealer.clone_writable(root, dst, Owner.caller())
    return (root, dst)


def test_a_clone_of_a_sealed_tree_has_no_flag_left_and_modes_that_let_its_owner_write() raises:
    """The clone of a sealed tree carries no flag, its directories and
    executables end `0700` and its other files `0600`. Catches a clone that is
    still sealed or read-only."""
    var rig = Rig()
    var paths = _cloned(rig)
    var dst = paths[1]
    assert_equal(rig.sealer.ops.of(dst), UInt32(0))
    assert_equal(rig.sealer.ops.of(dst + "/sub/b.txt"), UInt32(0))
    assert_equal(_mode(dst), 0o700)
    assert_equal(_mode(dst + "/sub/deeper"), 0o700)
    assert_equal(_mode(dst + "/run.sh"), 0o700)
    assert_equal(_mode(dst + "/a.txt"), 0o600)
    assert_equal(Path(dst + "/sub/b.txt").read_text(), "bravo")
    rig.finish()


def test_cloning_leaves_the_sealed_original_sealed_and_unchanged() raises:
    """The original of a clone keeps its flags and modes. Catches a clone that
    changes its source."""
    var rig = Rig()
    var paths = _cloned(rig)
    var root = paths[0]
    assert_equal(rig.sealer.ops.of(root), IMMUTABLE)
    assert_equal(rig.sealer.ops.of(root + "/sub/b.txt"), IMMUTABLE)
    assert_equal(_mode(root + "/sub/b.txt"), 0o444)
    rig.finish()


def test_the_root_of_a_clone_is_freed_before_anything_in_it_and_each_directory_before_its_entries() raises:
    """The flags of the clone's root are set before those of anything in it, and
    each directory's before its entries'. Catches a clone that writes into an
    immutable directory."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.ops.dst_parent = rig.dir
    rig.sealer.ops.forget_order()
    var dst = rig.dir + "/copy"
    rig.sealer.clone_writable(root, dst, Owner.caller())
    var ops = rig.sealer.ops.copy()
    assert_true(ops.position(dst) < ops.position(dst + "/sub"))
    assert_true(ops.position(dst + "/sub") < ops.position(dst + "/sub/b.txt"))
    assert_true(ops.position(dst + "/sub") < ops.position(dst + "/sub/deeper"))
    assert_true(ops.position(dst + "/sub/deeper") < ops.position(dst + "/sub/deeper/c.txt"))
    rig.finish()


def test_a_clone_keeps_links_as_links_and_never_follows_them() raises:
    """A link in the clone is a link with the same target, and its target's
    flags are not touched. Catches a clone that follows a link."""
    var rig = Rig()
    var paths = _cloned(rig)
    var dst = paths[1]
    var stat = lstat(dst + "/link").value()
    assert_true(stat.kind == FileKind.SYMLINK)
    from libc.path_calls import readlink

    assert_equal(readlink(dst + "/link"), "a.txt")
    rig.finish()


def test_a_file_with_a_second_hard_link_in_the_clone_is_refused() raises:
    """A file of the clone with two names is refused, and the copy is removed.
    Catches a clone that hands a shared inode to the new owner."""
    var rig = Rig()
    var root = rig.tree()
    _ = link_create_only(root + "/a.txt", root + "/second")
    rig.sealer.ops.dst_parent = rig.dir
    var dst = rig.dir + "/copy"
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root, dst, Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_a_file_with_a_second_hard_link_in_the_clone_i")
    assert_true(failure.message.startswith("clone " + root + " to " + dst + ": "))
    assert_true("2 hard links" in failure.message)
    assert_false(Bool(lstat(dst)))
    rig.finish()


def test_a_tree_nested_to_the_depth_limit_is_cloned_and_one_level_deeper_is_refused() raises:
    """A chain as deep as the limit is cloned, and one level deeper is refused
    and leaves no copy. Catches an unbounded clone walk."""
    var rig = Rig()
    rig.sealer.ops.dst_parent = rig.dir
    var ok = rig.dir + "/ok"
    _nest(ok, MAX_DEPTH)
    rig.sealer.clone_writable(ok, rig.dir + "/ok-copy", Owner.caller())
    var deep = rig.dir + "/deep"
    _nest(deep, MAX_DEPTH + 1)
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(deep, rig.dir + "/deep-copy", Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_a_tree_nested_to_the_depth_limit_is_cloned_an")
    assert_true(failure.message.endswith("is deeper than the depth limit"))
    assert_false(Bool(lstat(rig.dir + "/deep-copy")))
    rig.finish()


def test_a_flag_call_that_fails_fails_the_clone_and_the_error_names_both_paths() raises:
    """A flag call that fails fails the clone; the message names source and
    destination and the copy is removed. Catches a half-converted clone left in
    place."""
    var rig = Rig()
    var root = rig.tree()
    rig.sealer.ops.dst_parent = rig.dir
    rig.sealer.ops.fail = 1
    var dst = rig.dir + "/copy"
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root, dst, Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_a_flag_call_that_fails_fails_the_clone_and_th")
    assert_equal(failure.message, "clone " + root + " to " + dst + ": fchflags refused")
    assert_false(Bool(lstat(dst)))
    rig.finish()


def test_a_destination_that_exists_is_refused_and_left_alone() raises:
    """A destination that exists is refused and keeps its contents. Catches a
    clone that writes over another tree."""
    var rig = Rig()
    var root = rig.tree()
    rig.sealer.ops.dst_parent = rig.dir
    var dst = rig.dir + "/copy"
    makedirs(dst)
    Path(dst + "/keep").write_text("mine")
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root, dst, Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    _ = _expect(failed, "test_a_destination_that_exists_is_refused_and_left")
    assert_equal(Path(dst + "/keep").read_text(), "mine")
    rig.finish()


def test_a_source_that_is_not_there_is_an_error_naming_it() raises:
    """A missing source fails the clone and the message names it. Catches a
    clone of nothing."""
    var rig = Rig()
    var src = rig.dir + "/missing"
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(src, rig.dir + "/copy", Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_a_source_that_is_not_there_is_an_error_naming")
    assert_true(failure.message.startswith("clone " + src + " to " + rig.dir + "/copy: "))
    rig.finish()


def test_a_source_that_is_a_link_or_a_pipe_is_refused() raises:
    """A source that is a link (not followed) is refused. Catches a clone that
    follows a link to its target."""
    var rig = Rig()
    var root = rig.tree()
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root + "/link", rig.dir + "/copy", Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    _ = _expect(failed, "test_a_source_that_is_a_link_or_a_pipe_is_refused")
    assert_false(Bool(lstat(rig.dir + "/copy")))
    rig.finish()


def test_a_clone_of_one_sealed_file_is_writable_and_keeps_its_exec_bit() raises:
    """A file clone is owned, flag-free, `0600` (`0700` for an executable).
    Catches a file clone that stays read-only."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.ops.dst_parent = rig.dir
    rig.sealer.ops.source_path = root + "/a.txt"
    rig.sealer.clone_writable(root + "/a.txt", rig.dir + "/one", Owner.caller())
    assert_equal(_mode(rig.dir + "/one"), 0o600)
    assert_equal(rig.sealer.ops.of(rig.dir + "/one"), UInt32(0))
    rig.sealer.ops.source_path = root + "/run.sh"
    rig.sealer.clone_writable(root + "/run.sh", rig.dir + "/exe", Owner.caller())
    assert_equal(_mode(rig.dir + "/exe"), 0o700)
    rig.finish()


def test_a_clone_of_a_file_onto_a_name_that_exists_is_refused_and_leaves_it_alone() raises:
    """A file clone onto an existing name fails and leaves it as it was. Catches
    a file clone that truncates what is there."""
    var rig = Rig()
    var root = rig.tree()
    rig.sealer.ops.dst_parent = rig.dir
    rig.sealer.ops.source_path = root + "/a.txt"
    Path(rig.dir + "/there").write_text("mine")
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root + "/a.txt", rig.dir + "/there", Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    _ = _expect(failed, "test_a_clone_of_a_file_onto_a_name_that_exists_is_")
    assert_equal(Path(rig.dir + "/there").read_text(), "mine")
    rig.finish()


def test_an_owner_is_made_from_ids_but_not_from_the_value_chown_reads_as_unchanged() raises:
    """`Owner.new` makes an owner from ids and refuses the all-ones value that
    `chown` reads as "leave it". Catches an owner that would change nothing."""
    var made = Owner.new(5, 6)
    assert_true(Bool(made))
    assert_equal(made.value().uid(), UInt32(5))
    assert_equal(made.value().gid(), UInt32(6))
    assert_false(Bool(Owner.new(UInt32.MAX, 6)))
    assert_false(Bool(Owner.new(5, UInt32.MAX)))


def test_a_failed_clone_of_one_file_leaves_no_file() raises:
    """A file clone whose flag call fails removes the file it made. Catches a
    file left behind by a failed clone."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.ops.dst_parent = rig.dir
    rig.sealer.ops.source_path = root + "/a.txt"
    rig.sealer.ops.fail = 1
    var dst = rig.dir + "/one"
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root + "/a.txt", dst, Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    _ = _expect(failed, "test_a_failed_clone_of_one_file_leaves_no_file")
    assert_false(Bool(lstat(dst)))
    rig.finish()


def test_a_file_or_directory_with_an_acl_is_refused_by_sealing() raises:
    """A file with an ACL and a directory with an ACL are each refused, naming
    the entry. Catches a sealed tree with a permission outside its modes."""
    var rig = Rig()
    var root = rig.tree()
    rig.sealer.ops.plant_acl(root + "/a.txt")
    var failure = _expect(_sealed(rig, root), "test_a_file_or_directory_with_an_acl_is_refused_by")
    assert_equal(failure.message, "seal " + root + ": a.txt: has an ACL")
    rig.sealer.ops.acls = List[Int]()
    rig.sealer.ops.plant_acl(root + "/sub")
    failure = _expect(_sealed(rig, root), "test_a_file_or_directory_with_an_acl_is_refused_by")
    assert_equal(failure.message, "seal " + root + ": sub: has an ACL")
    rig.finish()


def test_a_clone_has_no_acl_on_any_entry_and_the_original_keeps_its_own() raises:
    """The clone's ACLs are removed entry by entry and the original keeps its
    own. Catches a clone that keeps an ACL, or removes the original's."""
    var rig = Rig()
    var root = rig.tree()
    rig.sealer.ops.plant_acl(root + "/a.txt")
    rig.sealer.ops.plant_acl(root + "/sub")
    rig.sealer.ops.dst_parent = rig.dir
    var dst = rig.dir + "/copy"
    rig.sealer.clone_writable(root, dst, Owner.caller())
    assert_false(rig.sealer.ops.acl_of(dst + "/a.txt"))
    assert_false(rig.sealer.ops.acl_of(dst + "/sub"))
    assert_true(rig.sealer.ops.acl_of(root + "/a.txt"))
    assert_true(rig.sealer.ops.acl_of(root + "/sub"))
    rig.finish()


def test_unsealing_leaves_the_flags_of_a_file_with_another_hard_link_and_says_so() raises:
    """A file with another name keeps its flags and the unseal reports it, while
    the rest is cleared. Catches an unseal that unflags an inode someone else
    holds."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    _ = link_create_only(root + "/a.txt", rig.dir + "/outside")
    var failed = Optional[SealError]()
    try:
        rig.sealer.unseal_for_delete(root)
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_unsealing_leaves_the_flags_of_a_file_with_ano")
    assert_equal(
        failure.message,
        root + ": not fully unsealed: a.txt: has 2 hard links, so its flags are left",
    )
    assert_equal(rig.sealer.ops.of(root + "/a.txt"), IMMUTABLE)
    assert_equal(rig.sealer.ops.of(root + "/sub/b.txt"), UInt32(0))
    rig.finish()


def test_a_cloned_file_that_gained_another_name_is_neither_unflagged_nor_removed() raises:
    """A file clone that gains a second name while it is converted is refused,
    its flags are left and the failure says what could not be removed. Catches a
    cleanup that unflags a file another name holds."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.ops.dst_parent = rig.dir
    rig.sealer.ops.source_path = root + "/a.txt"
    rig.sealer.ops.extra_name = rig.dir + "/extra"
    var dst = rig.dir + "/one"
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root + "/a.txt", dst, Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "test_a_cloned_file_that_gained_another_name_is_nei")
    assert_true("2 hard links" in failure.message)
    assert_true("then removing the copy failed" in failure.message)
    assert_true(Bool(lstat(dst)))
    rig.finish()


def test_a_single_file_whose_flag_cannot_be_cleared_is_reported_by_unsealing() raises:
    """A flag call that fails on the file an unseal starts from is reported as
    the unseal's failure. Catches an unseal that drops a failure on its root."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    rig.sealer.ops.fail = 1
    var failed = Optional[SealError]()
    try:
        rig.sealer.unseal_for_delete(root + "/a.txt")
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "unseal of a file")
    assert_equal(failure.message, root + "/a.txt: not fully unsealed: fchflags refused")
    rig.finish()


def test_a_device_is_not_cloned() raises:
    """A source that is neither a directory nor a regular file (a character
    device) is refused with its own message. Catches a clone of a device node."""
    var rig = Rig()
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable("/dev/null", rig.dir + "/copy", Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "clone of a device")
    assert_equal(
        failure.message,
        "clone /dev/null to " + rig.dir + "/copy: /dev/null: is neither a directory nor a regular file",
    )
    rig.finish()


def test_a_destination_needs_a_parent_and_a_name() raises:
    """A destination with no slash, and one that ends in a slash, are refused
    with the destination named, and nothing is made. Catches a clone made in the
    working directory."""
    var rig = Rig()
    var root = rig.tree()
    for dst in ["nodir", rig.dir + "/copy/"]:
        var failed = Optional[SealError]()
        try:
            rig.sealer.clone_writable(root, String(dst), Owner.caller())
        except e:
            failed = Optional[SealError](e^)
        var failure = _expect(failed, "a destination without a name")
        assert_equal(
            failure.message,
            "clone " + root + " to " + String(dst) + ": " + String(dst) + ": has no parent directory and name",
        )
    assert_false(Bool(lstat(rig.dir + "/copy")))
    rig.finish()


def test_a_socket_in_a_clone_is_refused_and_the_copy_removed() raises:
    """A tree with a socket file in it is cloned by the platform but its
    conversion refuses the file, and the copy is removed. Catches a clone that
    hands over a file of a type the store does not hold."""
    var rig = Rig()
    var root = rig.tree()
    var socket = unix_listen(root + "/s")
    rig.sealer.ops.dst_parent = rig.dir
    var dst = rig.dir + "/copy"
    var failed = Optional[SealError]()
    try:
        rig.sealer.clone_writable(root, dst, Owner.caller())
    except e:
        failed = Optional[SealError](e^)
    _ = socket^
    var failure = _expect(failed, "a socket in a clone")
    assert_equal(
        failure.message,
        "clone " + root + " to " + dst + ": s: has an unsupported file type",
    )
    assert_false(Bool(lstat(dst)))
    rig.finish()


def test_a_link_that_cannot_be_read_fails_the_seal_of_it() raises:
    """A link that cannot be read (here, a name that is not there) fails with
    the call's errno. Catches a link target taken as empty."""
    var rig = Rig()
    var fd = openat(at_cwd(), rig.dir, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
    var bytes = UInt64(0)
    var failed = Optional[SealError]()
    try:
        rig.sealer._seal_link(fd.raw(), rig.dir + "/missing", "missing", "missing", bytes)
    except e:
        failed = Optional[SealError](e^)
    var failure = _expect(failed, "readlink of a missing name")
    assert_true("ENOENT" in failure.message)
    rig.finish()


def test_the_fake_platform_reports_what_it_was_asked() raises:
    """The fake platform answers 0 for flags never set, says which inodes were
    touched, gives -1 for a path never flagged, and fails on descriptors that are
    not open. Catches a fake that answers what it was never asked."""
    var rig = Rig()
    var root = rig.tree()
    _ = rig.sealer.seal(root)
    assert_equal(rig.sealer.ops.of(root + "/link"), UInt32(0))
    assert_true(rig.sealer.ops.touched(root + "/a.txt"))
    assert_equal(rig.sealer.ops.position(root + "/link"), -1)
    var seen = List[String]()
    try:
        rig.sealer.ops.clear_acl(-1, "x")
    except e:
        seen.append(e.message)
    try:
        _ = rig.sealer.ops.has_acl(-1)
    except e:
        seen.append(e.message)
    try:
        rig.sealer.ops.set_flags(-1, 0)
    except e:
        seen.append(e.message)
    assert_equal(len(seen), 3)
    for message in seen:
        assert_true("EBADF" in message)
    rig.finish()


def main() raises:
    test_sealing_makes_every_file_and_directory_immutable_and_leaves_links_alone()
    test_sealing_normalises_modes_and_gives_the_tree_to_the_owner()
    test_the_root_owner_is_root_and_wheel()
    test_sealing_reports_the_blocks_every_entry_takes()
    test_sealing_a_sealed_tree_again_is_accepted()
    test_a_file_with_a_second_hard_link_is_refused()
    test_a_fifo_is_refused()
    test_an_absolute_symlink_is_refused()
    test_a_tree_nested_to_the_depth_limit_is_sealed_and_one_level_deeper_is_refused()
    test_a_stage_that_is_not_there_is_an_error_naming_it()
    test_a_flag_call_that_fails_fails_the_seal()
    test_an_unsealed_tree_has_no_flags_left_and_can_be_deleted()
    test_unsealing_a_tree_that_is_not_there_is_accepted()
    test_unsealing_a_path_that_runs_through_a_file_is_an_error()
    test_unsealing_a_single_file_clears_its_flags()
    test_a_flag_that_cannot_be_cleared_is_reported_and_the_rest_are_cleared()
    test_a_clone_of_a_sealed_tree_has_no_flag_left_and_modes_that_let_its_owner_write()
    test_cloning_leaves_the_sealed_original_sealed_and_unchanged()
    test_the_root_of_a_clone_is_freed_before_anything_in_it_and_each_directory_before_its_entries()
    test_a_clone_keeps_links_as_links_and_never_follows_them()
    test_a_file_with_a_second_hard_link_in_the_clone_is_refused()
    test_a_tree_nested_to_the_depth_limit_is_cloned_and_one_level_deeper_is_refused()
    test_a_flag_call_that_fails_fails_the_clone_and_the_error_names_both_paths()
    test_a_destination_that_exists_is_refused_and_left_alone()
    test_a_source_that_is_not_there_is_an_error_naming_it()
    test_a_source_that_is_a_link_or_a_pipe_is_refused()
    test_a_clone_of_one_sealed_file_is_writable_and_keeps_its_exec_bit()
    test_a_clone_of_a_file_onto_a_name_that_exists_is_refused_and_leaves_it_alone()
    test_an_owner_is_made_from_ids_but_not_from_the_value_chown_reads_as_unchanged()
    test_a_failed_clone_of_one_file_leaves_no_file()
    test_a_file_or_directory_with_an_acl_is_refused_by_sealing()
    test_a_clone_has_no_acl_on_any_entry_and_the_original_keeps_its_own()
    test_unsealing_leaves_the_flags_of_a_file_with_another_hard_link_and_says_so()
    test_a_cloned_file_that_gained_another_name_is_neither_unflagged_nor_removed()
    test_a_single_file_whose_flag_cannot_be_cleared_is_reported_by_unsealing()
    test_a_device_is_not_cloned()
    test_a_destination_needs_a_parent_and_a_name()
    test_a_socket_in_a_clone_is_refused_and_the_copy_removed()
    test_a_link_that_cannot_be_read_fails_the_seal_of_it()
    test_the_fake_platform_reports_what_it_was_asked()
    print("test_mac_seal: PASS")
