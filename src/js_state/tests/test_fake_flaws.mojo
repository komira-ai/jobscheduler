# =============================================================================
# test_fake_flaws.mojo: what each write, clock, durability, counter, feed and
# trim `Flaw` of the in-memory store does differently from a correct store,
# asserted on the fake directly, and the prefix scan flaw.
#
# The conformance suite (src/js_state_conformance) proves that a clause fails
# on a store with the flaw; these tests prove what the flaw itself returns, so
# a flaw that stopped misbehaving is seen here and not only as a clause that
# no longer fails. The scan flaws are in test_fake_flaws_scan.mojo and the
# flaws that need two threads in test_fake_races.mojo. Time is a `ManualClock`
# the tests advance; no test waits for a clock.
#
# Differences from the Rust code: Rust has no such tests (its flaws are run
# only through the conformance suite); the names are the Rust variants'.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from clock import ManualClock

from js_state import (
    Cond,
    FAKE_SYNC_COST_NS,
    Fake,
    Flaw,
    RACE_KEY,
    Revision,
    StoreError,
    Txn,
)


def _put(store: Fake, key: String, value: String) raises:
    """An unconditional put, which must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put of " + key + " commits")


def _is_live(store: Fake, key: String) raises -> Bool:
    var got = store.get(key)
    if got:
        return True
    return False


def _joined(keys: List[String]) -> String:
    var out = String("")
    for i in range(len(keys)):
        if i > 0:
            out += ","
        out += keys[i]
    return out^


def _feed_keys(store: Fake, after: Revision) raises -> String:
    """The keys of the feed rows after `after`, comma separated."""
    var keys = List[String]()
    var page = store.changes(after, 10)
    for i in range(len(page.rows)):
        keys.append(page.rows[i].key)
    return _joined(keys)


def _prefix_keys(store: Fake, prefix: String) raises -> String:
    """The keys `scan_prefix(prefix)` answers, comma separated."""
    var keys = List[String]()
    var rows = store.scan_prefix(prefix)
    for i in range(len(rows)):
        keys.append(rows[i].key)
    return _joined(keys)


def _is_stale(store: Fake, after: Revision, floor: Revision) -> Bool:
    """Whether `changes(after)` is refused as the stale cursor of `floor`."""
    try:
        _ = store.changes(after, 10)
    except e:
        return e == StoreError.stale_cursor(after, floor)
    return False


def _live_at(flaw: Flaw, ttl_ns: UInt64, reading_ns: UInt64) raises -> Bool:
    """Whether a key put with `ttl_ns` at time 0 on a store with `flaw` is
    readable when the clock reads `reading_ns` (the put's own sync has moved
    the clock past `FAKE_SYNC_COST_NS` already)."""
    var clock = ManualClock()
    var store = Fake.with_flaw(clock.copy(), flaw)
    var outcome = store.txn(Txn().put_ttl("k", "v", ttl_ns, Cond.any()))
    assert_true(outcome.is_ok(), "the put with a time to live commits")
    assert_true(clock.now_ns() <= reading_ns, "the reading is not in the past")
    clock.advance_ns(reading_ns - clock.now_ns())
    return _is_live(store, "k")


def _first_counter_after_restart(flaw: Flaw) raises -> UInt64:
    """The value of the second `Next` of one counter, with a crash and reopen
    between it and the first."""
    var store = Fake.with_flaw(ManualClock(), flaw)
    var first = store.txn(Txn().next("n"))
    assert_true(first.is_ok(), "the first increment commits")
    assert_equal(first.commit().counters[0], UInt64(1), "the first value")
    var reopened = store^.restart()
    var second = reopened.txn(Txn().next("n"))
    assert_true(second.is_ok(), "the second increment commits")
    return second.commit().counters[0]


def _counter_after_abort(flaw: Flaw) raises -> UInt64:
    """The value of a `Next` that follows a transaction that bumped the same
    counter and aborted on a precondition."""
    var store = Fake.with_flaw(ManualClock(), flaw)
    _put(store, "k", "v")
    var aborted = store.txn(Txn().put("k", "w", Cond.absent()).next("n"))
    assert_true(aborted.is_err(), "k exists, so the transaction aborts")
    var next = store.txn(Txn().next("n"))
    assert_true(next.is_ok(), "the increment commits")
    return next.commit().counters[0]


def test_every_flaw_is_written_under_the_name_of_its_rust_variant() raises:
    """Each of the 28 flaws names itself as its Rust variant is spelled, both
    by `name` and when written. Catches a flaw that answers another's name,
    or a `write_to` that writes something else."""
    var flaws = List[Flaw]()
    var names = List[String]()
    flaws.append(Flaw.NONE)
    names.append("None")
    flaws.append(Flaw.NON_LINEARIZABLE_CAS)
    names.append("NonLinearizableCas")
    flaws.append(Flaw.PARTIAL_TXN)
    names.append("PartialTxn")
    flaws.append(Flaw.COUNTER_SURVIVES_ABORT)
    names.append("CounterSurvivesAbort")
    flaws.append(Flaw.COUNTER_NOT_DURABLE)
    names.append("CounterNotDurable")
    flaws.append(Flaw.CALLER_CLOCK_EXPIRY)
    names.append("CallerClockExpiry")
    flaws.append(Flaw.INCLUSIVE_EXPIRY)
    names.append("InclusiveExpiry")
    flaws.append(Flaw.FEED_PAST_PENDING)
    names.append("FeedPastPending")
    flaws.append(Flaw.PREFIX_SCAN_OPEN_PAST_MAX)
    names.append("PrefixScanOpenPastMax")
    flaws.append(Flaw.ACK_BEFORE_SYNC)
    names.append("AckBeforeSync")
    flaws.append(Flaw.UNGROUPED)
    names.append("Ungrouped")
    flaws.append(Flaw.DOUBLE_SYNC)
    names.append("DoubleSync")
    flaws.append(Flaw.SCAN_IGNORES_LIMIT)
    names.append("ScanIgnoresLimit")
    flaws.append(Flaw.SCAN_IGNORES_LOWER)
    names.append("ScanIgnoresLower")
    flaws.append(Flaw.SCAN_RESUMES_AT_TOKEN)
    names.append("ScanResumesAtToken")
    flaws.append(Flaw.SCAN_PAST_PREFIX)
    names.append("ScanPastPrefix")
    flaws.append(Flaw.SCAN_IGNORES_UPPER)
    names.append("ScanIgnoresUpper")
    flaws.append(Flaw.SCAN_INCLUDES_EXCLUDED_UPPER)
    names.append("ScanIncludesExcludedUpper")
    flaws.append(Flaw.SCAN_REVERSES_FORWARD_PAGE)
    names.append("ScanReversesForwardPage")
    flaws.append(Flaw.SCAN_REVERSE_RESUMES_AT_TOKEN)
    names.append("ScanReverseResumesAtToken")
    flaws.append(Flaw.SCAN_COUNTS_EXPIRED)
    names.append("ScanCountsExpired")
    flaws.append(Flaw.SCAN_TOKEN_ON_LAST_PAGE)
    names.append("ScanTokenOnLastPage")
    flaws.append(Flaw.SCAN_SKIPS_AHEAD)
    names.append("ScanSkipsAhead")
    flaws.append(Flaw.SCAN_STALE_VALUES)
    names.append("ScanStaleValues")
    flaws.append(Flaw.SCAN_READS_PER_ROW)
    names.append("ScanReadsPerRow")
    flaws.append(Flaw.TRIM_KEEPS_NO_FLOOR)
    names.append("TrimKeepsNoFloor")
    flaws.append(Flaw.TRIM_PAST_CURSOR)
    names.append("TrimPastCursor")
    flaws.append(Flaw.TRIM_MISCOUNTS)
    names.append("TrimMiscounts")
    assert_equal(len(flaws), 28, "every flaw is listed")
    for i in range(len(flaws)):
        assert_equal(flaws[i].name(), names[i], "the name of flaw " + String(i))
        assert_equal(String(flaws[i]), names[i], "flaw " + String(i) + " written")
        for j in range(len(flaws)):
            assert_equal(
                flaws[i] == flaws[j], i == j, "flaws " + String(i) + " and " + String(j)
            )
            assert_equal(
                flaws[i] != flaws[j], i != j, "flaws " + String(i) + " and " + String(j)
            )


def test_a_caller_clock_flaw_reads_expiry_at_the_time_the_store_opened() raises:
    """With `CALLER_CLOCK_EXPIRY` a key whose time to live has passed on the
    store's clock is still readable, because expiry is judged by the reading
    taken at open; a correct store has dropped it. Catches a flaw that judges
    expiry by the current clock, or a correct store that judges it by the
    opening one."""
    var ttl = UInt64(1_000_000)
    var reading = FAKE_SYNC_COST_NS
    assert_true(
        _live_at(Flaw.CALLER_CLOCK_EXPIRY, ttl, reading),
        "the frozen reading is before the expiry",
    )
    assert_false(
        _live_at(Flaw.NONE, ttl, reading), "the expiry has passed on the clock"
    )


def test_an_inclusive_expiry_flaw_keeps_a_key_live_at_the_reading_of_its_expiry() raises:
    """With `INCLUSIVE_EXPIRY` a key is readable at the reading that equals its
    expiry and gone one nanosecond later; a correct store drops it at the
    expiry. Catches an off-by-one on either side of the boundary."""
    var ttl = UInt64(10_000_000)
    assert_true(
        _live_at(Flaw.INCLUSIVE_EXPIRY, ttl, ttl), "live at its expiry"
    )
    assert_false(
        _live_at(Flaw.INCLUSIVE_EXPIRY, ttl, ttl + 1),
        "gone one nanosecond later",
    )
    assert_false(_live_at(Flaw.NONE, ttl, ttl), "a correct store drops it")
    assert_true(
        _live_at(Flaw.NONE, ttl, ttl - 1), "and keeps it one nanosecond before"
    )


def test_an_ack_before_sync_flaw_acknowledges_a_write_a_crash_loses() raises:
    """With `ACK_BEFORE_SYNC` a commit pays no sync and a restart loses the
    write; a correct store pays one sync and keeps it. Catches a flaw that
    syncs after all, or a correct store that does not."""
    var clock = ManualClock()
    var flawed = Fake.with_flaw(clock.copy(), Flaw.ACK_BEFORE_SYNC)
    _put(flawed, "k", "v")
    assert_equal(clock.now_ns(), UInt64(0), "no sync moved the clock")
    assert_equal(flawed.commit_stats().syncs, UInt64(0), "no sync was counted")
    assert_equal(flawed.commit_stats().txns, UInt64(1), "the commit was counted")
    var reopened = flawed^.restart()
    assert_false(_is_live(reopened, "k"), "the write was lost in the crash")

    var kept = Fake.with_flaw(ManualClock(), Flaw.NONE)
    _put(kept, "k", "v")
    assert_equal(kept.commit_stats().syncs, UInt64(1), "one sync")
    var kept_after = kept^.restart()
    assert_true(_is_live(kept_after, "k"), "the synced write survives")


def test_a_double_sync_flaw_pays_two_syncs_for_one_commit() raises:
    """With `DOUBLE_SYNC` a commit pays two syncs and twice the store time of
    one. Catches a flaw that pays one, or a sync that is not counted."""
    var clock = ManualClock()
    var store = Fake.with_flaw(clock.copy(), Flaw.DOUBLE_SYNC)
    _put(store, "k", "v")
    assert_equal(store.commit_stats().syncs, UInt64(2), "two syncs")
    assert_equal(store.commit_stats().txns, UInt64(1), "one transaction")
    assert_equal(clock.now_ns(), FAKE_SYNC_COST_NS * 2, "twice the sync time")


def test_a_counter_not_durable_flaw_reissues_a_value_after_a_restart() raises:
    """With `COUNTER_NOT_DURABLE` the counter starts again after a restart; a
    correct store continues it. Catches a sync that leaves counters out when
    it should not, and one that keeps them when it should not."""
    assert_equal(
        _first_counter_after_restart(Flaw.COUNTER_NOT_DURABLE),
        UInt64(1),
        "the value is issued again",
    )
    assert_equal(
        _first_counter_after_restart(Flaw.NONE),
        UInt64(2),
        "a correct store continues the counter",
    )


def test_a_counter_survives_abort_flaw_keeps_the_increment_of_an_aborted_transaction() raises:
    """With `COUNTER_SURVIVES_ABORT` a transaction that aborts on a
    precondition still bumped its counter; a correct store leaves it. Catches
    a flaw that bumps nothing, and a correct store that bumps on an abort."""
    assert_equal(
        _counter_after_abort(Flaw.COUNTER_SURVIVES_ABORT),
        UInt64(2),
        "the aborted increment was kept",
    )
    assert_equal(
        _counter_after_abort(Flaw.NONE), UInt64(1), "an abort bumps nothing"
    )


def test_a_partial_txn_flaw_leaves_the_operations_before_a_failed_one_written() raises:
    """With `PARTIAL_TXN` a transaction whose second operation fails answers
    that conflict and leaves its first put written; a correct store writes
    nothing. Catches preconditions judged before the first operation by the
    flaw, or one at a time by a correct store."""
    var flawed = Fake.with_flaw(ManualClock(), Flaw.PARTIAL_TXN)
    _put(flawed, "b", "old")
    var refused = flawed.txn(
        Txn().put("a", "1", Cond.any()).put("b", "2", Cond.absent())
    )
    assert_true(refused.is_err(), "b exists")
    assert_equal(refused.conflict().index, 1, "the second operation failed")
    assert_equal(refused.conflict().key, String("b"), "the key that failed")
    assert_true(_is_live(flawed, "a"), "the first put stayed written")

    var correct = Fake.with_flaw(ManualClock(), Flaw.NONE)
    _put(correct, "b", "old")
    var same = correct.txn(
        Txn().put("a", "1", Cond.any()).put("b", "2", Cond.absent())
    )
    assert_true(same.is_err(), "b exists")
    assert_false(_is_live(correct, "a"), "a correct store writes nothing")


def test_a_non_linearizable_flaw_gate_ends_when_its_slices_run_out() raises:
    """With `NON_LINEARIZABLE_CAS` a compare-and-set on the race key waits at
    the gate for its racers, and when too few come the wait ends after the
    slices it was given: the put on the current version commits, and a put on
    a stale version is refused with its conflict. Catches a gate that never
    ends, a flaw that skips the check, and one that writes a refused put."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NON_LINEARIZABLE_CAS)
    store.wait_for(2, 3)
    _put(store, String(RACE_KEY), "seed")
    var seed = store.get(String(RACE_KEY)).value().version
    var won = store.txn(Txn().put(String(RACE_KEY), "one", Cond.version(seed)))
    assert_true(won.is_ok(), "a put on the current version commits")
    var lost = store.txn(Txn().put(String(RACE_KEY), "two", Cond.version(seed)))
    assert_true(lost.is_err(), "the version moved")
    assert_equal(lost.conflict().index, 0, "the failed operation")
    assert_equal(lost.conflict().key, String(RACE_KEY), "the failed key")


def test_a_pending_feed_flaw_serves_rows_past_a_revision_that_can_still_commit() raises:
    """With `FEED_PAST_PENDING` the feed returns a row committed after a
    revision a prepared transaction holds, and its cursor passes it; a correct
    store holds that row back. Catches a flaw that holds it back, and a
    correct store that serves it."""
    var correct = Fake.with_flaw(ManualClock(), Flaw.NONE)
    var flawed = Fake.with_flaw(ManualClock(), Flaw.FEED_PAST_PENDING)
    _put(correct, "x", "1")
    _put(flawed, "x", "1")
    var held_back = correct.prepare(Txn().put("a", "1", Cond.any()))
    var held_flawed = flawed.prepare(Txn().put("a", "1", Cond.any()))
    _put(correct, "y", "1")
    _put(flawed, "y", "1")
    assert_equal(_feed_keys(correct, Revision.ZERO), String("x"), "held back")
    assert_true(
        correct.changes(Revision.ZERO, 10).cursor == Revision(1),
        "the cursor stops below the held revision",
    )
    assert_equal(_feed_keys(flawed, Revision.ZERO), String("x,y"), "served")
    assert_true(
        flawed.changes(Revision.ZERO, 10).cursor == Revision(3),
        "the cursor passes the held revision",
    )
    assert_true(correct.finish(held_back^).is_ok(), "the prepared put commits")
    assert_true(flawed.finish(held_flawed^).is_ok(), "the prepared put commits")
    assert_equal(_feed_keys(correct, Revision.ZERO), String("x,a,y"), "in order")


def test_the_feed_waits_for_the_oldest_of_two_prepared_transactions() raises:
    """With two prepared transactions the feed stops below the first of them
    even after the second has committed, and serves both once the first has.
    Catches a feed horizon that follows the last prepared revision, or one
    that forgets a transaction when another finishes."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    _put(store, "x", "1")
    var first = store.prepare(Txn().put("a", "1", Cond.any()))
    var second = store.prepare(Txn().put("b", "1", Cond.any()))
    assert_true(store.finish(second^).is_ok(), "the second commits first")
    assert_equal(_feed_keys(store, Revision.ZERO), String("x"), "held back")
    assert_true(store.finish(first^).is_ok(), "the first commits")
    assert_equal(_feed_keys(store, Revision.ZERO), String("x,a,b"), "released")


def test_a_trim_keeps_no_floor_flaw_serves_a_cursor_below_the_floor() raises:
    """With `TRIM_KEEPS_NO_FLOOR` a read below the trim floor returns the rows
    that remain; a correct store refuses it as a stale cursor. Catches a flaw
    that refuses, and a correct store that serves a trimmed history."""
    var flawed = Fake.with_flaw(ManualClock(), Flaw.TRIM_KEEPS_NO_FLOOR)
    var correct = Fake.with_flaw(ManualClock(), Flaw.NONE)
    for key in [String("a"), String("b"), String("c")]:
        _put(flawed, key, "1")
        _put(correct, key, "1")
    assert_equal(flawed.trim_feed(Revision(2)), UInt64(2), "two rows trimmed")
    assert_equal(correct.trim_feed(Revision(2)), UInt64(2), "two rows trimmed")
    assert_equal(_feed_keys(flawed, Revision.ZERO), String("c"), "served")
    assert_true(
        _is_stale(correct, Revision.ZERO, Revision(2)), "refused as stale"
    )


def test_a_trim_past_cursor_flaw_deletes_the_row_after_its_bound() raises:
    """With `TRIM_PAST_CURSOR` a trim through revision 1 reports one row and
    also deletes revision 2, so a reader after revision 1 sees only the third;
    a correct store leaves the second. Catches a trim that goes one row too
    far, and a flaw that counts the extra row."""
    var flawed = Fake.with_flaw(ManualClock(), Flaw.TRIM_PAST_CURSOR)
    var correct = Fake.with_flaw(ManualClock(), Flaw.NONE)
    for key in [String("a"), String("b"), String("c")]:
        _put(flawed, key, "1")
        _put(correct, key, "1")
    assert_equal(flawed.trim_feed(Revision(1)), UInt64(1), "one row counted")
    assert_equal(correct.trim_feed(Revision(1)), UInt64(1), "one row counted")
    assert_equal(_feed_keys(flawed, Revision(1)), String("c"), "b went too")
    assert_equal(_feed_keys(correct, Revision(1)), String("b,c"), "b is kept")


def test_a_trim_miscounts_flaw_reports_one_row_more_than_it_deleted() raises:
    """With `TRIM_MISCOUNTS` a trim of two rows answers three; a correct store
    answers two. Catches a count that is not the rows removed."""
    var flawed = Fake.with_flaw(ManualClock(), Flaw.TRIM_MISCOUNTS)
    var correct = Fake.with_flaw(ManualClock(), Flaw.NONE)
    for key in [String("a"), String("b"), String("c")]:
        _put(flawed, key, "1")
        _put(correct, key, "1")
    assert_equal(flawed.trim_feed(Revision(2)), UInt64(3), "one more")
    assert_equal(correct.trim_feed(Revision(2)), UInt64(2), "the rows removed")
    assert_equal(_feed_keys(flawed, Revision(2)), String("c"), "two went")


def test_reaping_removes_an_expired_key_and_writes_one_expire_row() raises:
    """A key whose time to live has passed is removed by `reap_expired`, which
    answers how many and leaves one `Expire` row in the feed, after the rows
    of the commit; a second reap finds nothing. Catches a reap that leaves the
    key, that writes no row or two, or that counts a live key."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    var both = store.txn(
        Txn().put_ttl("t", "v", UInt64(1_000_000), Cond.any()).put(
            "p", "v", Cond.any()
        )
    )
    assert_true(both.is_ok(), "the commit holds a put with a time to live")
    assert_equal(store.reap_expired(), 1, "the expired key was reaped")
    assert_false(_is_live(store, "t"), "it is gone")
    assert_true(_is_live(store, "p"), "the key without expiry stays")
    var rows = store.changes(Revision.ZERO, 10).rows.copy()
    assert_equal(len(rows), 3, "two puts and one expire")
    assert_true(rows[2].event.is_expire(), "the last row is an expire")
    assert_equal(rows[2].key, String("t"), "of the key reaped")
    assert_true(rows[2].revision == Revision(3), "at the next revision")
    assert_equal(store.reap_expired(), 0, "a second reap finds nothing")


def test_a_prefix_scan_flaw_reads_past_the_prefix_only_when_it_ends_in_the_last_character() raises:
    """With `PREFIX_SCAN_OPEN_PAST_MAX` a prefix scan of a prefix that ends in
    U+10FFFF also returns the keys past it; a shorter prefix, a long prefix
    that ends otherwise and a correct store return only the keys that start
    with it. Catches an open scan for every prefix, and one that never opens,
    and a prefix compared with a key shorter than it."""
    var top = "p/" + chr(0x10FFFF)
    var flawed = Fake.with_flaw(ManualClock(), Flaw.PREFIX_SCAN_OPEN_PAST_MAX)
    var correct = Fake.with_flaw(ManualClock(), Flaw.NONE)
    for key in [String(top + "x"), String("q"), String("abcde"), String("ab1"), String("b")]:
        _put(flawed, key, "1")
        _put(correct, key, "1")
    assert_equal(_prefix_keys(flawed, top), top + "x,q", "open past the last")
    assert_equal(_prefix_keys(correct, top), top + "x", "a correct store stops")
    assert_equal(_prefix_keys(flawed, "p/"), top + "x", "a short prefix")
    assert_equal(_prefix_keys(flawed, "abcd"), String("abcde"), "a long one")
    assert_equal(_prefix_keys(correct, "ab"), String("ab1,abcde"), "key shorter")
    assert_equal(_prefix_keys(flawed, "zzzz"), String(""), "nothing past it")


def main() raises:
    test_every_flaw_is_written_under_the_name_of_its_rust_variant()
    test_a_caller_clock_flaw_reads_expiry_at_the_time_the_store_opened()
    test_an_inclusive_expiry_flaw_keeps_a_key_live_at_the_reading_of_its_expiry()
    test_an_ack_before_sync_flaw_acknowledges_a_write_a_crash_loses()
    test_a_double_sync_flaw_pays_two_syncs_for_one_commit()
    test_a_counter_not_durable_flaw_reissues_a_value_after_a_restart()
    test_a_counter_survives_abort_flaw_keeps_the_increment_of_an_aborted_transaction()
    test_a_partial_txn_flaw_leaves_the_operations_before_a_failed_one_written()
    test_a_non_linearizable_flaw_gate_ends_when_its_slices_run_out()
    test_a_pending_feed_flaw_serves_rows_past_a_revision_that_can_still_commit()
    test_the_feed_waits_for_the_oldest_of_two_prepared_transactions()
    test_a_trim_keeps_no_floor_flaw_serves_a_cursor_below_the_floor()
    test_a_trim_past_cursor_flaw_deletes_the_row_after_its_bound()
    test_a_trim_miscounts_flaw_reports_one_row_more_than_it_deleted()
    test_reaping_removes_an_expired_key_and_writes_one_expire_row()
    test_a_prefix_scan_flaw_reads_past_the_prefix_only_when_it_ends_in_the_last_character()
    print("test_fake_flaws: PASS")
