# =============================================================================
# test_profile_store.mojo: the durable per-key profiles: the curve a key gets, the
# runs that do not enter, the index and curves a reopen rebuilds, and the
# least-recently-used eviction in the write of the key that needed the room.
#
# The port of the tests of the test module of
# crates/js-usage/src/profile_store.rs:
# a_key_has_a_curve_from_its_third_run, a_run_that_does_not_enter_writes_nothing,
# reopening_rebuilds_the_same_index_and_curves,
# the_least_recently_used_key_is_evicted_in_the_same_write,
# the_key_being_written_is_never_its_own_victim,
# one_byte_over_the_budget_evicts_one_key,
# keys_of_the_same_day_are_evicted_in_key_order_after_a_reopen and
# a_row_larger_than_the_budget_is_refused_and_evicts_nothing. The rest are in
# test_profile_store_rows.mojo (the failures and the touches) and
# test_profile_store_shared.mojo (two servers over one store).
#
# Catches: a curve handed out after two runs, none after three, a fit that is not
# what the stored ring gives, a first run that is not stored; a refused run that
# leaves a row or a write behind; an index or cache rebuilt differently from the
# one that wrote the rows; eviction of the most recent key instead of the least
# recent, a use that does not count, an older day not evicted before a newer one,
# an evicted key still served from the cache, eviction in a separate write; the
# key being written being its own victim; a budget one byte short taken as met;
# keys of one day evicted in an order that depends on the process; a row larger
# than the budget evicting every other key and then failing.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_usage import Admitted, RunMinute, RunSeries
from js_state import StoreError
from js_usage.codec import RowError
from js_usage.profile_kit import (
    PS,
    learn,
    learn_one,
    one_row_size,
    open_ps,
    pk,
    rig,
    row_bytes,
    run,
    run_err,
    stored,
)
from js_usage.profile_store import ProfileError
from js_usage.testkit import series


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i])
    return out^


def test_a_key_has_a_curve_from_its_third_run() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 100)
    assert_true(ps.is_empty())
    for n in range(1, 4):
        assert_true(ps.run_ended(pk("a"), run(), 100) == Admitted.Yes)
        var has = Bool(ps.curves().curve_of_name(pk("a")))
        assert_equal(has, n == 3)
    var p = ps.profile(pk("a")).value().copy()
    assert_equal(p.runs, UInt16(3))
    assert_equal(len(p.fit.value().points), 2)
    assert_equal(UInt64(p.bytes), row_bytes(r, "a"))
    assert_equal(ps.total_bytes(), UInt64(p.bytes))
    assert_equal(len(ps), 1)
    var curve = ps.curves().curve_of_name(pk("a")).value().copy()
    assert_equal(curve.points()[1].cores_milli, UInt32(200))
    assert_equal(ps.curves().wall_minutes_p90_of(pk("a")).value(), UInt32(2))


def test_a_run_that_does_not_enter_writes_nothing() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 100)
    assert_true(
        ps.run_ended(pk("a"), RunSeries.default(), 100) == Admitted.Empty
    )
    # Ten minutes of which only the first and the last are there.
    var holey_minutes = List[RunMinute]()
    holey_minutes.append(RunMinute(minute=0, cores_milli=1, ws_bytes=1))
    holey_minutes.append(RunMinute(minute=9, cores_milli=1, ws_bytes=1))
    var holey = RunSeries(minutes=holey_minutes^, flags=0)
    assert_true(
        ps.run_ended(pk("a"), holey, 100) == Admitted.MissingMinutes
    )
    assert_equal(r.store[].txn_count(), 0)
    assert_equal(len(stored(r)), 0)
    assert_false(Bool(ps.profile(pk("a"))))


def test_reopening_rebuilds_the_same_index_and_curves() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 100)
    learn(ps, "a", 100)
    learn(ps, "b", 101)
    var count = len(ps)
    var total = ps.total_bytes()
    var curve = ps.curves().curve_of_name(pk("a")).value().copy()
    _ = ps^

    var again = open_ps(r, 1 << 20, 101)
    assert_equal(len(again), count)
    assert_equal(again.total_bytes(), total)
    assert_true(again.curves().curve_of_name(pk("a")).value() == curve)
    assert_true(Bool(again.curves().curve_of_name(pk("b"))))
    assert_equal(again.profile(pk("a")).value().last_used_day, UInt64(100))
    assert_equal(again.corrupt_rows(), 0)


def test_the_least_recently_used_key_is_evicted_in_the_same_write() raises:  # (ported)
    var r = rig()
    var probe_rig = rig()
    var probe = open_ps(probe_rig, 1 << 20, 10)
    learn(probe, "x", 10)
    var one = probe.total_bytes()

    var ps = open_ps(r, 3 * one, 10)
    learn(ps, "a", 10)
    learn(ps, "b", 10)
    learn(ps, "c", 10)
    # A budget met exactly evicts nothing.
    assert_equal(ps.total_bytes(), 3 * one)
    assert_true(stored(r) == _names("a", "b", "c"))

    # `a` was used last of the three: `b` is next to go.
    ps.touch(pk("a"), 10)
    var before = r.store[].txn_count()
    learn_one(ps, "d", 10)
    # `b` went, in the write of d's first run.
    assert_true(stored(r) == _names("a", "c", "d"))
    # An evicted key is charged flat.
    assert_false(Bool(ps.curves().curve_of_name(pk("b"))))
    assert_true(Bool(ps.curves().curve_of_name(pk("a"))))
    # Put and delete in one transaction.
    assert_equal(r.store[].txn_count(), before + 1)
    learn_one(ps, "d", 10)
    learn_one(ps, "d", 10)
    assert_true(stored(r) == _names("a", "c", "d"))
    assert_true(ps.total_bytes() <= 3 * one)

    # A key last used on an older day goes before one used later in the day.
    ps.touch(pk("c"), 11)
    ps.touch(pk("d"), 11)
    learn_one(ps, "e", 11)
    # `a` (day 10) went, and only `a`.
    assert_true(stored(r) == _names("c", "d", "e"))


def test_the_key_being_written_is_never_its_own_victim() raises:  # (ported)
    var one_run = one_row_size()
    var two_probe = rig()
    var probe = open_ps(two_probe, 1 << 20, 10)
    learn_one(probe, "x", 10)
    learn_one(probe, "x", 10)
    var two = probe.total_bytes()
    assert_true(two > one_run)
    var r = rig()
    var ps = open_ps(r, one_run + two - 1, 10)
    learn_one(ps, "a", 10)
    learn_one(ps, "b", 10)
    # Both fit while `a` has one run.
    assert_true(stored(r) == _names("a", "b"))
    # `a` is the least recently used, and its second run no longer fits beside
    # `b`.
    learn_one(ps, "a", 10)
    assert_true(stored(r) == _names("a"))
    assert_equal(ps.profile(pk("a")).value().runs, UInt16(2))
    assert_equal(ps.total_bytes(), two)


def test_one_byte_over_the_budget_evicts_one_key() raises:  # (ported)
    var one = one_row_size()
    var r = rig()
    var ps = open_ps(r, 2 * one - 1, 10)
    learn_one(ps, "a", 10)
    learn_one(ps, "b", 10)
    assert_true(stored(r) == _names("b"))


def test_keys_of_the_same_day_are_evicted_in_key_order_after_a_reopen() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 10)
    for k in ["c", "a", "b"]:
        learn_one(ps, k, 10)
    var one = row_bytes(r, "a")
    _ = ps^
    var again = open_ps(r, 3 * one, 10)
    learn_one(again, "d", 10)
    # `a` is the least in key order.
    assert_true(stored(r) == _names("b", "c", "d"))


def test_a_row_larger_than_the_budget_is_refused_and_evicts_nothing() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 10)
    learn_one(ps, "a", 10)
    var small = ps.total_bytes()
    var tight = open_ps(r, small + 2, 10)
    var minutes = List[Tuple[UInt32, UInt64]]()
    for _ in range(40):
        minutes.append((UInt32(1), UInt64(1)))
    var err = run_err(tight, "b", series(minutes), 10)
    assert_true(err.is_too_large())
    assert_true("cannot fit a budget" in String(err))
    assert_true(stored(r) == _names("a"))
    assert_equal(len(tight), 1)


def test_profile_error_texts() raises:
    """Every variant of `ProfileError` writes the Rust text and equals only
    itself."""
    var store_error = ProfileError.store(StoreError.failed("x"))
    assert_true(store_error.is_store())
    assert_equal(String(store_error), "state store: state store failure: x")
    var corrupt = ProfileError.corrupt("k", RowError.truncated())
    assert_true(corrupt.is_corrupt())
    assert_equal(
        String(corrupt), "profile row k is corrupt: profile row is truncated"
    )
    var conflict = ProfileError.conflict("k")
    assert_true(conflict.is_conflict())
    assert_equal(
        String(conflict), "profile row k was changed by another writer"
    )
    var large = ProfileError.too_large("k", 90, 80)
    assert_equal(
        String(large),
        "profile row k of 90 bytes cannot fit a budget of 80 bytes",
    )
    assert_true(conflict == ProfileError.conflict("k"))
    assert_true(conflict != ProfileError.conflict("j"))
    assert_true(large != conflict)
    assert_true(corrupt != ProfileError.corrupt("k", RowError.trailing()))


def main() raises:
    test_a_key_has_a_curve_from_its_third_run()
    test_a_run_that_does_not_enter_writes_nothing()
    test_reopening_rebuilds_the_same_index_and_curves()
    test_the_least_recently_used_key_is_evicted_in_the_same_write()
    test_the_key_being_written_is_never_its_own_victim()
    test_one_byte_over_the_budget_evicts_one_key()
    test_keys_of_the_same_day_are_evicted_in_key_order_after_a_reopen()
    test_a_row_larger_than_the_budget_is_refused_and_evicts_nothing()
    test_profile_error_texts()
    print("test_profile_store: PASS")
