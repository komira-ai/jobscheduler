# =============================================================================
# tail_cases.mojo: the first eight tail counter scenarios, written once over a
# store factory and run by the tests on the in-memory fake and on SQLite and by
# the Postgres test on Postgres.
#
# The port of the first eight scenario functions of
# crates/js-usage/tests/tail_cases/mod.rs (the rest are in
# `js_usage.tail_cases_more`, the helpers in `js_usage.tail_kit`, the store that
# fails and interferes in `js_usage.testkit.Wrapped`). Test support, part of the
# package for the reason `js_usage.testkit` is.
#
# Every scenario names the defect it would catch. Nothing sleeps and no scenario
# reads a clock.
#
# Differences from the Rust code: a scenario takes the `StoreFactory` where Rust
# takes a closure (`open`), and a failed expectation raises an `Error`.
# =============================================================================

from .testkit import StoreFactory, put

from .tail import (
    TAIL_BUCKETS,
    TAIL_WRITE_TRIES,
    TailDelta,
    TailFlush,
    TailRowError,
    TailSinkCounters,
    TailSinkError,
    TailTotals,
)
from .tail_kit import (
    EDGES_KEY,
    add_and_flush,
    bytes_of,
    counter_row,
    edges,
    edges_row,
    every,
    expect,
    flush_err,
    keys_of,
    load_err,
    other_edges,
    rows,
    same_rows,
    sink,
    totals,
    value_of,
)


def every_counter_is_stored_in_its_own_row_and_read_back[
    F: StoreFactory
](f: F) raises:
    """Asserts that every counter is written and read back, each in its own row
    named by its field, with the edges beside them, and that a new sink over the
    same store (a restart) reads what an earlier one wrote. Catches: a counter
    that is never written, a swapped field, a sum read back unsigned, and a sink
    that writes no edges."""
    var store = f.open()
    var first = sink(store)
    expect(first.load() == TailTotals(), "a fresh store loads as zero")
    add_and_flush(first, every())
    var held = rows(store)
    var expected = List[String]()
    expected.append("usage/tail/backfilled")
    expected.append("usage/tail/ended_estimated")
    expected.append("usage/tail/ended_unestimated")
    for b in range(TAIL_BUCKETS):
        expected.append("usage/tail/error_bucket_" + String(b))
    expected.append(EDGES_KEY)
    expected.append("usage/tail/error_sum_ms")
    expected.append("usage/tail/started_on_marked")
    expect(keys_of(held) == expected, "the rows are not one per counter")
    var stored_edges = value_of(held, EDGES_KEY)
    expect(Bool(stored_edges), "no edges row")
    expect(stored_edges.value() == edges_row(edges()), "the edges row bytes")
    var sum = value_of(held, "usage/tail/error_sum_ms")
    expect(Bool(sum), "no sum row")
    var minus = Int64(-40_000).cast[DType.uint64]()
    expect(sum.value() == counter_row(1, minus), "the sum row bytes")
    var restarted = sink(store)
    var reloaded = restarted.load()
    expect(reloaded == totals(every()), "a restarted sink reads what was written")
    expect(restarted.counters() == TailSinkCounters.zero(), "nothing was skipped")


def tail_counter_deltas_from_two_writers_both_land[F: StoreFactory](f: F) raises:
    """Asserts that two sinks over one store each add their own deltas and the
    stored total is the sum of all of them, interleaved. Catches: a write that
    sets a value read at open (or at the sink's last write) instead of adding to
    the row as it is, which would drop the other writer's counts."""
    var store = f.open()
    var a = sink(store)
    var b = sink(store)
    var one = TailDelta()
    one.started_on_marked = 1
    one.error_sum_ms = 10
    var two = TailDelta()
    two.started_on_marked = 2
    two.backfilled = 1
    two.error_sum_ms = -25
    expect(a.load() == TailTotals(), "a loads zero")
    expect(b.load() == TailTotals(), "b loads zero")
    add_and_flush(a, one)
    add_and_flush(b, two)
    add_and_flush(a, two)
    add_and_flush(b, one)
    var expected = TailTotals()
    expected.started_on_marked = 6
    expected.backfilled = 2
    expected.error_sum_ms = -30
    expect(sink(store).load() == expected, "both writers' counts landed")


def a_conflicting_write_is_retried_not_lost[F: StoreFactory](f: F) raises:
    """Asserts that when another writer changes a row between this one's read and
    its conditional write, the write is read again and tried again, and lands
    once: the other writer's 10 and this one's 1 make 11. Catches: an
    unconditional write (10 lost: 1), a conflict given up on (the delta lost: 10),
    and a delta applied twice (12)."""
    var store = f.open()
    put(store, EDGES_KEY, edges_row(edges()))
    var setup = store[].txn_count()
    var s = sink(store)
    store[].queue_after_scan_prefix("usage/tail/started_on_marked", counter_row(1, 10))
    var one = TailDelta()
    one.started_on_marked = 1
    add_and_flush(s, one)
    expect(store[].txn_count() - setup == 2, "the write took two transactions")
    var loaded = sink(store).load()
    expect(loaded.started_on_marked == 11, "the other writer's 10 and this one's 1")
    expect(s.pending() == TailDelta(), "nothing is left waiting")


def a_write_beaten_on_every_try_waits_for_the_next_flush[
    F: StoreFactory
](f: F) raises:
    """Asserts that a write another writer beats on every try gives up with a
    conflict after `TAIL_WRITE_TRIES` tries, keeps its delta for the next flush
    and counts the failure, and that the next flush lands it once. Catches: a
    retry loop with no end, and a delta dropped (or doubled) after a write that
    gave up."""
    var store = f.open()
    put(store, EDGES_KEY, edges_row(edges()))
    var s = sink(store)
    for n in range(TAIL_WRITE_TRIES):
        store[].queue_after_scan_prefix(
            "usage/tail/backfilled", counter_row(1, UInt64(n) + 1)
        )
    var one = TailDelta()
    one.backfilled = 1
    s.add(one)
    expect(
        flush_err(s) == TailSinkError.conflict(TAIL_WRITE_TRIES),
        "the write gave up with a conflict",
    )
    expect(s.pending() == one, "the delta waits for the next flush")
    expect(s.counters().writes_failed == 1, "the failure is counted")
    expect(s.flush() == TailFlush.Written, "the next flush lands it")
    var loaded = sink(store).load()
    expect(
        loaded.backfilled == UInt64(TAIL_WRITE_TRIES) + 1,
        "the last writer's count and this one's 1",
    )


def tail_counters_with_other_bucket_edges_are_refused_and_not_misread[
    F: StoreFactory
](f: F) raises:
    """Asserts that a stored set bucketed by other edges is refused with the
    typed error and zero counters, that a write beside it is refused and dropped,
    and that the stored rows are byte for byte as they were. Catches: buckets of
    other ranges read as this build's (a wrong histogram), and a sink that adds to
    them or rewrites the edges."""
    var store = f.open()
    var other = other_edges()
    put(store, EDGES_KEY, edges_row(other))
    put(store, "usage/tail/error_bucket_0", counter_row(1, 9))
    var before = rows(store)
    var s = sink(store)
    var refused = TailSinkError.other_edges(other, edges())
    expect(load_err(s) == refused, "the load is refused")
    s.add(every())
    expect(flush_err(s) == refused, "the write is refused")
    expect(s.pending() == TailDelta(), "the refused counts are dropped")
    expect(s.counters().writes_failed == 1, "the refusal is counted")
    expect(same_rows(rows(store), before), "the stored rows are as they were")


def an_edges_row_that_does_not_read_refuses_the_set[F: StoreFactory](f: F) raises:
    """Asserts that an edges row that does not read (empty, cut short before its
    count, a length that does not match its count, a newer version) refuses the
    set the same way: a typed error naming the row, and nothing written. Catches:
    a broken edges row taken as matching edges, and one overwritten by a write."""
    var bytes = List[List[UInt8]]()
    var reasons = List[TailRowError]()
    bytes.append(List[UInt8]())
    reasons.append(TailRowError.empty())
    bytes.append(bytes_of(1))
    reasons.append(TailRowError.bad_length(1))
    bytes.append(bytes_of(1, 7, 0))
    reasons.append(TailRowError.bad_length(3))
    bytes.append(bytes_of(2, 0))
    reasons.append(TailRowError.version(2))
    for i in range(len(bytes)):
        var store = f.open()
        put(store, EDGES_KEY, bytes[i])
        var s = sink(store)
        var unreadable = TailSinkError.unreadable(EDGES_KEY, reasons[i])
        expect(load_err(s) == unreadable, "the load names the unreadable row")
        s.add(every())
        expect(flush_err(s) == unreadable, "the write names the unreadable row")
        var held = rows(store)
        expect(len(held) == 1, "only the edges row is stored")
        expect(held[0].key == EDGES_KEY, "the edges row stays")
        expect(held[0].row.value == bytes[i], "the edges row is as it was")


def counter_rows_with_no_edges_row_are_refused_and_left[F: StoreFactory](f: F) raises:
    """Asserts that counter rows stored with no edges row are refused with the
    typed error and zero counters, that a write beside them is refused and
    dropped, and that the rows are as they were; a row of a field this build does
    not know is not a counter row, so beside it alone the set is empty and is
    written. Catches: buckets whose ranges are unknown read as this build's, or
    labelled with this build's edges by a later write."""
    var store = f.open()
    put(store, "usage/tail/error_bucket_0", counter_row(1, 9))
    var before = rows(store)
    var s = sink(store)
    expect(load_err(s) == TailSinkError.no_edges(), "the load is refused")
    s.add(every())
    expect(flush_err(s) == TailSinkError.no_edges(), "the write is refused")
    expect(s.pending() == TailDelta(), "the refused counts are dropped")
    expect(s.counters().writes_failed == 1, "the refusal is counted")
    expect(same_rows(rows(store), before), "the rows are as they were")

    var later = f.open()
    put(later, "usage/tail/a_later_field", bytes_of(3))
    var t = sink(later)
    expect(t.load() == TailTotals(), "a later field alone is an empty set")
    add_and_flush(t, every())
    expect(sink(later).load() == totals(every()), "the set is written beside it")


def a_newer_row_version_is_skipped_not_fatal[F: StoreFactory](f: F) raises:
    """Asserts that a counter row of a newer version (or one that does not read as
    this version: empty, or the wrong length) is skipped and counted at a load and
    at a write, read as zero, never overwritten, while the other counters load and
    are written as usual; and that a row of a field this build does not know is
    left alone. Catches: a newer row that fails the whole load, one read as this
    version's value, one replaced by an older build's write, and a later build's
    field taken for a counter."""
    var store = f.open()
    put(store, EDGES_KEY, edges_row(edges()))
    var newer = bytes_of(2, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 9)
    put(store, "usage/tail/backfilled", newer)
    put(store, "usage/tail/ended_estimated", List[UInt8]())
    put(store, "usage/tail/ended_unestimated", bytes_of(1, 1))
    put(store, "usage/tail/started_on_marked", counter_row(1, 4))
    put(store, "usage/tail/a_later_field", bytes_of(3))
    var s = sink(store)
    var loaded = s.load()
    var expected = TailTotals()
    expected.started_on_marked = 4
    expect(loaded == expected, "a newer row is not fatal")
    expect(s.counters().rows_skipped == 3, "three rows are skipped at the load")
    var delta = TailDelta()
    delta.started_on_marked = 1
    delta.backfilled = 1
    add_and_flush(s, delta)
    expect(s.counters().rows_skipped == 4, "the newer row is skipped at the write")
    var held = rows(store)
    var backfilled = value_of(held, "usage/tail/backfilled")
    expect(Bool(backfilled) and backfilled.value() == newer, "the newer row stays")
    var started = value_of(held, "usage/tail/started_on_marked")
    expect(
        Bool(started) and started.value() == counter_row(1, 5),
        "the other counters are written",
    )
    var later = value_of(held, "usage/tail/a_later_field")
    expect(Bool(later) and later.value() == bytes_of(3), "a later field stays")
