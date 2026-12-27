# =============================================================================
# test_placement.mojo: two failures of the placement of a record and of the
# start sweep that Rust reached through `io::Error` and no test of its own.
#
# There is no Rust test for these:
#   - a record that cannot be moved into place (a directory is in the way),
#   - a tree with no record that cannot be moved to `trash/` at start.
# =============================================================================

from libc.path_calls import lstat
from libc.process_calls import geteuid
from std.os import makedirs
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Config, CrashHook, ErrorKind, RunId, Step
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    FakeSpace,
    Rig,
    ensure_failure_with,
    have,
    need,
    open_failure,
    open_plain,
    open_with,
    sized_layer,
    wanted,
)
from libc.at_calls import at_cwd, fchmodat


struct BlockRecord(CrashHook):
    """At `Renamed`, once, puts a directory that is not empty where the record
    is to go."""

    var record: String
    var once: Bool

    def __init__(out self, record: String):
        self.record = record
        self.once = True

    def stop(mut self, step: Step) -> Bool:
        if step == Step.RENAMED and self.once:
            self.once = False
            try:
                makedirs(self.record + "/x")
            except:
                pass  # The test then finds the record placed, and fails.
        return False


def test_a_record_that_cannot_be_moved_into_place_is_an_io_failure() raises:
    """A directory where the record should go fails the `ensure` with `IO` of
    `place record`, takes the tree out of `trees/` and counts nothing. Catches a
    tree left in place without its record."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var record = rig.root() + "/trees/" + l.diff_id.hex() + ".sealed"
    var store = open_with(
        rig, source^, FakeSealer(), BlockRecord(record), Config(), List[RunId](), FakeSpace()
    )
    var failure = need(ensure_failure_with(store, wanted(l)), "a directory for a record")
    assert_true(failure.kind() == ErrorKind.IO)
    assert_equal(failure.head.what, "place record")
    assert_false(Path(rig.root() + "/trees/" + l.diff_id.hex()).exists())
    assert_equal(store.stats().trees, 0)
    rig.finish()


def test_a_torn_tree_that_cannot_be_moved_to_trash_fails_the_start() raises:
    """A tree with no record at start that cannot be moved to `trash/` (its
    directory is not writable) fails the open with `IO` of `move torn tree to
    trash`. Catches a start that carries on over a tree it could not clear. Run
    as root the directory mode does not refuse the move, so the test says so and
    ends."""
    var rig = Rig()
    var first = open_plain(rig, FakeSource(), FakeSealer(), Config())
    var sealer = first.sealer.copy()
    _ = first^
    if geteuid() == 0:
        print("test_placement: running as root, which a directory mode does not stop: not asserted")
        rig.finish()
        return
    # A directory cannot be moved to another parent unless it can be written.
    var torn = rig.root() + "/trees/" + String("a") * 64
    makedirs(torn)
    fchmodat(at_cwd(), torn, 0o500)
    var failure = need(
        open_failure(rig, FakeSource(), sealer^, Config(), List[RunId]()), "a trash that is read-only"
    )
    fchmodat(at_cwd(), torn, 0o700)
    assert_true(failure.kind() == ErrorKind.IO)
    assert_equal(failure.head.what, "move torn tree to trash")
    rig.finish()


def main() raises:
    test_a_record_that_cannot_be_moved_into_place_is_an_io_failure()
    test_a_torn_tree_that_cannot_be_moved_to_trash_fails_the_start()
    print("test_placement: PASS")
