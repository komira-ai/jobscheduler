# =============================================================================
# test_flight.mojo: what one caller sees of the single flight on (diff id, blob
# digest) of the Rust store.
#
# The ported tests of crates/js-treestore/tests/treestore/flight.rs, in its
# order, in the parts a single caller can meet:
#   a_waiting_caller_tries_for_itself_after_the_leader_fails (a caller after a
#     failed fetch fetches again),
#   a_failing_blob_is_not_shared_with_a_different_blob_for_the_same_diff_id.
# Not ported, because the store has one caller and no flight to share:
# `two_callers_for_one_blob_share_one_extraction`,
# `two_blobs_of_one_tree_extract_alike_and_enter_the_table_once` (it needs a
# second encoding of the same layer, and the extractor of J33 supplies the
# compressed one).
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_true

from js_treestore import ErrorKind
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    Rig,
    ensure_failure,
    have,
    need,
    open_plain,
    sized_layer,
    wanted,
)
from js_treestore import Config


def test_a_waiting_caller_tries_for_itself_after_the_leader_fails() raises:
    """After a fetch fails (`FETCH`, nothing left in `tmp/`), the next `ensure`
    of the same tree fetches again and succeeds: two fetches in all. Catches a
    failure remembered for the tree."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    source.fail_fetches = 1
    var store = open_plain(rig, source^, FakeSealer(), Config())
    var failure = need(ensure_failure(store, wanted(l)), "a failed fetch")
    assert_true(failure.kind() == ErrorKind.FETCH)
    assert_equal(String(failure), "fetch: source down")
    assert_equal(len(rig.names("tmp")), 0)
    _ = store.ensure(wanted(l))
    assert_equal(store.source.fetches, 2)
    assert_equal(store.stats().trees, 1)
    rig.finish()


def test_a_failing_blob_is_not_shared_with_a_different_blob_for_the_same_diff_id() raises:
    """A blob that claims another layer's diff id fails with `UNPACK` and makes
    nothing; the honest blob for the diff id then makes its tree with its own
    content. Catches a refused blob that poisons the tree of the honest one."""
    var rig = Rig()
    var good = sized_layer("f", 10, 1)
    var bad = sized_layer("f", 10, 2)
    var source = FakeSource()
    have(source, good)
    have(source, bad)
    var store = open_plain(rig, source^, FakeSealer(), Config())
    var liar = wanted(bad)
    liar.diff_id = good.diff_id.copy()
    var failure = need(ensure_failure(store, liar), "a liar")
    assert_true(failure.kind() == ErrorKind.UNPACK)
    assert_equal(len(rig.names("trees")), 0)
    _ = store.ensure(wanted(good))
    var data = Path(rig.root() + "/trees/" + good.diff_id.hex() + "/f").read_bytes()
    assert_equal(len(data), 10)
    assert_equal(Int(data[0]), 1)
    rig.finish()


def main() raises:
    test_a_waiting_caller_tries_for_itself_after_the_leader_fails()
    test_a_failing_blob_is_not_shared_with_a_different_blob_for_the_same_diff_id()
    print("test_flight: PASS")
