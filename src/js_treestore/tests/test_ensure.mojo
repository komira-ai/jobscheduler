# =============================================================================
# test_ensure.mojo: making a tree from a layer blob, and pinning it for runs.
#
# The ported tests of crates/js-treestore/tests/treestore/ensure.rs, in its
# order:
#   a_layer_becomes_a_sealed_recorded_tree,
#   a_present_tree_is_not_fetched_again,
#   a_blob_that_is_not_the_layer_its_diff_id_names_leaves_nothing,
#   bytes_that_are_not_the_blob_asked_for_are_refused_before_they_are_read,
#   a_refused_seal_leaves_nothing,
#   a_blob_the_source_cannot_give_is_an_error,
#   a_stage_that_vanishes_before_the_rename_is_an_io_error,
#   a_tree_made_by_an_older_extractor_is_extracted_again,
#   a_stale_tree_that_a_run_pins_is_not_replaced,
#   a_run_pins_a_tree_once_and_ends_the_pin,
#   a_pin_file_that_cannot_be_made_is_an_io_error.
# (`run_ids_and_digests_are_checked` is in test_labels.mojo.)
#
# Differences from the Rust tests: the fakes are values the store owns, so a
# test that reopens a directory takes `copy()` of the fakes first (counters and
# blobs carry over); the layers are uncompressed tars; `in_flight` is not read
# (the store has none).
# =============================================================================

from std.os import makedirs, remove
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Config, ErrorKind, RunId
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    LayerFile,
    Rig,
    SEAL_FAILS,
    SEAL_VANISHES,
    ensure_failure,
    have,
    make_layer,
    need,
    open_live,
    open_plain,
    pin_failure,
    run_id,
    sized_layer,
    wanted,
)


def test_a_layer_becomes_a_sealed_recorded_tree() raises:
    """A layer's tree is extracted, sealed once, placed under its diff id with
    its record, and counted at the bytes of its files; nothing is left in
    `stage/` or `tmp/`. Catches a tree that is not recorded, not sealed, or
    left with its scratch files."""
    var rig = Rig()
    var files = List[LayerFile]()
    files.append(LayerFile("bin/tool", "#!/bin/sh\n"))
    files.append(LayerFile("data", "hello"))
    var l = make_layer(files)
    var source = FakeSource()
    have(source, l)
    var store = open_plain(rig, source^, FakeSealer(), Config())
    var ready = store.ensure(wanted(l))
    assert_equal(ready.diff_id, l.diff_id)
    assert_equal(ready.path, rig.root() + "/trees/" + l.diff_id.hex())
    assert_equal(Path(ready.path + "/data").read_text(), "hello")
    assert_equal(store.sealer.seals, 1)
    assert_equal(store.stats().used, 15)
    assert_true(rig.present(l.diff_id))
    assert_equal(len(rig.names("stage")), 0)
    assert_equal(len(rig.names("tmp")), 0)
    rig.finish()


def test_a_present_tree_is_not_fetched_again() raises:
    """A second `ensure` of a present tree answers the same `Ready` with no
    second fetch and no second seal. Catches a store that rebuilds a tree it
    holds."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var store = open_plain(rig, source^, FakeSealer(), rig.cfg())
    var first = store.ensure(wanted(l))
    var second = store.ensure(wanted(l))
    assert_true(first == second)
    assert_equal(store.source.fetches, 1)
    assert_equal(store.sealer.seals, 1)
    assert_equal(store.stats().trees, 1)
    rig.finish()


def test_a_blob_that_is_not_the_layer_its_diff_id_names_leaves_nothing() raises:
    """A blob that hashes to its own digest but not to the diff id asked for is
    refused by the extractor, with an `UNPACK` failure whose text is the
    extractor's, and leaves no stage, no blob file and no tree. Catches a
    refused layer whose scratch files stay."""
    var rig = Rig()
    var named = sized_layer("f", 10, 1)
    var other = sized_layer("f", 10, 2)
    var source = FakeSource()
    have(source, other)
    var want = wanted(other)
    want.diff_id = named.diff_id.copy()
    var store = open_plain(rig, source^, FakeSealer(), rig.cfg())
    var failure = need(ensure_failure(store, want), "a layer that is not the diff id")
    assert_true(failure.kind() == ErrorKind.UNPACK)
    assert_equal(
        String(failure),
        "layer: the layer hashes to "
        + other.diff_id.as_str()
        + ", not "
        + named.diff_id.as_str(),
    )
    assert_equal(len(rig.names("stage")), 0)
    assert_equal(len(rig.names("tmp")), 0)
    assert_equal(len(rig.names("trees")), 0)
    rig.finish()


def test_bytes_that_are_not_the_blob_asked_for_are_refused_before_they_are_read() raises:
    """The same length and other bytes, fewer bytes, and more bytes than
    declared are each refused (`BLOB`, `BLOB`, `FETCH` as the sink refuses past
    its cap), the blob failure names the digest asked for, what arrived and its
    size, and the extractor is never called. Catches a layer parsed before its
    digest and size are checked."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var store = open_plain(rig, FakeSource(), FakeSealer(), rig.cfg())
    var wrong = l.bytes.copy()
    wrong[0] = wrong[0] ^ 1
    store.source.add(l.digest, wrong)
    var failure = need(ensure_failure(store, wanted(l)), "other bytes")
    assert_true(failure.kind() == ErrorKind.BLOB)
    assert_equal(failure.head.digest, l.digest.as_str())
    assert_equal(failure.head.got_size, UInt64(len(l.bytes)))
    assert_true(failure.head.got != l.digest.as_str())
    assert_equal(
        String(failure),
        "blob "
        + l.digest.as_str()
        + " arrived as "
        + String(len(l.bytes))
        + " bytes hashing to "
        + failure.head.got,
    )
    var short = List[UInt8]()
    for i in range(len(l.bytes) - 1):
        short.append(l.bytes[i])
    store.source.add(l.digest, short)
    failure = need(ensure_failure(store, wanted(l)), "fewer bytes")
    assert_true(failure.kind() == ErrorKind.BLOB)
    assert_equal(failure.head.got_size, UInt64(len(l.bytes) - 1))
    var long = l.bytes.copy()
    long.append(0)
    store.source.add(l.digest, long)
    failure = need(ensure_failure(store, wanted(l)), "more bytes")
    assert_true(failure.kind() == ErrorKind.FETCH)
    assert_equal(String(failure), "fetch: blob over its size cap")
    assert_equal(store.unpacker.unpacks, 0)
    assert_equal(store.sealer.seals, 0)
    assert_equal(len(rig.names("stage")), 0)
    assert_equal(len(rig.names("tmp")), 0)
    rig.finish()


def test_a_refused_seal_leaves_nothing() raises:
    """A sealer that refuses the stage fails the `ensure` with `SEAL` and its
    text, and leaves no stage, no tree and no blob file. Catches a refused seal
    whose stage is not removed."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var sealer = FakeSealer()
    sealer.mode = SEAL_FAILS
    var store = open_plain(rig, source^, sealer^, rig.cfg())
    var failure = need(ensure_failure(store, wanted(l)), "a refused seal")
    assert_true(failure.kind() == ErrorKind.SEAL)
    assert_equal(String(failure), "seal: refused")
    assert_equal(len(rig.names("stage")), 0)
    assert_equal(len(rig.names("trees")), 0)
    assert_equal(len(rig.names("tmp")), 0)
    rig.finish()


def test_a_blob_the_source_cannot_give_is_an_error() raises:
    """A source that has no such blob fails the `ensure` with `FETCH` and its
    text and leaves no blob file. Catches a failed fetch whose partial file
    stays in `tmp/`."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var store = open_plain(rig, FakeSource(), FakeSealer(), rig.cfg())
    var failure = need(ensure_failure(store, wanted(l)), "no such blob")
    assert_true(failure.kind() == ErrorKind.FETCH)
    assert_equal(String(failure), "fetch: no such blob")
    assert_equal(len(rig.names("tmp")), 0)
    rig.finish()


def test_a_stage_that_vanishes_before_the_rename_is_an_io_error() raises:
    """A sealer that removes the stage leaves the rename nothing to move: the
    failure is `IO` of `place tree`. Catches a placement that reports success
    for a tree that is not there."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var sealer = FakeSealer()
    sealer.mode = SEAL_VANISHES
    var store = open_plain(rig, source^, sealer^, rig.cfg())
    var failure = need(ensure_failure(store, wanted(l)), "a vanished stage")
    assert_true(failure.kind() == ErrorKind.IO)
    assert_equal(failure.head.what, "place tree")
    assert_false(rig.present(l.diff_id))
    rig.finish()


def test_a_tree_made_by_an_older_extractor_is_extracted_again() raises:
    """A start with a newer extractor version deletes the old tree (the sealer
    is asked to unseal it) and extracts it again, once; the record then says the
    new version and a third `ensure` is a hit. Catches an old tree answered as
    current, and one extracted again at every call."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var old = open_plain(rig, source^, FakeSealer(), rig.cfg())
    var ready = old.ensure(wanted(l))
    var sealer = old.sealer.copy()
    var served = old.source.copy()
    _ = old^
    var store = open_plain(rig, served^, sealer^, Config(extractor_version=2))
    var again = store.ensure(wanted(l))
    assert_true(again == ready)
    assert_equal(store.sealer.seals, 2)
    assert_equal(store.stats().trees, 1)
    assert_true(len(store.sealer.unsealed) > 0)
    var record = Path(rig.root() + "/trees/" + l.diff_id.hex() + ".sealed").read_text()
    assert_true('"extractor_version":2' in record)
    # The new tree is current: no third extraction.
    _ = store.ensure(wanted(l))
    assert_equal(store.sealer.seals, 2)
    rig.finish()


def test_a_stale_tree_that_a_run_pins_is_not_replaced() raises:
    """An old tree that a live run pins answers `BUSY` to a newer extractor, and
    a pin of it is `ABSENT` (it is not current); nothing is sealed again.
    Catches a pinned tree that is deleted under its run."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var old = open_plain(rig, source^, FakeSealer(), rig.cfg())
    _ = old.ensure(wanted(l))
    _ = old.pin(l.diff_id, run_id("r1"))
    var sealer = old.sealer.copy()
    var served = old.source.copy()
    _ = old^
    var live = List[RunId]()
    live.append(run_id("r1"))
    var store = open_live(rig, served^, sealer^, Config(extractor_version=2), live)
    var failure = need(ensure_failure(store, wanted(l)), "a pinned stale tree")
    assert_true(failure.kind() == ErrorKind.BUSY)
    assert_equal(String(failure), "tree is pinned")
    failure = need(pin_failure(store, l.diff_id, run_id("r2")), "a pin of a stale tree")
    assert_true(failure.kind() == ErrorKind.ABSENT)
    assert_equal(String(failure), "tree " + l.diff_id.as_str() + " is not present")
    assert_equal(store.sealer.seals, 1)
    rig.finish()


def test_a_run_pins_a_tree_once_and_ends_the_pin() raises:
    """A pin needs a present tree, is a file under `pins/<hex>/<run>`, is
    refused a second time for the run, counts in the stats, and is gone with
    `unpin`, after which the run may pin again. Catches a pin of an absent tree,
    a doubled pin, and a pin file that outlives `unpin`."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var store = open_plain(rig, source^, FakeSealer(), rig.cfg())
    var failure = need(pin_failure(store, l.diff_id, run_id("r1")), "a pin of an absent tree")
    assert_true(failure.kind() == ErrorKind.ABSENT)
    _ = store.ensure(wanted(l))
    var handle = store.pin(l.diff_id, run_id("r1"))
    assert_equal(handle.diff_id(), l.diff_id)
    assert_equal(handle.path(), rig.root() + "/trees/" + l.diff_id.hex())
    assert_true(Path(handle.path() + "/f").is_file())
    var pin_file = rig.root() + "/pins/" + l.diff_id.hex() + "/r1"
    assert_true(Path(pin_file).is_file())
    failure = need(pin_failure(store, l.diff_id, run_id("r1")), "a second pin")
    assert_true(failure.kind() == ErrorKind.ALREADY_PINNED)
    assert_equal(String(failure), "run already pins the tree")
    assert_equal(store.stats().pinned, 1)
    store.unpin(handle^)
    assert_false(Path(pin_file).exists())
    assert_equal(store.stats().pinned, 0)
    _ = store.pin(l.diff_id, run_id("r1"))
    rig.finish()


def test_a_pin_file_that_cannot_be_made_is_an_io_error() raises:
    """A file where the pin directory should be, and a pin file already there
    that the store does not know, each fail the pin with `IO`, and neither is
    counted as a pin. Catches a pin that is counted though its file could not
    be made."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var store = open_plain(rig, source^, FakeSealer(), rig.cfg())
    _ = store.ensure(wanted(l))
    var dir = rig.root() + "/pins/" + l.diff_id.hex()
    # A file where the pin directory should be.
    Path(dir).write_text("")
    var failure = need(pin_failure(store, l.diff_id, run_id("r1")), "a file for a directory")
    assert_true(failure.kind() == ErrorKind.IO)
    assert_equal(failure.head.what, "create store directory")
    # A pin file that is already there, though the store does not know it.
    remove(dir)
    makedirs(dir)
    Path(dir + "/r2").write_text("")
    failure = need(pin_failure(store, l.diff_id, run_id("r2")), "a pin file in the way")
    assert_true(failure.kind() == ErrorKind.IO)
    assert_equal(failure.head.what, "create pin")
    assert_equal(store.stats().pinned, 0)
    rig.finish()


def main() raises:
    test_a_layer_becomes_a_sealed_recorded_tree()
    test_a_present_tree_is_not_fetched_again()
    test_a_blob_that_is_not_the_layer_its_diff_id_names_leaves_nothing()
    test_bytes_that_are_not_the_blob_asked_for_are_refused_before_they_are_read()
    test_a_refused_seal_leaves_nothing()
    test_a_blob_the_source_cannot_give_is_an_error()
    test_a_stage_that_vanishes_before_the_rename_is_an_io_error()
    test_a_tree_made_by_an_older_extractor_is_extracted_again()
    test_a_stale_tree_that_a_run_pins_is_not_replaced()
    test_a_run_pins_a_tree_once_and_ends_the_pin()
    test_a_pin_file_that_cannot_be_made_is_an_io_error()
    print("test_ensure: PASS")
