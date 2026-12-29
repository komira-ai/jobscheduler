# =============================================================================
# test_history_store.mojo: the ended-allocation rows over a state store: written
# once, read in time order, skipped when unreadable, pruned, and the failures of
# the store.
#
# The port of the store tests of crates/js-usage/src/history/tests.rs:
# a_row_is_written_once_under_its_end_and_id,
# the_writes_of_a_row_are_its_index_entry_and_the_row_under_its_key,
# a_failed_write_writes_nothing_and_says_so,
# rows_read_back_in_time_order_within_inclusive_bounds_and_the_limit,
# a_row_this_build_does_not_read_is_skipped_not_fatal,
# history_older_than_the_retention_is_pruned_and_newer_kept,
# the_empty_log_takes_a_row_and_keeps_nothing,
# an_allocation_is_recorded_once_whatever_end_a_later_write_gives_it,
# a_row_under_a_key_its_end_and_id_do_not_give_is_skipped,
# an_unreadable_page_is_read_past_to_the_rows_after_it,
# rows_at_the_ends_of_time_are_read_and_pruned,
# a_scan_that_fails_on_any_page_fails_the_read,
# a_prune_that_fails_part_way_keeps_what_it_deleted_and_finishes_on_a_retry and
# a_row_rewritten_between_the_scan_and_its_delete_is_kept; and of
# crates/js-usage/src/history/prune_page_tests.rs:
# a_page_of_the_prune_deletes_the_oldest_rows_up_to_its_limit.
#
# Catches: a row written twice stored twice or replaced; rows read out of time
# order, a bound left out or let in, a read that stops at the first page; a row of
# a later version failing the whole read; an hour boundary off by one in the
# prune, a prune that stops at its first page; a failed scan or write read as
# success; a row rewritten between the scan and its delete deleted anyway; a page
# of the prune that deletes past its limit or leaves an index entry behind.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_state import Cond, Fake, Store, Txn
from js_usage import (
    AllocationId,
    ENDED_ID_PREFIX,
    ENDED_PREFIX,
    EndedHistory,
    EndedRow,
    NoLog,
    Pruned,
    Used,
    UsageError,
    ended_id_key,
    ended_key,
    ended_writes,
)
from js_usage.history_kit import (
    all_rows,
    alloc,
    bare,
    ends,
    ends_of,
    many,
    put_all,
    put_raw,
    row,
    text_bytes,
    u8,
)
from js_usage.history_row import encode
from js_usage.testkit import (
    Wrapped,
    fresh_fake,
    fresh_sqlite,
    keys_under,
)

comptime DAY: UInt64 = 86_400_000


def _ids(rowset: List[EndedRow]) -> List[String]:
    var out = List[String]()
    for i in range(len(rowset)):
        out.append(String(rowset[i].id))
    return out^


def _wrapped() -> ArcPointer[Wrapped[Fake]]:
    return ArcPointer[Wrapped[Fake]](Wrapped[Fake](fresh_fake()))


def _put_fails[S: Store](history: EndedHistory[S], r: EndedRow) -> Bool:
    try:
        _ = history.put(r)
    except e:
        return e.is_store()
    return False


def _range_fails[S: Store](history: EndedHistory[S], limit: Int) -> Bool:
    try:
        _ = history.range(0, UInt64.MAX, limit)
    except e:
        return e.is_store()
    return False


def _prune_fails[S: Store](history: EndedHistory[S], now: UInt64, window: UInt64) -> Bool:
    try:
        _ = history.prune(now, window)
    except e:
        return e.is_store()
    return False


def _a_row_is_written_once_under_its_end_and_id[S: Store](store: ArcPointer[S]) raises:
    var history = EndedHistory(store)
    var first = row(20_000)
    assert_true(history.put(first))
    var again = row(20_000)
    again.used = Optional[Used]()
    assert_false(history.put(again))
    var keys = keys_under(store, ENDED_PREFIX)
    assert_equal(len(keys), 1)
    assert_equal(keys[0], "usage/ended/00000000000000020000/7-123")
    var rows = all_rows(store).rows.copy()
    assert_equal(len(rows), 1)
    assert_true(rows[0] == first)


def test_a_row_is_written_once_under_its_end_and_id() raises:  # (ported)
    _a_row_is_written_once_under_its_end_and_id(fresh_fake())
    _a_row_is_written_once_under_its_end_and_id(fresh_sqlite())


def test_the_writes_of_a_row_are_its_index_entry_and_the_row_under_its_key() raises:  # (ported)
    var first = row(20_000)
    var writes = ended_writes(first)
    var key = "usage/ended/00000000000000020000/7-123"
    assert_equal(len(writes), 2)
    assert_equal(writes[0].key, "usage/ended-id/7-123")
    assert_true(writes[0].value == text_bytes(key))
    assert_equal(writes[1].key, key)
    assert_true(writes[1].value == encode(first))
    var store = fresh_fake()
    var txn = Txn()
    txn = txn^.put(writes[0].key.copy(), writes[0].value.copy(), Cond.any())
    txn = txn^.put(writes[1].key.copy(), writes[1].value.copy(), Cond.any())
    assert_true(store[].txn(txn^).is_ok())
    var rows = all_rows(store).rows.copy()
    assert_equal(len(rows), 1)
    assert_true(rows[0] == first)


def test_a_failed_write_writes_nothing_and_says_so() raises:  # (ported)
    var store = _wrapped()
    store[].set_fail_batch(True)
    var history = EndedHistory(store)
    assert_true(_put_fails(history, row(5)))
    assert_equal(len(keys_under(store, ENDED_PREFIX)), 0)


def _rows_read_back_in_time_order[S: Store](store: ArcPointer[S]) raises:
    var rows = List[EndedRow]()
    rows.append(bare(1_010, "b"))
    for i in range(299, -1, -1):
        rows.append(bare(UInt64(1_000 + i * 10), "a"))
    put_all(store, rows)
    var history = EndedHistory(store)
    var rowset = history.range(1_010, 3_990, 1_000)
    assert_equal(rowset.skipped, UInt64(0))
    assert_equal(len(rowset.rows), 300)
    var got = ends(rowset)
    assert_equal(got[0], UInt64(1_010))
    assert_equal(got[1], UInt64(1_010))
    assert_equal(got[2], UInt64(1_020))
    assert_equal(rowset.rows[0].id.as_str(), "a")
    assert_equal(rowset.rows[1].id.as_str(), "b")
    assert_equal(got[len(got) - 1], UInt64(3_990))
    for i in range(1, len(got)):
        assert_true(got[i - 1] <= got[i])
    var few = ends(history.range(0, UInt64.MAX, 3))
    assert_equal(len(few), 3)
    assert_equal(few[0], UInt64(1_000))
    assert_equal(few[1], UInt64(1_010))
    assert_equal(few[2], UInt64(1_010))
    assert_equal(len(history.range(1_011, 1_019, 1_000).rows), 0)
    assert_equal(len(history.range(2_000, 1_000, 1_000).rows), 0)
    assert_equal(len(all_rows(store).rows), 301)


def test_rows_read_back_in_time_order_within_inclusive_bounds_and_the_limit() raises:  # (ported)
    _rows_read_back_in_time_order(fresh_fake())
    _rows_read_back_in_time_order(fresh_sqlite())


def _a_row_this_build_does_not_read_is_skipped[S: Store](store: ArcPointer[S]) raises:
    var two = List[EndedRow]()
    two.append(row(10))
    two.append(row(30))
    put_all(store, two)
    var newer = encode(row(20))
    newer[0] = 2
    var id = alloc("9-9")
    var txn = Txn()
    txn = txn^.put(ended_key(20, id), newer^, Cond.absent())
    txn = txn^.put(ended_key(25, id), u8(1), Cond.absent())
    assert_true(store[].txn(txn^).is_ok())
    var rowset = all_rows(store)
    var got = ends(rowset)
    assert_equal(len(got), 2)
    assert_equal(got[0], UInt64(10))
    assert_equal(got[1], UInt64(30))
    assert_equal(rowset.skipped, UInt64(2))


def test_a_row_this_build_does_not_read_is_skipped_not_fatal() raises:  # (ported)
    _a_row_this_build_does_not_read_is_skipped(fresh_fake())
    _a_row_this_build_does_not_read_is_skipped(fresh_sqlite())


def _history_older_than_the_retention_is_pruned[S: Store](store: ArcPointer[S]) raises:
    var now = 100 * DAY
    var window = 90 * DAY
    var history = EndedHistory(store)
    var rows = List[EndedRow]()
    for i in range(300):
        rows.append(bare(UInt64(i), "old"))
    rows.append(bare(now - window - 1, "edge-1"))
    rows.append(bare(now - window, "edge"))
    rows.append(bare(now - 1, "recent"))
    put_all(store, rows)
    assert_equal(history.prune(now, window), UInt64(301))
    var kept = _ids(all_rows(store).rows)
    assert_equal(len(kept), 2)
    assert_equal(kept[0], "edge")
    assert_equal(kept[1], "recent")
    assert_equal(history.prune(now, window), UInt64(0))
    assert_equal(history.prune(now + 1, window), UInt64(1))
    # A window longer than the clock has run keeps everything.
    assert_equal(history.prune(now, UInt64.MAX), UInt64(0))
    assert_equal(len(all_rows(store).rows), 1)


def test_history_older_than_the_retention_is_pruned_and_newer_kept() raises:  # (ported)
    _history_older_than_the_retention_is_pruned(fresh_fake())
    _history_older_than_the_retention_is_pruned(fresh_sqlite())


def test_the_empty_log_takes_a_row_and_keeps_nothing() raises:  # (ported)
    var log = NoLog()
    log.ended(row(1))


def _an_allocation_is_recorded_once_whatever_end[S: Store](store: ArcPointer[S]) raises:
    var history = EndedHistory(store)
    var first = row(20_000)
    assert_true(history.put(first))
    assert_false(history.put(row(30_000)))
    var rows = all_rows(store).rows.copy()
    assert_equal(len(rows), 1)
    assert_true(rows[0] == first)
    var index = store[].get(ended_id_key(first.id)).value().copy()
    assert_true(index.value == text_bytes(ended_key(20_000, first.id)))
    assert_equal(history.prune(20_001, 0), UInt64(1))
    assert_equal(len(keys_under(store, ENDED_PREFIX)), 0)
    assert_equal(len(keys_under(store, ENDED_ID_PREFIX)), 0)


def test_an_allocation_is_recorded_once_whatever_end_a_later_write_gives_it() raises:  # (ported)
    _an_allocation_is_recorded_once_whatever_end(fresh_fake())
    _an_allocation_is_recorded_once_whatever_end(fresh_sqlite())


def _a_row_under_a_key_its_end_and_id_do_not_give[S: Store](store: ArcPointer[S]) raises:
    put_raw(store, ENDED_PREFIX + "00000000000000000020/7-123", encode(row(10)))
    put_raw(store, ended_key(10, alloc("9-9")), encode(row(10)))
    var rowset = all_rows(store)
    assert_equal(len(rowset.rows), 0)
    assert_equal(rowset.skipped, UInt64(2))
    var early = EndedHistory(store).range(0, 15, 1)
    assert_equal(len(early.rows), 0)
    assert_equal(early.skipped, UInt64(1))


def test_a_row_under_a_key_its_end_and_id_do_not_give_is_skipped() raises:  # (ported)
    _a_row_under_a_key_its_end_and_id_do_not_give(fresh_fake())
    _a_row_under_a_key_its_end_and_id_do_not_give(fresh_sqlite())


def _an_unreadable_page_is_read_past[S: Store](store: ArcPointer[S]) raises:
    var id = alloc("x")
    for end in range(1, 301):
        put_raw(store, ended_key(UInt64(end), id), u8(9))
    var one = List[EndedRow]()
    one.append(row(1_000))
    put_all(store, one)
    var history = EndedHistory(store)
    var first = history.range(0, UInt64.MAX, 1)
    var got = ends(first)
    assert_equal(len(got), 1)
    assert_equal(got[0], UInt64(1_000))
    assert_equal(first.skipped, UInt64(300))
    var none = history.range(0, 500, 1)
    assert_equal(len(none.rows), 0)
    assert_equal(none.skipped, UInt64(300))


def test_an_unreadable_page_is_read_past_to_the_rows_after_it() raises:  # (ported)
    _an_unreadable_page_is_read_past(fresh_fake())
    _an_unreadable_page_is_read_past(fresh_sqlite())


def _rows_at_the_ends_of_time[S: Store](store: ArcPointer[S]) raises:
    var two = List[EndedRow]()
    two.append(bare(0, "first"))
    two.append(bare(UInt64.MAX, "last"))
    put_all(store, two)
    var history = EndedHistory(store)
    var zero = ends(history.range(0, 0, 10))
    assert_equal(len(zero), 1)
    assert_equal(zero[0], UInt64(0))
    var top = ends(history.range(UInt64.MAX, UInt64.MAX, 10))
    assert_equal(len(top), 1)
    assert_equal(top[0], UInt64.MAX)
    var both = ends(all_rows(store))
    assert_equal(len(both), 2)
    assert_equal(both[0], UInt64(0))
    assert_equal(both[1], UInt64.MAX)
    assert_equal(history.prune(UInt64.MAX, 0), UInt64(1))
    var left = ends(all_rows(store))
    assert_equal(len(left), 1)
    assert_equal(left[0], UInt64.MAX)


def test_rows_at_the_ends_of_time_are_read_and_pruned() raises:  # (ported)
    _rows_at_the_ends_of_time(fresh_fake())
    _rows_at_the_ends_of_time(fresh_sqlite())


def test_a_scan_that_fails_on_any_page_fails_the_read() raises:  # (ported)
    var store = _wrapped()
    put_all(store, many(300))
    var history = EndedHistory(store)
    for page in range(1, 3):
        store[].fail_scan_nth(page)
        assert_true(_range_fails(history, 1_000), msg="page " + String(page))
    assert_equal(len(history.range(0, UInt64.MAX, 1_000).rows), 300)


def test_a_prune_that_fails_part_way_keeps_what_it_deleted_and_finishes_on_a_retry() raises:  # (ported)
    var store = _wrapped()
    put_all(store, many(300))
    var history = EndedHistory(store)
    store[].fail_batch_nth(2)
    assert_true(_prune_fails(history, 10_000, 0))
    assert_equal(len(all_rows(store).rows), 44)
    store[].fail_scan_nth(1)
    assert_true(_prune_fails(history, 10_000, 0))
    assert_equal(history.prune(10_000, 0), UInt64(44))
    assert_equal(len(all_rows(store).rows), 0)


def test_a_row_rewritten_between_the_scan_and_its_delete_is_kept() raises:  # (ported)
    var store = _wrapped()
    var history = EndedHistory(store)
    var rows = many(3)
    for i in range(len(rows)):
        assert_true(history.put(rows[i]))
    var key = ended_key(2, rows[1].id)
    store[].write_after_scan(key, encode(rows[1]))
    assert_equal(history.prune(10_000, 0), UInt64(2))
    var left = ends(all_rows(store))
    assert_equal(len(left), 1)
    assert_equal(left[0], UInt64(2))
    var index = store[].get(ended_id_key(rows[1].id))
    assert_true(Bool(index) and index.value().value == text_bytes(key))


def _a_page_of_the_prune[S: Store](store: ArcPointer[S]) raises:
    var now = 100 * DAY
    var window = 90 * DAY
    var history = EndedHistory(store)
    for n in range(5):
        assert_true(history.put(bare(UInt64(n), "old-" + String(n))))
    var two = List[EndedRow]()
    two.append(bare(now - window, "edge"))
    two.append(bare(now - 1, "recent"))
    put_all(store, two)
    var first = history.prune_page(now, window, 2)
    assert_true(first == Pruned(deleted=2, more=True))
    var got = ends(all_rows(store))
    var want = List[UInt64]()
    want.append(2)
    want.append(3)
    want.append(4)
    want.append(now - window)
    want.append(now - 1)
    assert_true(got == want)
    var index = keys_under(store, ENDED_ID_PREFIX)
    assert_equal(len(index), 3)
    assert_equal(index[0], "usage/ended-id/old-2")
    assert_equal(index[1], "usage/ended-id/old-3")
    assert_equal(index[2], "usage/ended-id/old-4")
    assert_true(history.prune_page(now, window, 2) == Pruned(deleted=2, more=True))
    assert_true(history.prune_page(now, window, 2) == Pruned(deleted=1, more=False))
    # Nothing past the window is left.
    assert_true(history.prune_page(now, window, 2) == Pruned(deleted=0, more=False))
    var rest = ends(all_rows(store))
    assert_equal(len(rest), 2)
    assert_equal(rest[0], now - window)
    assert_equal(rest[1], now - 1)
    assert_equal(len(keys_under(store, ENDED_ID_PREFIX)), 0)


def test_a_page_of_the_prune_deletes_the_oldest_rows_up_to_its_limit() raises:  # (ported)
    _a_page_of_the_prune(fresh_fake())
    _a_page_of_the_prune(fresh_sqlite())


def test_a_prune_page_of_nothing_and_a_failed_prune_page() raises:
    """A limit below 1 reads as 1; a store that fails the scan fails the page, and
    one that fails the batch deletes nothing of it."""
    var store = _wrapped()
    var history = EndedHistory(store)
    put_all(store, many(3))
    assert_true(history.prune_page(10_000, 0, 0) == Pruned(deleted=1, more=True))
    store[].fail_scan_nth(1)
    var scan_failed = False
    try:
        _ = history.prune_page(10_000, 0, 5)
    except e:
        scan_failed = e.is_store()
    assert_true(scan_failed)
    store[].fail_batch_nth(1)
    var batch_failed = False
    try:
        _ = history.prune_page(10_000, 0, 5)
    except e:
        batch_failed = e.is_store()
    assert_true(batch_failed)
    assert_equal(len(all_rows(store).rows), 2)


def main() raises:
    test_a_row_is_written_once_under_its_end_and_id()
    test_the_writes_of_a_row_are_its_index_entry_and_the_row_under_its_key()
    test_a_failed_write_writes_nothing_and_says_so()
    test_rows_read_back_in_time_order_within_inclusive_bounds_and_the_limit()
    test_a_row_this_build_does_not_read_is_skipped_not_fatal()
    test_history_older_than_the_retention_is_pruned_and_newer_kept()
    test_the_empty_log_takes_a_row_and_keeps_nothing()
    test_an_allocation_is_recorded_once_whatever_end_a_later_write_gives_it()
    test_a_row_under_a_key_its_end_and_id_do_not_give_is_skipped()
    test_an_unreadable_page_is_read_past_to_the_rows_after_it()
    test_rows_at_the_ends_of_time_are_read_and_pruned()
    test_a_scan_that_fails_on_any_page_fails_the_read()
    test_a_prune_that_fails_part_way_keeps_what_it_deleted_and_finishes_on_a_retry()
    test_a_row_rewritten_between_the_scan_and_its_delete_is_kept()
    test_a_page_of_the_prune_deletes_the_oldest_rows_up_to_its_limit()
    test_a_prune_page_of_nothing_and_a_failed_prune_page()
    print("test_history_store: PASS")
