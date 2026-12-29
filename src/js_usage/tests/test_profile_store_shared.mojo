# =============================================================================
# test_profile_store_shared.mojo: two servers' profile stores over one state
# store: each evicts a row only at the version it last saw the row at, so a row the
# other rewrote since is kept.
#
# The port of the tests of crates/js-usage/src/profile_store/tests/shared.rs:
# a_victim_the_other_server_rewrote_is_kept_and_the_next_ones_go,
# a_victim_the_other_server_deleted_leaves_the_index,
# a_victim_rewritten_unreadable_is_kept_on_the_day_known and
# victims_that_keep_changing_fail_the_write.
#
# Catches: an eviction that deletes a row whatever version it holds, which deletes
# `a` and `b` and keeps `d`; a store that keeps counting a row that is gone, which
# would evict `b` for space that is free; a refresh that drops a row it cannot read
# from the index while the row is still stored; an eviction that plans again for
# ever, and one that deletes a victim it could not read again.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import Cond, Entry, Txn
from js_usage.profile_kit import (
    learn_one,
    one_row_size,
    one_run_row,
    open_ps,
    pk,
    rig,
    run,
    run_err,
    stored,
)
from js_usage.profile_store import KEY_PREFIX
from js_usage.testkit import entry, put


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i])
    return out^


def test_a_victim_the_other_server_rewrote_is_kept_and_the_next_ones_go() raises:  # (ported)
    var r = rig()
    var one = one_row_size()
    var first = open_ps(r, 1 << 20, 10)
    for key in ["a", "b", "d"]:
        learn_one(first, key, 10)
    var second = open_ps(r, 2 * one, 10)
    first.touch(pk("a"), 11)
    assert_equal(first.persist_touches(), 1)

    learn_one(second, "c", 11)
    # `b` and `d` went, `a` stayed.
    assert_true(stored(r) == _names("a", "c"))
    assert_equal(len(second), 2)
    assert_equal(second.total_bytes(), 2 * one)
    var a = second.profile(pk("a")).value().copy()
    # The other server's use is read.
    assert_equal(a.last_used_day, UInt64(11))


def test_a_victim_the_other_server_deleted_leaves_the_index() raises:  # (ported)
    var r = rig()
    var one = one_row_size()
    var first = open_ps(r, 1 << 20, 10)
    learn_one(first, "a", 10)
    learn_one(first, "b", 10)
    var second = open_ps(r, 2 * one, 10)
    var gone = r.fake[].txn(Txn().delete(KEY_PREFIX + "a", Cond.any()))
    assert_true(gone.is_ok())

    learn_one(second, "c", 10)
    assert_true(stored(r) == _names("b", "c"))
    assert_equal(len(second), 2)
    assert_equal(second.total_bytes(), 2 * one)
    assert_true(not Bool(second.profile(pk("a"))))


def test_a_victim_rewritten_unreadable_is_kept_on_the_day_known() raises:  # (ported)
    var r = rig()
    var one = one_row_size()
    var first = open_ps(r, 1 << 20, 10)
    learn_one(first, "a", 10)
    learn_one(first, "b", 10)
    var second = open_ps(r, 2 * one, 10)
    var garbage = List[UInt8](length=Int(one), fill=UInt8(0xFF))
    put(r.fake, KEY_PREFIX + "a", garbage)

    learn_one(second, "c", 10)
    # `b` went in place of `a`.
    assert_true(stored(r) == _names("a", "c"))
    assert_equal(len(second), 2)


def test_victims_that_keep_changing_fail_the_write() raises:  # (ported)
    var r = rig()
    var one = one_row_size()
    var first = open_ps(r, 1 << 20, 10)
    learn_one(first, "a", 10)
    learn_one(first, "b", 10)
    var second = open_ps(r, 2 * one, 10)
    var rewrites = List[Entry]()
    rewrites.append(entry(KEY_PREFIX + "a", one_run_row(10)))
    rewrites.append(entry(KEY_PREFIX + "b", one_run_row(10)))
    r.store[].set_get_hook(rewrites, False, False)
    var before = r.store[].txn_count()
    var err = run_err(second, "c", run(), 10)
    assert_equal(String(err), "profile row c was changed by another writer")
    # The first plan and eight more.
    assert_equal(r.store[].txn_count(), before + 9)
    assert_true(stored(r) == _names("a", "b"))

    # The read of the victims after the conflict fails.
    r.store[].clear_get_hook()
    r.store[].set_get_hook(rewrites, True, True)
    var failed = run_err(second, "c", run(), 10)
    assert_true(failed.is_store())
    assert_true(stored(r) == _names("a", "b"))


def main() raises:
    test_a_victim_the_other_server_rewrote_is_kept_and_the_next_ones_go()
    test_a_victim_the_other_server_deleted_leaves_the_index()
    test_a_victim_rewritten_unreadable_is_kept_on_the_day_known()
    test_victims_that_keep_changing_fail_the_write()
    print("test_profile_store_shared: PASS")
