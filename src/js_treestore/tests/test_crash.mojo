# =============================================================================
# test_crash.mojo: a process that dies after any step of making a tree leaves
# something the next start reconciles.
#
# The ported test of crates/js-treestore/tests/treestore/crash.rs:
#   every_step_dies_without_cleaning_up_and_the_next_start_reconciles.
#
# Differences from the Rust test: the hook is `StopAt(step)`, a crash hook value
# the store owns; the six steps are walked in a loop of this one test as in
# Rust; `in_flight` is not read (the store has none).
# =============================================================================

from js_treestore import ErrorKind, RunId, Step
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    FakeSpace,
    Rig,
    StopAt,
    ensure_failure_with,
    have,
    need,
    open_plain,
    open_with,
    sized_layer,
    wanted,
)
from std.testing import assert_equal, assert_true


def test_every_step_dies_without_cleaning_up_and_the_next_start_reconciles() raises:
    """After each of the six steps, a hook that stops there makes `ensure` fail
    with `CRASHED` of that step and leaves the blob in `tmp/` and, from `Staged`
    to `Sealed`, the stage, with no tree counted; the next start sweeps all of
    it and finds a tree only if the record was written, and an `ensure` after it
    fetches again only when it was not. Catches a crash path that cleans up, and
    a start that trusts a tree with no record."""
    for at in range(6):
        var step = Step(_v=UInt8(at))
        var rig = Rig()
        var l = sized_layer("f", 10, 1)
        var source = FakeSource()
        have(source, l)
        var store = open_with(
            rig, source^, FakeSealer(), StopAt(step), rig.cfg(), List[RunId](), FakeSpace()
        )
        var failure = need(ensure_failure_with(store, wanted(l)), step.name())
        assert_true(failure.kind() == ErrorKind.CRASHED)
        assert_true(failure.head.step == step)
        assert_equal(String(failure), "stopped after " + String(step.name()))
        # The dead process cleaned nothing up.
        assert_equal(len(rig.names("tmp")), 1)
        var staged = step >= Step.STAGED and step <= Step.SEALED
        assert_equal(len(rig.names("stage")), 1 if staged else 0)
        assert_equal(store.stats().trees, 0)
        var served = store.source.copy()
        var sealer = store.sealer.copy()
        _ = store^
        # The next start finds a tree only if the record was written.
        var next = open_plain(rig, served^, sealer^, rig.cfg())
        assert_equal(len(rig.names("tmp")), 0)
        assert_equal(len(rig.names("stage")), 0)
        assert_equal(len(rig.names("trash")), 0)
        var complete = step >= Step.RECORDED
        assert_equal(next.stats().trees, 1 if complete else 0)
        assert_equal(rig.present(l.diff_id), complete)
        var fetched = next.source.fetches
        _ = next.ensure(wanted(l))
        assert_equal(next.source.fetches, fetched + (0 if complete else 1))
        assert_equal(next.stats().used, 10)
        rig.finish()


def main() raises:
    test_every_step_dies_without_cleaning_up_and_the_next_start_reconciles()
    print("test_crash: PASS")
