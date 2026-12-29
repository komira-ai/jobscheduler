# =============================================================================
# test_profile_store_rows.mojo: the profile store against a store that fails and
# a second writer that gets in: failures that leave no half state, a row changed
# between its read and its write, a touch that costs no write, and the rows that
# vanish, change or do not read.
#
# The port of the tests of the test module of
# crates/js-usage/src/profile_store.rs:
# a_failing_store_leaves_no_half_state,
# a_row_changed_between_read_and_write_is_read_again_once,
# a_touch_writes_nothing_and_its_day_is_persisted_once,
# persisting_a_touch_meets_a_vanished_changed_or_corrupt_row,
# a_key_idle_more_than_60_days_is_stale_and_has_no_curve,
# an_unreadable_row_is_skipped_at_open_and_replaced_by_the_next_run and
# a_failing_scan_fails_the_open.
#
# Catches: a failed write leaving victims deleted, the index or the cache changed;
# a second writer's change overwritten (the write must carry the version it read),
# no retry, a retry that loops for ever; a read that writes, a write per touch, a
# day that does not reach the store, a second write for a day already written; a
# row that vanished, was changed or is unreadable making the daily persist fail for
# ever or write over another writer; a key idle over 60 days getting a curve, the
# staleness edge off by one, a run not counting as a use; one unreadable row (or a
# name outside the key grammar) stopping the server from starting, and a key stuck
# on its bad row for good.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import Cond, Entry, Txn
from js_usage import ProfileCurves
from js_usage.codec import decode, encode
from js_usage.curves import STALE_DAYS
from js_usage.profile_kit import (
    PS,
    learn,
    learn_one,
    open_ps,
    persist_err,
    pk,
    profile_err,
    rig,
    run,
    run_err,
    stored,
)
from js_usage.profile_store import KEY_PREFIX, ProfileError
from js_usage.ring import Ring
from js_usage.testkit import entry, put


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i])
    return out^


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _writes(key: String, value: List[UInt8]) -> List[Entry]:
    """The one write a hook makes."""
    var out = List[Entry]()
    out.append(entry(key, value))
    return out^


def test_a_failing_store_leaves_no_half_state() raises:  # (ported)
    var r = rig()
    var probe_rig = rig()
    var probe = open_ps(probe_rig, 1 << 20, 10)
    learn(probe, "x", 10)
    var one = probe.total_bytes()
    var ps = open_ps(r, one, 10)
    learn(ps, "a", 10)
    var total = ps.total_bytes()
    var rows = stored(r)

    r.store[].set_fail_batch(True)
    var err = run_err(ps, "b", run(), 10)
    assert_true(err.is_store())
    assert_equal(ps.total_bytes(), total)
    assert_equal(len(ps), 1)
    assert_true(stored(r) == rows)
    # The victim is still served.
    assert_true(Bool(ps.curves().curve_of_name(pk("a"))))

    r.store[].set_fail_batch(False)
    r.store[].set_fail_get(True)
    assert_true(run_err(ps, "b", run(), 10).is_store())
    assert_true(profile_err(ps, "a").is_store())
    # Nothing due, nothing read.
    assert_equal(ps.persist_touches(), 0)
    ps.touch(pk("a"), 11)
    assert_true(persist_err(ps).is_store())
    r.store[].set_fail_get(False)
    assert_true(stored(r) == rows)


def test_a_row_changed_between_read_and_write_is_read_again_once() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 10)
    learn_one(ps, "a", 10)
    var name = KEY_PREFIX + "a"
    # The other writer replaces the row once, with a ring of five runs.
    var five = Ring()
    for _ in range(5):
        _ = five.push(run())
    r.store[].set_get_hook(_writes(name, encode(10, five)), True, False)
    learn_one(ps, "a", 10)
    # Their five and ours.
    assert_equal(ps.profile(pk("a")).value().runs, UInt16(6))

    # A writer that changes the row on every read wins both tries.
    r.store[].set_get_hook(_writes(name, encode(10, Ring())), False, False)
    var err = run_err(ps, "a", run(), 10)
    assert_equal(String(err), "profile row a was changed by another writer")


def test_a_touch_writes_nothing_and_its_day_is_persisted_once() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 10)
    learn(ps, "a", 10)
    learn(ps, "b", 10)
    var before = r.store[].txn_count()
    for _ in range(5):
        ps.touch(pk("a"), 12)
    ps.touch(pk("absent"), 12)
    # Touch is in memory only.
    assert_equal(r.store[].txn_count(), before)
    assert_equal(ps.profile(pk("a")).value().last_used_day, UInt64(12))
    # The store still holds the old day.
    var held = r.fake[].get("usage/key/a").value().copy()
    assert_equal(decode(held.value).last_used_day, UInt64(10))

    # Only `a` was used.
    assert_equal(ps.persist_touches(), 1)
    assert_equal(r.store[].txn_count(), before + 1)
    # Nothing new to write.
    assert_equal(ps.persist_touches(), 0)
    assert_equal(r.store[].txn_count(), before + 1)

    # A touch with an older day does not move the day back.
    ps.touch(pk("a"), 11)
    assert_equal(ps.persist_touches(), 0)
    var a_size = UInt64(len(r.fake[].get("usage/key/a").value().value))
    var b_size = UInt64(len(r.fake[].get("usage/key/b").value().value))
    assert_equal(ps.total_bytes(), a_size + b_size)
    _ = ps^
    var again = open_ps(r, 1 << 20, 12)
    assert_equal(again.profile(pk("a")).value().last_used_day, UInt64(12))


def test_persisting_a_touch_meets_a_vanished_changed_or_corrupt_row() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 10)
    learn_one(ps, "a", 10)

    ps.touch(pk("a"), 11)
    put(r.fake, "usage/key/a", _bytes(9))
    var err = persist_err(ps)
    assert_true(err.is_corrupt())
    assert_true("a is corrupt" in String(err))

    # A write between the read and the write.
    var good = encode(10, Ring())
    put(r.fake, "usage/key/a", good)
    r.store[].set_get_hook(_writes("usage/key/a", good), False, False)
    assert_true(persist_err(ps).is_conflict())
    r.store[].clear_get_hook()

    r.store[].set_fail_batch(True)
    assert_true(persist_err(ps).is_store())
    r.store[].set_fail_batch(False)

    var gone = r.fake[].txn(Txn().delete("usage/key/a", Cond.any()))
    assert_true(gone.is_ok())
    assert_equal(ps.persist_touches(), 0)
    # The vanished row left the index.
    assert_true(ps.is_empty())
    assert_equal(ps.total_bytes(), 0)


def test_a_key_idle_more_than_60_days_is_stale_and_has_no_curve() raises:  # (ported)
    var r = rig()
    var ps = open_ps(r, 1 << 20, 100)
    learn(ps, "a", 100)
    var p = ps.profile(pk("a")).value().copy()
    # A run that ends is a use.
    assert_equal(p.last_used_day, UInt64(100))
    assert_equal(STALE_DAYS, UInt64(60))
    assert_false(p.is_stale(160))
    assert_true(p.is_stale(161))
    ps.curves().set_today(160)
    assert_true(Bool(ps.curves().curve_of_name(pk("a"))))
    ps.curves().set_today(161)
    assert_false(Bool(ps.curves().curve_of_name(pk("a"))))
    # Opening on a later day applies the rule from the start.
    var late = open_ps(r, 1 << 20, 161)
    assert_false(Bool(late.curves().curve_of_name(pk("a"))))
    # A run later renews it.
    learn_one(ps, "a", 170)
    ps.curves().set_today(170)
    assert_true(Bool(ps.curves().curve_of_name(pk("a"))))


def test_an_unreadable_row_is_skipped_at_open_and_replaced_by_the_next_run() raises:  # (ported)
    var r = rig()
    put(r.fake, "usage/key/bad", _bytes(0xFF))
    put(r.fake, "usage/key/Upper", encode(1, Ring()))
    put(r.fake, "usage/key/ok", encode(1, Ring()))
    var ps = open_ps(r, 1 << 20, 10)
    assert_equal(ps.corrupt_rows(), 2)
    assert_equal(len(ps), 1)
    assert_true(profile_err(ps, "bad").is_corrupt())
    assert_equal(ps.profile(pk("ok")).value().runs, UInt16(0))
    learn_one(ps, "bad", 10)
    assert_equal(ps.profile(pk("bad")).value().runs, UInt16(1))


def test_a_failing_scan_fails_the_open() raises:  # (ported)
    var r = rig()
    r.store[].set_fail_scan_prefix(True)
    var failed = Optional[ProfileError]()
    try:
        _ = PS.open(r.store.copy(), ProfileCurves(), 1, 0)
    except e:
        failed = Optional[ProfileError](e^)
    assert_true(Bool(failed))
    assert_true(failed.value().is_store())
    assert_true("state store" in String(failed.value()))


def main() raises:
    test_a_failing_store_leaves_no_half_state()
    test_a_row_changed_between_read_and_write_is_read_again_once()
    test_a_touch_writes_nothing_and_its_day_is_persisted_once()
    test_persisting_a_touch_meets_a_vanished_changed_or_corrupt_row()
    test_a_key_idle_more_than_60_days_is_stale_and_has_no_curve()
    test_an_unreadable_row_is_skipped_at_open_and_replaced_by_the_next_run()
    test_a_failing_scan_fails_the_open()
    print("test_profile_store_rows: PASS")
