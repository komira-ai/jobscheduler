# =============================================================================
# test_restart.mojo: start: sweep what a crash left, drop stale pins, keep live
# ones.
#
# The ported tests of crates/js-treestore/tests/treestore/restart.rs, in its
# order:
#   stale_pins_are_dropped_and_live_ones_kept,
#   a_pinned_tree_survives_a_restart_and_is_not_evicted,
#   what_a_crash_left_is_swept,
#   a_store_directory_that_cannot_be_made_is_an_error,
#   trees_found_at_start_are_all_counted.
#
# Differences from the Rust tests: a store is dropped to release its lock with
# `_ = first^`, the fakes it owned come back by `copy()` (so the fetch counter
# and the blobs carry over), and the unix socket of the Rust FIFO case is in
# test_review.mojo.
# =============================================================================

from std.os import makedirs
from std.pathlib import Path
from std.testing import assert_equal, assert_true

from js_treestore import Config, ErrorKind, RunId
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    Rig,
    ensure_failure,
    have,
    need,
    open_failure,
    open_live,
    open_plain,
    pin_failure,
    run_id,
    sized_layer,
    wanted,
)


def _hex(c: String) -> String:
    return c * 64


def test_stale_pins_are_dropped_and_live_ones_kept() raises:
    """A start with one live run keeps its pin and removes the pin of a run that
    is not live and a file that is no run's name; the live run cannot pin again
    and the stale one can. Catches a stale pin that keeps a tree from eviction
    for ever."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var first = open_plain(rig, source^, FakeSealer(), rig.cfg())
    _ = first.ensure(wanted(l))
    _ = first.pin(l.diff_id, run_id("live"))
    _ = first.pin(l.diff_id, run_id("stale"))
    var dir = rig.root() + "/pins/" + l.diff_id.hex()
    Path(dir + "/.not-a-run").write_text("")
    var served = first.source.copy()
    var sealer = first.sealer.copy()
    _ = first^
    var live = List[RunId]()
    live.append(run_id("live"))
    var store = open_live(rig, served^, sealer^, rig.cfg(), live)
    var left = List[String]()
    for entry in Path(dir).listdir():
        left.append(String(entry))
    assert_equal(len(left), 1)
    assert_equal(left[0], "live")
    assert_equal(store.stats().pinned, 1)
    var failure = need(pin_failure(store, l.diff_id, run_id("live")), "live pins again")
    assert_true(failure.kind() == ErrorKind.ALREADY_PINNED)
    _ = store.pin(l.diff_id, run_id("stale"))
    rig.finish()


def test_a_pinned_tree_survives_a_restart_and_is_not_evicted() raises:
    """A tree a live run pins is still pinned after a restart, so a new tree
    that would need its room finds `NO_SPACE` and the pinned tree stays.
    Catches pins that do not survive a restart."""
    var rig = Rig()
    var l = sized_layer("f", 100, 1)
    var source = FakeSource()
    have(source, l)
    var first = open_plain(rig, source^, FakeSealer(), rig.cfg())
    _ = first.ensure(wanted(l))
    _ = first.pin(l.diff_id, run_id("live"))
    var served = first.source.copy()
    var sealer = first.sealer.copy()
    _ = first^
    var other = sized_layer("f", 100, 2)
    have(served, other)
    var live = List[RunId]()
    live.append(run_id("live"))
    var store = open_live(rig, served^, sealer^, Config(budget_bytes=100), live)
    var failure = need(ensure_failure(store, wanted(other)), "no room")
    assert_true(failure.kind() == ErrorKind.NO_SPACE)
    assert_true(rig.present(l.diff_id))
    rig.finish()


def test_what_a_crash_left_is_swept() raises:
    """A start removes a fetched blob, a stage, a trash entry, a tree that was
    never recorded, a record with no tree, a half-written record, a tree whose
    record does not parse, a tree whose record names another tree, and a name
    that is no tree; the one good tree stays, counted. Catches debris that
    survives a start or a good tree swept with it."""
    var rig = Rig()
    var good = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, good)
    var first = open_plain(rig, source^, FakeSealer(), rig.cfg())
    _ = first.ensure(wanted(good))
    var served = first.source.copy()
    var sealer = first.sealer.copy()
    _ = first^
    var root = rig.root()
    Path(root + "/tmp/part-1").write_text("x")
    makedirs(root + "/stage/x-1")
    makedirs(root + "/trash/y-1/deep")
    # A tree that was renamed and never recorded.
    makedirs(root + "/trees/" + _hex("a"))
    # A record with no tree, and a half-written record.
    Path(root + "/trees/" + _hex("b") + ".sealed").write_text("{}")
    Path(root + "/trees/" + _hex("c") + ".tmp").write_text("{")
    # A tree whose record does not parse, and one whose record names another.
    makedirs(root + "/trees/" + _hex("d"))
    Path(root + "/trees/" + _hex("d") + ".sealed").write_text("not json")
    makedirs(root + "/trees/" + _hex("e"))
    var other = Path(root + "/trees/" + good.diff_id.hex() + ".sealed").read_text()
    Path(root + "/trees/" + _hex("e") + ".sealed").write_text(other)
    # A name that is no tree.
    makedirs(root + "/trees/junk")
    var store = open_plain(rig, served^, sealer^, rig.cfg())
    assert_equal(len(rig.names("tmp")), 0)
    assert_equal(len(rig.names("stage")), 0)
    assert_equal(len(rig.names("trash")), 0)
    var trees = rig.names("trees")
    assert_equal(len(trees), 2)
    assert_equal(trees[0], good.diff_id.hex())
    assert_equal(trees[1], good.diff_id.hex() + ".sealed")
    assert_equal(store.stats().trees, 1)
    assert_equal(store.stats().used, 10)
    rig.finish()


def test_a_store_directory_that_cannot_be_made_is_an_error() raises:
    """A file where the `trees` directory should be fails the open with `IO`.
    Catches a start that goes on without its directories."""
    var rig = Rig()
    makedirs(rig.root())
    Path(rig.root() + "/trees").write_text("")
    var failure = need(
        open_failure(rig, FakeSource(), FakeSealer(), rig.cfg(), List[RunId]()),
        "a file for a directory",
    )
    assert_true(failure.kind() == ErrorKind.IO)
    assert_equal(failure.head.what, "create store directory")
    rig.finish()


def test_trees_found_at_start_are_all_counted() raises:
    """Two trees made before a restart are two trees and 30 bytes after it, and
    the restart fetches nothing. Catches a start that forgets trees."""
    var rig = Rig()
    var a = sized_layer("f", 10, 1)
    var b = sized_layer("f", 20, 2)
    var source = FakeSource()
    have(source, a)
    have(source, b)
    var first = open_plain(rig, source^, FakeSealer(), rig.cfg())
    _ = first.ensure(wanted(a))
    _ = first.ensure(wanted(b))
    var served = first.source.copy()
    var sealer = first.sealer.copy()
    _ = first^
    var store = open_plain(rig, served^, sealer^, rig.cfg())
    assert_equal(store.stats().trees, 2)
    assert_equal(store.stats().used, 30)
    assert_equal(store.source.fetches, 2)
    rig.finish()


def main() raises:
    test_stale_pins_are_dropped_and_live_ones_kept()
    test_a_pinned_tree_survives_a_restart_and_is_not_evicted()
    test_what_a_crash_left_is_swept()
    test_a_store_directory_that_cannot_be_made_is_an_error()
    test_trees_found_at_start_are_all_counted()
    print("test_restart: PASS")
