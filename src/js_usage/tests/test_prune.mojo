# =============================================================================
# test_prune.mojo: retention of the node series.
#
# The port of crates/js-usage/tests/prune.rs:
# the_hour_holding_the_cutoff_is_kept_until_it_is_entirely_older,
# an_early_clock_deletes_nothing,
# prune_covers_every_node_and_page_and_only_its_prefix, prune_of_nothing_is_nothing,
# a_row_rewritten_after_the_scan_is_kept and prune_surfaces_store_failures.
#
# Catches: `<=` for `<` (the boundary hour lost a minute early) and a cutoff off
# by one; an unchecked subtraction with an early clock; a prune of one node only,
# one that stops after the first page, a prefix that is too wide; an
# unconditional delete that drops fresh minutes; a store failure swallowed.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_state import Store
from js_usage import NODE_RETENTION_MINUTES, NodeMinute, NodeSeries, PruneStats
from js_usage.minute import encode_hour
from js_usage.node_keys import NODE_PREFIX, node_key
from js_usage.testkit import (
    Wrapped,
    fresh_fake,
    fresh_sqlite,
    host,
    keys_under,
    put_text,
    row,
)

comptime H: UInt64 = 5_000


def _nm(*rows: NodeMinute) -> List[NodeMinute]:
    """The minutes of `rows`, in order."""
    var out = List[NodeMinute]()
    for i in range(len(rows)):
        out.append(rows[i])
    return out^


def _stored_hours[
    S: Store
](store: ArcPointer[S], h: String) raises -> List[String]:
    """The keys of `h`'s rows without the prefix of the node's rows."""
    var prefix = NODE_PREFIX + h + "/"
    var keys = keys_under(store, prefix)
    var out = List[String]()
    for i in range(len(keys)):
        out.append(String(keys[i][byte = prefix.byte_length() :]))
    return out^


def _zero_padded(n: UInt64) -> String:
    var text = String(n)
    var out = String()
    for _ in range(10 - text.byte_length()):
        out += "0"
    return out + text


def _the_hour_holding_the_cutoff_is_kept_until_it_is_entirely_older[
    S: Store
](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    var rows = List[NodeMinute]()
    rows.append(row((H - 1) * 60 + 59))
    rows.append(row(H * 60))
    rows.append(row((H - 2) * 60))
    series.append(h, rows)
    # Cutoff = the first minute of hour H - 1: hour H - 2 is entirely older, H - 1
    # is not.
    var stats = series.prune((H - 1) * 60 + NODE_RETENTION_MINUTES)
    assert_true(
        stats == PruneStats(scanned=3, deleted=1, rewritten=0, unrecognized=0)
    )
    assert_equal(len(_stored_hours(store, "n1")), 2)
    # Cutoff = the first minute of hour H: hour H - 1 ends one minute before it.
    var next = series.prune(H * 60 + NODE_RETENTION_MINUTES)
    assert_equal(next.deleted, UInt64(1))
    var left = _stored_hours(store, "n1")
    assert_equal(len(left), 1)
    assert_equal(left[0], _zero_padded(H))


def _the_hour_ending_just_before_the_cutoff_is_kept_one_minute_early[
    S: Store
](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var rows = List[NodeMinute]()
    rows.append(row((H - 1) * 60 + 59))
    rows.append(row(H * 60))
    series.append(host("n1"), rows)
    var stats = series.prune(H * 60 + NODE_RETENTION_MINUTES - 1)
    assert_equal(stats.deleted, UInt64(0))
    assert_equal(len(_stored_hours(store, "n1")), 2)


def test_the_hour_holding_the_cutoff_is_kept_until_it_is_entirely_older() raises:  # (ported)
    assert_equal(NODE_RETENTION_MINUTES, UInt64(14 * 24 * 60))
    _the_hour_holding_the_cutoff_is_kept_until_it_is_entirely_older(
        fresh_fake()
    )
    _the_hour_holding_the_cutoff_is_kept_until_it_is_entirely_older(
        fresh_sqlite()
    )
    _the_hour_ending_just_before_the_cutoff_is_kept_one_minute_early(
        fresh_fake()
    )
    _the_hour_ending_just_before_the_cutoff_is_kept_one_minute_early(
        fresh_sqlite()
    )


def _an_early_clock_deletes_nothing[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var rows = List[NodeMinute]()
    rows.append(row(0))
    series.append(host("n1"), rows)
    assert_equal(series.prune(100).deleted, UInt64(0))
    assert_equal(len(_stored_hours(store, "n1")), 1)


def test_an_early_clock_deletes_nothing() raises:  # (ported)
    _an_early_clock_deletes_nothing(fresh_fake())
    _an_early_clock_deletes_nothing(fresh_sqlite())


def _prune_covers_every_node_and_page_and_only_its_prefix[
    S: Store
](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var old = List[NodeMinute]()
    for hour in range(300):
        old.append(row(UInt64(hour * 60)))
    series.append(host("a"), old)
    series.append(host("b"), _nm(old[0], old[1], old[2], old[3], old[4]))
    series.append(host("b"), _nm(row(H * 60)))
    put_text(store, "usage/node/stray", "?")
    # Ten characters, one of them not a digit: the length alone does not make an
    # hour.
    put_text(store, "usage/node/b/000000000x", "?")
    put_text(store, "usage/key/old", "profile")
    var stats = series.prune(H * 60 + NODE_RETENTION_MINUTES)
    assert_true(
        stats
        == PruneStats(scanned=308, deleted=305, rewritten=0, unrecognized=2)
    )
    assert_equal(len(_stored_hours(store, "a")), 0)
    # The current hour and the stray key that looks almost like one.
    assert_equal(len(_stored_hours(store, "b")), 2)
    assert_true(Bool(store[].get("usage/key/old")))
    assert_true(Bool(store[].get("usage/node/stray")))
    var again = series.prune(H * 60 + NODE_RETENTION_MINUTES)
    assert_true(
        again
        == PruneStats(scanned=3, deleted=0, rewritten=0, unrecognized=2)
    )


def test_prune_covers_every_node_and_page_and_only_its_prefix() raises:  # (ported)
    _prune_covers_every_node_and_page_and_only_its_prefix(fresh_fake())
    _prune_covers_every_node_and_page_and_only_its_prefix(fresh_sqlite())


def _prune_of_nothing_is_nothing[S: Store](store: ArcPointer[S]) raises:
    var stats = NodeSeries(store).prune(UInt64.MAX)
    assert_true(stats == PruneStats.default())


def test_prune_of_nothing_is_nothing() raises:  # (ported)
    _prune_of_nothing_is_nothing(fresh_fake())
    _prune_of_nothing_is_nothing(fresh_sqlite())


def test_a_row_rewritten_after_the_scan_is_kept() raises:  # (ported)
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var store = ArcPointer(wrapped.copy())
    var series = NodeSeries(store)
    var h = host("n1")
    series.append(h, _nm(row(0)))
    var rewritten = encode_hour(_nm(row(1)))
    wrapped.write_after_scan(node_key(h, 0), rewritten)
    var stats = series.prune(H * 60 + NODE_RETENTION_MINUTES)
    assert_equal(stats.deleted, UInt64(0))
    assert_equal(stats.rewritten, UInt64(1))
    assert_equal(len(_stored_hours(inner, "n1")), 1)


def test_prune_surfaces_store_failures() raises:  # (ported)
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var store = ArcPointer(wrapped.copy())
    var series = NodeSeries(store)
    series.append(host("n1"), _nm(row(0)))
    wrapped.set_fail_scan(True)
    var scan_failed = False
    try:
        _ = series.prune(H * 60 + NODE_RETENTION_MINUTES)
    except e:
        scan_failed = True
        assert_true(e.is_store())
    assert_true(scan_failed)
    wrapped.set_fail_scan(False)
    wrapped.set_fail_batch(True)
    var delete_failed = False
    try:
        _ = series.prune(H * 60 + NODE_RETENTION_MINUTES)
    except e:
        delete_failed = True
        assert_true(e.is_store())
    assert_true(delete_failed)
    assert_equal(len(_stored_hours(inner, "n1")), 1)


def test_prune_stats_print_and_compare_by_every_counter() raises:
    """The stats write their four counters and differ when any one differs.

    Catches an equality that leaves a counter out."""
    var a = PruneStats(scanned=1, deleted=2, rewritten=3, unrecognized=4)
    assert_equal(
        String(a),
        "PruneStats { scanned: 1, deleted: 2, rewritten: 3, unrecognized: 4 }",
    )
    assert_true(a == PruneStats(1, 2, 3, 4))
    assert_true(a != PruneStats(0, 2, 3, 4))
    assert_true(a != PruneStats(1, 0, 3, 4))
    assert_true(a != PruneStats(1, 2, 0, 4))
    assert_true(a != PruneStats(1, 2, 3, 0))


def main() raises:
    test_the_hour_holding_the_cutoff_is_kept_until_it_is_entirely_older()
    test_an_early_clock_deletes_nothing()
    test_prune_covers_every_node_and_page_and_only_its_prefix()
    test_prune_of_nothing_is_nothing()
    test_a_row_rewritten_after_the_scan_is_kept()
    test_prune_surfaces_store_failures()
    test_prune_stats_print_and_compare_by_every_counter()
    print("test_prune: PASS")
