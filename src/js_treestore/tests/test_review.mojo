# =============================================================================
# test_review.mojo: placement, modes, locking, pins, the order of record and
# sync, and the paths where a move, a seal or a record fails.
#
# The ported tests of crates/js-treestore/tests/treestore/review.rs, in its
# order:
#   an_eviction_that_cannot_move_the_tree_keeps_it_counted_and_is_an_error,
#   a_stale_tree_that_could_not_be_trashed_is_not_relabelled_current,
#   a_second_open_of_a_directory_is_refused_and_takes_nothing_from_the_first,
#   pin_directories_of_trees_that_are_gone_are_swept_at_open,
#   entries_have_the_modes_the_design_states,
#   a_record_is_written_only_after_the_seal_returned_synced,
#   ensure_pinned_pins_the_tree_before_it_is_returned_and_on_a_hit,
#   a_tree_that_cannot_fit_the_budget_is_refused_before_the_fetch,
#   a_tree_in_place_that_the_store_does_not_hold_is_not_taken_for_the_new_content,
#   a_tree_whose_directory_vanished_still_leaves_the_table,
#   a_refused_move_unseals_the_tree_and_moves_it_on_the_second_try,
#   a_move_that_stays_refused_seals_the_tree_again,
#   a_stage_whose_move_is_refused_is_unsealed_moved_and_sealed_in_place,
#   a_move_refused_twice_seals_the_stage_again_and_a_retry_places_the_tree,
#   a_stage_that_cannot_be_unsealed_fails_with_the_seal_error_and_is_sealed_again,
#   a_seal_in_place_that_fails_moves_the_tree_back_out_of_trees,
#   a_record_that_cannot_be_written_leaves_nothing_in_place_and_a_retry_places_the_tree,
#   a_placed_tree_whose_move_out_is_refused_is_unsealed_and_moved_on_the_second_try,
#   a_placed_tree_that_cannot_be_moved_out_is_sealed_again_and_the_failure_is_reported,
#   a_tree_that_cannot_be_unsealed_for_the_move_is_sealed_again_and_stays_counted,
#   a_move_that_stays_refused_and_a_seal_that_cannot_be_put_back_are_both_reported.
#
# Not ported (see the README): the panic tests, the tests of two callers at once
# (`concurrent_ensures_of_two_trees_hold_the_budget`, the tree being deleted
# and the placement in progress), which need a second thread.
#
# Differences from the Rust tests: the hooks are values with public fields
# that read the directories themselves; the file under test is the unix
# socket komira can make where Rust made a fifo; a test that reopens the
# directory takes `copy()` of the fakes first.
# =============================================================================

from clock import ManualClock
from libc.path_calls import lstat
from std.os import makedirs
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Config, CrashHook, ErrorKind, NoCrash, RunId, Step, TreeStore
from js_treestore._disk import remove_tree
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    FakeSpace,
    PlainStore,
    Rig,
    TarUnpacker,
    ensure_failure,
    ensure_failure_with,
    have,
    need,
    open_failure,
    open_plain,
    open_with,
    pin_failure,
    run_id,
    sized_layer,
    wanted,
)


def _mode(path: String) raises -> Int:
    return lstat(path).value().mode & 0o7777


struct Probe(CrashHook):
    """Looks at the directory at each step and records what it saw."""

    var root: String
    var record: String
    var log: String
    var steps: List[Step]
    var records: List[Bool]
    var syncs: List[Int]
    var stage_modes: List[Int]
    var second: Optional[ErrorKind]
    var second_done: Bool

    def __init__(out self, root: String, record: String, log: String):
        self.root = root
        self.record = record
        self.log = log
        self.steps = List[Step]()
        self.records = List[Bool]()
        self.syncs = List[Int]()
        self.stage_modes = List[Int]()
        self.second = None
        self.second_done = False

    def stop(mut self, step: Step) -> Bool:
        self.steps.append(step)
        self.records.append(Path(self.record).exists())
        try:
            self.syncs.append(len(Path(self.log).listdir()))
        except:
            self.syncs.append(-1)
        if step == Step.STAGED:
            try:
                var found = Path(self.root + "/stage").listdir()
                self.stage_modes.append(_mode(self.root + "/stage/" + String(found[0])))
            except:
                self.stage_modes.append(-1)
        if step == Step.RENAMED and not self.second_done:
            self.second_done = True
            try:
                var second = TreeStore[ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, NoCrash].open(
                    self.root,
                    FakeSource(),
                    FakeSealer(),
                    TarUnpacker(),
                    ManualClock(0),
                    FakeSpace(),
                    NoCrash(),
                    Config(),
                    List[RunId](),
                )
                _ = second^
            except e:
                self.second = Optional[ErrorKind](e.kind())
        return False


struct Breaker(CrashHook):
    """At `Renamed`, once, removes `tmp/` (and `trash/` when asked), so the
    record cannot be written and a move out may be refused."""

    var root: String
    var lose_trash: Bool
    var once: Bool

    def __init__(out self, root: String, lose_trash: Bool):
        self.root = root
        self.lose_trash = lose_trash
        self.once = True

    def stop(mut self, step: Step) -> Bool:
        if step == Step.RENAMED and self.once:
            self.once = False
            remove_tree(self.root + "/tmp")
            if self.lose_trash:
                remove_tree(self.root + "/trash")
        return False


def _vanished(rig: Rig, budget: UInt64) raises -> PlainStore:
    """A store with the layer `sized_layer("f", 100, 1)` in place and the blob
    of `sized_layer("f", 100, 2)` served."""
    var source = FakeSource()
    have(source, sized_layer("f", 100, 1))
    have(source, sized_layer("f", 100, 2))
    var store = open_plain(rig, source^, FakeSealer(), Config(budget_bytes=budget))
    _ = store.ensure(wanted(sized_layer("f", 100, 1)))
    return store^


def _refused_first_move(rig: Rig) raises -> PlainStore:
    """A store with no `trees/` directory, so the first move of a stage into it
    is refused, with the blob of `sized_layer("f", 100, 1)` served."""
    var source = FakeSource()
    have(source, sized_layer("f", 100, 1))
    var store = open_plain(rig, source^, FakeSealer(), Config())
    remove_tree(rig.root() + "/trees")
    return store^


def _nothing_placed(rig: Rig, store: PlainStore) raises:
    assert_true(not Path(rig.root() + "/trees").exists() or len(rig.names("trees")) == 0)
    assert_equal(store.stats().trees, 0)
    assert_equal(store.stats().used, 0)


def test_an_eviction_that_cannot_move_the_tree_keeps_it_counted_and_is_an_error() raises:
    """With `trash/` gone the oldest tree cannot be moved out to make room: the
    new tree fails, the old one stays in place and counted. Catches an eviction
    that forgets a tree it did not remove."""
    var rig = Rig()
    var store = _vanished(rig, 100)
    var a = sized_layer("f", 100, 1)
    var b = sized_layer("f", 100, 2)
    remove_tree(rig.root() + "/trash")
    _ = need(ensure_failure(store, wanted(b)), "no trash")
    assert_true(rig.present(a.diff_id))
    assert_false(rig.present(b.diff_id))
    assert_equal(store.stats().trees, 1)
    assert_equal(store.stats().used, 100)
    rig.finish()


def test_a_stale_tree_that_could_not_be_trashed_is_not_relabelled_current() raises:
    """A tree of an old extractor that cannot be moved out (no `trash/`) makes
    the `ensure` fail and stays the old tree; once the directory is back the
    tree is extracted again and its record says the new version. Catches a stale
    tree relabelled current."""
    var rig = Rig()
    var a = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, a)
    var first = open_plain(rig, source^, FakeSealer(), Config())
    _ = first.ensure(wanted(a))
    var served = first.source.copy()
    var sealer = first.sealer.copy()
    _ = first^
    var mark = rig.root() + "/trees/" + a.diff_id.hex() + "/OLD"
    Path(mark).write_text("made by the old extractor")
    var store = open_plain(rig, served^, sealer^, Config(extractor_version=2))
    remove_tree(rig.root() + "/trash")
    _ = need(ensure_failure(store, wanted(a)), "no trash")
    makedirs(rig.root() + "/trash")
    _ = store.ensure(wanted(a))
    assert_false(Path(mark).exists())
    var record = Path(rig.root() + "/trees/" + a.diff_id.hex() + ".sealed").read_text()
    assert_true('"extractor_version":2' in record)
    rig.finish()


def test_a_second_open_of_a_directory_is_refused_and_takes_nothing_from_the_first() raises:
    """While a store holds a directory (at the `Renamed` step of an `ensure`), a
    second open of it is refused with `LOCKED`, and the first store goes on to
    place its tree. Catches two stores sharing a directory."""
    var rig = Rig()
    var a = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, a)
    var probe = Probe(rig.root(), "", "")
    var store = open_with(
        rig, source^, FakeSealer(), probe^, Config(), List[RunId](), FakeSpace()
    )
    var ready = store.ensure(wanted(a))
    assert_true(Bool(store.hook.second))
    assert_true(store.hook.second.value() == ErrorKind.LOCKED)
    assert_true(Path(ready.path).is_dir())
    assert_true(rig.present(a.diff_id))
    rig.finish()


def test_pin_directories_of_trees_that_are_gone_are_swept_at_open() raises:
    """A pin directory with no tree is removed at start, even with a live run's
    pin in it. Catches pins that outlive their trees."""
    var rig = Rig()
    var gone = sized_layer("f", 10, 1)
    var first = open_plain(rig, FakeSource(), FakeSealer(), Config())
    var sealer = first.sealer.copy()
    _ = first^
    var dir = rig.root() + "/pins/" + gone.diff_id.hex()
    makedirs(dir)
    Path(dir + "/r1").write_text("")
    var live = List[RunId]()
    live.append(run_id("r1"))
    var store = open_with(rig, FakeSource(), sealer^, NoCrash(), Config(), live, FakeSpace())
    assert_equal(len(rig.names("pins")), 0)
    _ = store^
    rig.finish()


def test_entries_have_the_modes_the_design_states() raises:
    """The stage is `0700` when it is made, `trees/` is `0711`, `tmp`, `stage`,
    `trash`, `pins` and a tree's pin directory are `0700`, and the record and
    the lock file are `0600`. Catches a directory another user can list."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var store = open_with(
        rig, source^, FakeSealer(), Probe(rig.root(), "", ""), Config(), List[RunId](), FakeSpace()
    )
    _ = store.ensure(wanted(l))
    _ = store.pin(l.diff_id, run_id("r1"))
    var root = rig.root()
    assert_equal(len(store.hook.stage_modes), 1)
    assert_equal(store.hook.stage_modes[0], 0o700)
    assert_equal(_mode(root + "/trees"), 0o711)
    for sub in ["tmp", "stage", "trash", "pins"]:
        assert_equal(_mode(root + "/" + String(sub)), 0o700)
    assert_equal(_mode(root + "/pins/" + l.diff_id.hex()), 0o700)
    assert_equal(_mode(root + "/trees/" + l.diff_id.hex() + ".sealed"), 0o600)
    assert_equal(_mode(root + "/lock"), 0o600)
    rig.finish()


def test_a_record_is_written_only_after_the_seal_returned_synced() raises:
    """At each step the number of synced seals and whether the record exists
    are: none and no record at `Unpacked`, one and none at `Sealed` and
    `Renamed`, one and the record at `Recorded`. Catches a record written before
    the data is on the drive."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var log = rig.dir + "/log"
    makedirs(log)
    var sealer = FakeSealer()
    sealer.log = log
    var record = rig.root() + "/trees/" + l.diff_id.hex() + ".sealed"
    var store = open_with(
        rig, source^, sealer^, Probe(rig.root(), record, log), Config(), List[RunId](), FakeSpace()
    )
    _ = store.ensure(wanted(l))
    ref probe = store.hook
    var seen = List[Int]()
    for i in range(len(probe.steps)):
        var step = probe.steps[i]
        if step == Step.UNPACKED:
            assert_equal(probe.syncs[i], 0)
            assert_false(probe.records[i])
        elif step == Step.SEALED or step == Step.RENAMED:
            assert_equal(probe.syncs[i], 1)
            assert_false(probe.records[i])
        elif step == Step.RECORDED:
            assert_equal(probe.syncs[i], 1)
            assert_true(probe.records[i])
        seen.append(Int(step._v))
    assert_equal(len(seen), 6)
    rig.finish()


def test_ensure_pinned_pins_the_tree_before_it_is_returned_and_on_a_hit() raises:
    """`ensure_pinned` returns a pinned tree on a miss and on a hit, a run
    cannot pin twice, pinned trees keep their room (a new tree finds `NO_SPACE`)
    and an unpinned tree can be evicted. Catches a pin that comes after the
    return, and a hit that does not pin."""
    var rig = Rig()
    var l = sized_layer("f", 100, 1)
    var other = sized_layer("f", 100, 2)
    var source = FakeSource()
    have(source, l)
    have(source, other)
    var store = open_plain(rig, source^, FakeSealer(), Config(budget_bytes=100))
    var handle = store.ensure_pinned(wanted(l), run_id("r1"))
    assert_true(Path(handle.path() + "/f").is_file())
    assert_equal(store.stats().pinned, 1)
    var second = store.ensure_pinned(wanted(l), run_id("r2"))
    var failed = Optional[ErrorKind]()
    var r2 = run_id("r2")
    var again = wanted(l)
    try:
        _ = store.ensure_pinned(again, r2)
    except e:
        failed = Optional[ErrorKind](e.kind())
    assert_true(failed and failed.value() == ErrorKind.ALREADY_PINNED)
    var no_room = need(ensure_failure(store, wanted(other)), "pinned")
    assert_true(no_room.kind() == ErrorKind.NO_SPACE)
    store.unpin(handle^)
    store.unpin(second^)
    _ = store.ensure(wanted(other))
    rig.finish()


def test_a_tree_that_cannot_fit_the_budget_is_refused_before_the_fetch() raises:
    """A tree whose expected size is over the budget (counting what is held)
    is refused with `NO_SPACE` before any fetch; one that just fits is made.
    Catches a fetch spent on a tree that cannot be kept."""
    var rig = Rig()
    var l = sized_layer("f", 100, 1)
    var held = sized_layer("f", 7, 2)
    var source = FakeSource()
    have(source, l)
    have(source, held)
    var store = open_plain(rig, source^, FakeSealer(), Config(budget_bytes=500))
    _ = store.ensure(wanted(held))
    var want = wanted(l)
    want.expected_bytes = Optional[UInt64](501)
    var failure = need(ensure_failure(store, want), "over budget")
    assert_true(failure.kind() == ErrorKind.NO_SPACE)
    assert_equal(String(failure), "no space: 501 bytes needed, 7 used of 500")
    assert_equal(store.source.fetches, 1)
    want.expected_bytes = Optional[UInt64](500)
    _ = store.ensure(want)
    rig.finish()


def test_a_tree_in_place_that_the_store_does_not_hold_is_not_taken_for_the_new_content() raises:
    """A directory in `trees/` under the tree's name that the store does not
    hold is a `CONFLICT`, is left as it is, gets no record and leaves no stage.
    Catches a stranger's tree adopted as the layer's."""
    var rig = Rig()
    var l = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, l)
    var store = open_plain(rig, source^, FakeSealer(), Config())
    var squatter = rig.root() + "/trees/" + l.diff_id.hex()
    makedirs(squatter)
    Path(squatter + "/other").write_text("not ours")
    var failure = need(ensure_failure(store, wanted(l)), "a squatter")
    assert_true(failure.kind() == ErrorKind.CONFLICT)
    assert_equal(String(failure), "tree " + l.diff_id.as_str() + " is in place but is not one this store holds")
    assert_true(Path(squatter + "/other").is_file())
    assert_false(Path(squatter + ".sealed").exists())
    assert_equal(len(rig.names("stage")), 0)
    rig.finish()


def test_a_tree_whose_directory_vanished_still_leaves_the_table() raises:
    """A tree whose directory was removed behind the store's back leaves the
    table when it is evicted, so its room is freed and a later `trim` is not held
    up. Catches a vanished tree that is counted for ever."""
    var rig = Rig()
    var store = _vanished(rig, 100)
    var a = sized_layer("f", 100, 1)
    var b = sized_layer("f", 100, 2)
    remove_tree(rig.root() + "/trees/" + a.diff_id.hex())
    _ = store.ensure(wanted(b))
    assert_equal(store.stats().trees, 1)
    assert_equal(store.stats().used, 100)
    assert_true(rig.present(b.diff_id))
    store.trim()
    rig.finish()


def test_a_refused_move_unseals_the_tree_and_moves_it_on_the_second_try() raises:
    """When the move out of `trees/` is refused, the sealer is asked to unseal
    the tree (which repairs `trash/`) and the second move works; no seal is put
    back. Catches a refused move that fails the whole `ensure`."""
    var rig = Rig()
    var store = _vanished(rig, 100)
    var a = sized_layer("f", 100, 1)
    var b = sized_layer("f", 100, 2)
    remove_tree(rig.root() + "/trash")
    store.sealer.unseal_repairs_trash = True
    _ = store.ensure(wanted(b))
    assert_false(rig.present(a.diff_id))
    assert_true(rig.present(b.diff_id))
    assert_equal(store.sealer.seals, 2)
    rig.finish()


def test_a_move_that_stays_refused_seals_the_tree_again() raises:
    """When the second move is refused too, `ensure` fails, the tree is sealed
    again (a third seal), stays in place and counted. Catches an unsealed tree
    left behind a refused move."""
    var rig = Rig()
    var store = _vanished(rig, 100)
    var a = sized_layer("f", 100, 1)
    var b = sized_layer("f", 100, 2)
    remove_tree(rig.root() + "/trash")
    _ = need(ensure_failure(store, wanted(b)), "a refused move")
    assert_equal(store.sealer.seals, 3)
    assert_true(rig.present(a.diff_id))
    assert_equal(store.stats().used, 100)
    rig.finish()


def test_a_stage_whose_move_is_refused_is_unsealed_moved_and_sealed_in_place() raises:
    """A stage whose first move into `trees/` is refused is unsealed, moved on
    the second try and sealed again in place: the tree and its record are
    present and counted, two seals were made and one unsealing. Catches a store
    that fails to place a tree whose sealed stage the platform will not
    rename."""
    var rig = Rig()
    var store = _refused_first_move(rig)
    var a = sized_layer("f", 100, 1)
    store.sealer.unseal_repairs_trees = True
    _ = store.ensure(wanted(a))
    assert_true(rig.present(a.diff_id))
    assert_equal(store.stats().trees, 1)
    assert_equal(store.stats().used, 100)
    assert_equal(store.sealer.seals, 2)
    assert_equal(store.sealer.unsealing, 1)
    rig.finish()


def test_a_move_refused_twice_seals_the_stage_again_and_a_retry_places_the_tree() raises:
    """When the second move is refused too, `ensure` fails with the `IO` of
    `place tree`, nothing is in `trees/` or counted, the stage is sealed again,
    and a later `ensure` with the move allowed places the tree. Catches a stage
    left unsealed, and a failure that sticks to the tree."""
    var rig = Rig()
    var store = _refused_first_move(rig)
    var a = sized_layer("f", 100, 1)
    var failure = need(ensure_failure(store, wanted(a)), "a refused move")
    assert_true(failure.kind() == ErrorKind.IO)
    assert_equal(failure.head.what, "place tree")
    _nothing_placed(rig, store)
    assert_equal(store.sealer.seals, 2)
    makedirs(rig.root() + "/trees")
    _ = store.ensure(wanted(a))
    assert_true(rig.present(a.diff_id))
    assert_equal(store.stats().trees, 1)
    rig.finish()


def test_a_stage_that_cannot_be_unsealed_fails_with_the_seal_error_and_is_sealed_again() raises:
    """When the unsealing of the stage fails, `ensure` fails with `SEAL`, the
    stage is sealed again and nothing is in `trees/` or counted. Catches a
    swallowed unseal failure."""
    var rig = Rig()
    var store = _refused_first_move(rig)
    var a = sized_layer("f", 100, 1)
    store.sealer.fail_unseals_of_stage = 1
    var failure = need(ensure_failure(store, wanted(a)), "no unseal")
    assert_true(failure.kind() == ErrorKind.SEAL)
    _nothing_placed(rig, store)
    assert_equal(store.sealer.seals, 2)
    rig.finish()


def test_a_seal_in_place_that_fails_moves_the_tree_back_out_of_trees() raises:
    """When the seal in place fails after the move, `ensure` fails with `SEAL`,
    the tree is moved back out of `trees/` and nothing is counted. Catches an
    unsealed tree left in `trees/`."""
    var rig = Rig()
    var store = _refused_first_move(rig)
    var a = sized_layer("f", 100, 1)
    store.sealer.unseal_repairs_trees = True
    store.sealer.fail_seals_in_place = True
    var failure = need(ensure_failure(store, wanted(a)), "no seal in place")
    assert_true(failure.kind() == ErrorKind.SEAL)
    _nothing_placed(rig, store)
    assert_false(rig.present(a.diff_id))
    assert_equal(store.sealer.seals, 2)
    rig.finish()


def test_a_record_that_cannot_be_written_leaves_nothing_in_place_and_a_retry_places_the_tree() raises:
    """With `tmp/` gone at the `Renamed` step the record cannot be written:
    `ensure` fails with `IO`, the tree is moved out and not counted; with the
    directory back a retry places the tree. Catches a tree left in place with no
    record."""
    var rig = Rig()
    var a = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, a)
    var store = open_with(
        rig, source^, FakeSealer(), Breaker(rig.root(), False), Config(), List[RunId](), FakeSpace()
    )
    var failure = need(ensure_failure_with(store, wanted(a)), "no tmp")
    assert_true(failure.kind() == ErrorKind.IO)
    assert_false(Path(rig.root() + "/trees/" + a.diff_id.hex()).exists())
    assert_equal(store.stats().trees, 0)
    makedirs(rig.root() + "/tmp")
    _ = store.ensure(wanted(a))
    assert_true(rig.present(a.diff_id))
    rig.finish()


def _failing_placement(rig: Rig, lose_trash: Bool, var source: FakeSource) raises -> TreeStore[
    ManualClock, FakeSealer, FakeSource, TarUnpacker, FakeSpace, Breaker
]:
    return open_with(
        rig, source^, FakeSealer(), Breaker(rig.root(), lose_trash), Config(), List[RunId](), FakeSpace()
    )


def test_a_placed_tree_whose_move_out_is_refused_is_unsealed_and_moved_on_the_second_try() raises:
    """A tree placed whose record fails, and whose move out of `trees/` is
    refused, is unsealed and moved on the second try; nothing is stuck in the
    way of a retry. Catches a placed tree that cannot be taken back."""
    var rig = Rig()
    var a = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, a)
    var store = _failing_placement(rig, True, source^)
    store.sealer.unseal_repairs_trash = True
    var failure = need(ensure_failure_with(store, wanted(a)), "no record")
    assert_true(failure.kind() == ErrorKind.IO)
    assert_false(Path(rig.root() + "/trees/" + a.diff_id.hex()).exists())
    makedirs(rig.root() + "/tmp")
    _ = store.ensure(wanted(a))
    assert_true(rig.present(a.diff_id))
    rig.finish()


def test_a_placed_tree_that_cannot_be_moved_out_is_sealed_again_and_the_failure_is_reported() raises:
    """A tree placed whose record fails and that cannot be moved out is sealed
    again and the failure is a `CLEANUP`: the record's `IO` first, then the
    `IO` of `move tree to trash`. Catches a cleanup failure that hides the
    cause."""
    var rig = Rig()
    var a = sized_layer("f", 10, 1)
    var source = FakeSource()
    have(source, a)
    var store = _failing_placement(rig, True, source^)
    var failure = need(ensure_failure_with(store, wanted(a)), "no record")
    assert_true(failure.kind() == ErrorKind.CLEANUP)
    assert_true(failure.head.kind == ErrorKind.IO)
    assert_equal(failure.head.what, "create record")
    assert_equal(len(failure.then), 1)
    assert_true(failure.then[0].kind == ErrorKind.IO)
    assert_equal(failure.then[0].what, "move tree to trash")
    assert_equal(store.sealer.seals, 2)
    assert_true(Path(rig.root() + "/trees/" + a.diff_id.hex()).exists())
    rig.finish()


def test_a_tree_that_cannot_be_unsealed_for_the_move_is_sealed_again_and_stays_counted() raises:
    """When the unsealing for a refused move fails, `ensure` fails with `SEAL`,
    the tree is sealed again (a third seal) and stays in place and counted.
    Catches a tree left half open."""
    var rig = Rig()
    var store = _vanished(rig, 100)
    var a = sized_layer("f", 100, 1)
    var b = sized_layer("f", 100, 2)
    remove_tree(rig.root() + "/trash")
    store.sealer.fail_unseals_in_place = 1
    var failure = need(ensure_failure(store, wanted(b)), "no unseal")
    assert_true(failure.kind() == ErrorKind.SEAL)
    assert_equal(store.sealer.seals, 3)
    assert_true(rig.present(a.diff_id))
    assert_equal(store.stats().used, 100)
    rig.finish()


def test_a_move_that_stays_refused_and_a_seal_that_cannot_be_put_back_are_both_reported() raises:
    """A refused move and a failing seal in place are both reported, as a
    `CLEANUP` of the move's `IO` and the `SEAL`; the tree stays in place and
    counted. Catches a second failure that replaces the first."""
    var rig = Rig()
    var store = _vanished(rig, 100)
    var a = sized_layer("f", 100, 1)
    var b = sized_layer("f", 100, 2)
    remove_tree(rig.root() + "/trash")
    store.sealer.fail_seals_in_place = True
    var failure = need(ensure_failure(store, wanted(b)), "no move, no seal")
    assert_true(failure.kind() == ErrorKind.CLEANUP)
    assert_true(failure.head.kind == ErrorKind.IO)
    assert_equal(failure.head.what, "move tree to trash")
    assert_equal(len(failure.then), 1)
    assert_true(failure.then[0].kind == ErrorKind.SEAL)
    assert_true(rig.present(a.diff_id))
    assert_equal(store.stats().used, 100)
    rig.finish()


def main() raises:
    test_an_eviction_that_cannot_move_the_tree_keeps_it_counted_and_is_an_error()
    test_a_stale_tree_that_could_not_be_trashed_is_not_relabelled_current()
    test_a_second_open_of_a_directory_is_refused_and_takes_nothing_from_the_first()
    test_pin_directories_of_trees_that_are_gone_are_swept_at_open()
    test_entries_have_the_modes_the_design_states()
    test_a_record_is_written_only_after_the_seal_returned_synced()
    test_ensure_pinned_pins_the_tree_before_it_is_returned_and_on_a_hit()
    test_a_tree_that_cannot_fit_the_budget_is_refused_before_the_fetch()
    test_a_tree_in_place_that_the_store_does_not_hold_is_not_taken_for_the_new_content()
    test_a_tree_whose_directory_vanished_still_leaves_the_table()
    test_a_refused_move_unseals_the_tree_and_moves_it_on_the_second_try()
    test_a_move_that_stays_refused_seals_the_tree_again()
    test_a_stage_whose_move_is_refused_is_unsealed_moved_and_sealed_in_place()
    test_a_move_refused_twice_seals_the_stage_again_and_a_retry_places_the_tree()
    test_a_stage_that_cannot_be_unsealed_fails_with_the_seal_error_and_is_sealed_again()
    test_a_seal_in_place_that_fails_moves_the_tree_back_out_of_trees()
    test_a_record_that_cannot_be_written_leaves_nothing_in_place_and_a_retry_places_the_tree()
    test_a_placed_tree_whose_move_out_is_refused_is_unsealed_and_moved_on_the_second_try()
    test_a_placed_tree_that_cannot_be_moved_out_is_sealed_again_and_the_failure_is_reported()
    test_a_tree_that_cannot_be_unsealed_for_the_move_is_sealed_again_and_stays_counted()
    test_a_move_that_stays_refused_and_a_seal_that_cannot_be_put_back_are_both_reported()
    print("test_review: PASS")
