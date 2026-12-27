# =============================================================================
# test_evict.mojo: eviction: the budget, the free-space low-water mark, recency,
# and what is never evicted.
#
# The ported tests of crates/js-treestore/tests/treestore/evict.rs, in its
# order:
#   the_least_recently_used_tree_goes_first_and_a_hit_is_a_use,
#   a_pinned_tree_is_skipped_and_the_next_goes,
#   nothing_is_evicted_when_every_tree_is_pinned_kept_or_too_recent,
#   the_budget_holds_across_a_run_of_ensures,
#   the_free_space_low_water_mark_evicts_too.
#
# Differences from the Rust tests: the clock is komira's `ManualClock`, which
# the rig moves in milliseconds; the volume of the low-water test is
# `FakeSpace`, which reads what the tree directories leave of 350 bytes.
# =============================================================================

from js_bundle import DiffId
from std.testing import assert_equal, assert_false, assert_true

from js_treestore import Config, ErrorKind, NoCrash
from js_treestore.fakes import (
    FakeSealer,
    FakeSource,
    FakeSpace,
    Rig,
    ensure_failure,
    have,
    need,
    open_plain,
    open_with,
    pin_failure,
    run_id,
    sized_layer,
    wanted,
)
from js_treestore import RunId


def _budget(rig: Rig, bytes: UInt64) -> Config:
    return Config(budget_bytes=bytes)


def test_the_least_recently_used_tree_goes_first_and_a_hit_is_a_use() raises:
    """With room for three trees of 100 bytes, the first is used again, so the
    second is the oldest and is the one a fourth evicts; the trash is left
    empty. Catches an eviction by age of making instead of by use, and a
    victim left in `trash/`."""
    var rig = Rig()
    var source = FakeSource()
    var ids = List[DiffId]()
    for fill in range(1, 4):
        var l = sized_layer("f", 100, UInt8(fill))
        have(source, l)
        ids.append(l.diff_id.copy())
    var l4 = sized_layer("f", 100, 4)
    have(source, l4)
    var store = open_plain(rig, source^, FakeSealer(), _budget(rig, 300))
    for fill in range(1, 4):
        _ = store.ensure(wanted(sized_layer("f", 100, UInt8(fill))))
    # The first is used again, so the second is the oldest.
    _ = store.ensure(wanted(sized_layer("f", 100, 1)))
    _ = store.ensure(wanted(l4))
    assert_true(rig.present(ids[0]))
    assert_false(rig.present(ids[1]))
    assert_true(rig.present(ids[2]))
    assert_true(rig.present(l4.diff_id))
    assert_equal(len(rig.names("trash")), 0)
    rig.finish()


def test_a_pinned_tree_is_skipped_and_the_next_goes() raises:
    """The oldest tree is pinned, so the other one goes for the third; the pin
    survives. Catches an eviction of a pinned tree."""
    var rig = Rig()
    var source = FakeSource()
    var ids = List[DiffId]()
    for fill in range(1, 3):
        var l = sized_layer("f", 100, UInt8(fill))
        have(source, l)
        ids.append(l.diff_id.copy())
    var l3 = sized_layer("f", 100, 3)
    have(source, l3)
    var store = open_plain(rig, source^, FakeSealer(), _budget(rig, 200))
    for fill in range(1, 3):
        _ = store.ensure(wanted(sized_layer("f", 100, UInt8(fill))))
    var handle = store.pin(ids[0], run_id("r1"))
    _ = store.ensure(wanted(l3))
    assert_true(rig.present(ids[0]))
    assert_false(rig.present(ids[1]))
    assert_true(rig.present(l3.diff_id))
    store.unpin(handle^)
    rig.finish()


def test_nothing_is_evicted_when_every_tree_is_pinned_kept_or_too_recent() raises:
    """A kept tree, a pinned tree and (after the pin ends) a tree used within
    the minimum age are not evicted: the new tree finds `NO_SPACE`, with the
    bytes it needs, what is used and the budget, written in full, and is not
    placed. Once the minimum age has passed the unpinned tree goes and the kept
    one stays. Catches an eviction of a kept, pinned or recent tree, and a
    stage left behind by a refusal."""
    var rig = Rig()
    var kept = sized_layer("f", 100, 1)
    var pinned = sized_layer("f", 100, 2)
    var third = sized_layer("f", 100, 3)
    var source = FakeSource()
    have(source, kept)
    have(source, pinned)
    have(source, third)
    var keep = List[DiffId]()
    keep.append(kept.diff_id.copy())
    var store = open_plain(
        rig,
        source^,
        FakeSealer(),
        Config(budget_bytes=200, min_age_ms=1000, keep=keep),
    )
    _ = store.ensure(wanted(kept))
    _ = store.ensure(wanted(pinned))
    var handle = store.pin(pinned.diff_id, run_id("r1"))
    rig.advance(5000)
    # Kept and pinned: no room, and the new tree is not placed.
    var failure = need(ensure_failure(store, wanted(third)), "no room")
    assert_true(failure.kind() == ErrorKind.NO_SPACE)
    assert_equal(failure.head.needed, 100)
    assert_equal(failure.head.used, 200)
    assert_equal(failure.head.budget, 200)
    assert_equal(String(failure), "no space: 100 bytes needed, 200 used of 200")
    assert_false(rig.present(third.diff_id))
    assert_equal(len(rig.names("stage")), 0)
    assert_true(rig.present(kept.diff_id))
    assert_true(rig.present(pinned.diff_id))
    store.unpin(handle^)
    # Unpinned but just used again: too recent.
    _ = store.ensure(wanted(pinned))
    failure = need(ensure_failure(store, wanted(third)), "too recent")
    assert_true(failure.kind() == ErrorKind.NO_SPACE)
    # Old enough now.
    rig.advance(1000)
    _ = store.ensure(wanted(third))
    assert_false(rig.present(pinned.diff_id))
    assert_true(rig.present(kept.diff_id))
    assert_true(rig.present(third.diff_id))
    rig.finish()


def test_the_budget_holds_across_a_run_of_ensures() raises:
    """Five trees of 100 bytes under a budget of 250 never take more than 250,
    and the two newest are the ones left. Catches a budget that is checked once
    instead of at every placement."""
    var rig = Rig()
    var source = FakeSource()
    var ids = List[DiffId]()
    for fill in range(1, 6):
        var l = sized_layer("f", 100, UInt8(fill))
        have(source, l)
        ids.append(l.diff_id.copy())
    var store = open_plain(rig, source^, FakeSealer(), _budget(rig, 250))
    for fill in range(1, 6):
        _ = store.ensure(wanted(sized_layer("f", 100, UInt8(fill))))
        assert_true(store.stats().used <= 250)
    assert_false(rig.present(ids[2]))
    assert_true(rig.present(ids[3]))
    assert_true(rig.present(ids[4]))
    assert_equal(store.stats().trees, 2)
    rig.finish()


def test_the_free_space_low_water_mark_evicts_too() raises:
    """On a volume of 350 bytes, three trees of 100 leave 50 free, under the
    mark of 100: `trim` evicts the oldest and stops once the mark holds. A
    volume that stays full leaves nothing to evict, so `trim` evicts every tree
    it may and answers `NO_SPACE`. Catches a low-water mark that is not read,
    and one that evicts past the mark."""
    var rig = Rig()
    var source = FakeSource()
    var ids = List[DiffId]()
    for fill in range(1, 4):
        var l = sized_layer("f", 100, UInt8(fill))
        have(source, l)
        ids.append(l.diff_id.copy())
    var store = open_with(
        rig,
        source^,
        FakeSealer(),
        NoCrash(),
        Config(low_water_free_bytes=100),
        List[RunId](),
        FakeSpace(rig.root(), 350),
    )
    for fill in range(1, 4):
        _ = store.ensure(wanted(sized_layer("f", 100, UInt8(fill))))
    # 300 bytes in, 50 free: under the mark. Trim evicts.
    store.trim()
    assert_false(rig.present(ids[0]))
    assert_true(rig.present(ids[1]))
    assert_true(rig.present(ids[2]))
    var served = store.source.copy()
    var sealer = store.sealer.copy()
    _ = store^
    # A volume that stays full leaves nothing to evict.
    var full = open_with(
        rig,
        served^,
        sealer^,
        NoCrash(),
        Config(low_water_free_bytes=UInt64(1) << 40),
        List[RunId](),
        FakeSpace(rig.root(), 0, Optional[UInt64](UInt64(0))),
    )
    var failed = Optional[ErrorKind]()
    try:
        full.trim()
    except e:
        failed = Optional[ErrorKind](e.kind())
    assert_true(failed and failed.value() == ErrorKind.NO_SPACE)
    assert_equal(full.stats().trees, 0)
    rig.finish()


def main() raises:
    test_the_least_recently_used_tree_goes_first_and_a_hit_is_a_use()
    test_a_pinned_tree_is_skipped_and_the_next_goes()
    test_nothing_is_evicted_when_every_tree_is_pinned_kept_or_too_recent()
    test_the_budget_holds_across_a_run_of_ensures()
    test_the_free_space_low_water_mark_evicts_too()
    print("test_evict: PASS")
