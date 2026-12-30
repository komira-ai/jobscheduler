# =============================================================================
# test_instance_rows.mojo: the node series written by several server instances.
# A minute the hour's pack holds with other figures goes into the writing
# instance's own row beside the pack, and a read folds the pack and every
# instance row of the hour.
#
# The port of crates/js-usage/tests/instance_rows.rs:
# a_minute_two_instances_flushed_keeps_both_parts, a_retried_flush_writes_nothing,
# an_instance_row_merges_by_minute_in_one_transaction,
# a_limit_on_an_hour_split_over_two_pages_reads_its_instance_row,
# the_last_hour_of_a_range_includes_its_instance_rows,
# a_corrupt_instance_row_is_an_error,
# a_pack_changed_since_its_read_fails_the_instance_write_whole and
# the_prune_deletes_old_instance_rows_and_leaves_foreign_keys.
#
# Catches: a later flush that replaces the minute (the first part lost); a read
# that takes one part or sums them; a retry that copies its own minute into its
# instance row; an empty transaction committed; an own row overwritten whole or
# keeping the older figures; a write per row; a read that stops on the count of
# minutes and answers an hour without its second part; an upper bound at the
# hour's pack key that leaves out the last hour's parts; an instance row read as
# empty and overwritten; a blind put of the pack; an own row written apart from
# the pack; a prune that leaves instance rows for ever, deletes them early or
# reads a foreign key as a row.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_state import Store
from js_usage import (
    InstanceTag,
    NODE_RETENTION_MINUTES,
    NodeMinute,
    NodeSeries,
    PruneStats,
    UsageError,
)
from js_usage.minute import decode_hour, encode_hour
from js_usage.node_keys import NODE_PREFIX, instance_key, node_key
from js_usage.testkit import (
    Wrapped,
    fresh_fake,
    fresh_sqlite,
    host,
    keys_under,
    put,
    put_text,
    row,
)


def _u8(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _tag(nth: UInt32) -> InstanceTag:
    return InstanceTag.started(1_700_000_000_000, 42, nth)


def _other(minute: UInt64) -> NodeMinute:
    """`minute` as a second instance measured it: more CPU, less working set, one
    lease more."""
    var first = row(minute)
    return NodeMinute(
        minute=first.minute,
        cpu_millis=first.cpu_millis + 500,
        ws_max_bytes=first.ws_max_bytes - 1,
        leases=first.leases + 1,
    )


def _folded(minute: UInt64) -> NodeMinute:
    """The higher of each figure of `row` and `_other`."""
    var o = _other(minute)
    o.ws_max_bytes = row(minute).ws_max_bytes
    return o


def _list(*rows: NodeMinute) -> List[NodeMinute]:
    var out = List[NodeMinute]()
    for i in range(len(rows)):
        out.append(rows[i])
    return out^


def _same(got: List[NodeMinute], want: List[NodeMinute]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _keys_are(got: List[String], *want: String) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _pack[
    S: Store
](store: ArcPointer[S], key: String, hour: UInt64) raises -> List[NodeMinute]:
    """The minutes of the row at `key`."""
    return decode_hour(hour, store[].get(key).value().value)


def _a_minute_two_instances_flushed_keeps_both_parts[
    S: Store
](store: ArcPointer[S]) raises:
    var first = _tag(0)
    var second = _tag(1)
    var h = host("n1")
    NodeSeries(store).with_instance(first).append(
        h, _list(row(61), row(62))
    )
    NodeSeries(store).with_instance(second).append(
        h, _list(_other(62), _other(63))
    )
    # The new minute 63 went into the pack, 62 into the second's row.
    assert_true(
        _keys_are(
            keys_under(store, NODE_PREFIX),
            node_key(h, 1),
            instance_key(h, 1, second),
        )
    )
    assert_equal(
        instance_key(h, 1, second),
        "usage/node/n1/0000000001/1700000000000-42-1",
    )
    assert_true(
        _same(
            _pack(store, node_key(h, 1), 1),
            _list(row(61), row(62), _other(63)),
        )
    )
    var reader = NodeSeries(store)
    assert_true(
        _same(
            reader.read_range(h, 0, 200, 10),
            _list(row(61), _folded(62), _other(63)),
        )
    )


def test_a_minute_two_instances_flushed_keeps_both_parts() raises:  # (ported)
    _a_minute_two_instances_flushed_keeps_both_parts(fresh_fake())
    _a_minute_two_instances_flushed_keeps_both_parts(fresh_sqlite())


def _a_retried_flush_writes_nothing[S: Store](store: ArcPointer[S]) raises:
    var h = host("n1")
    var series = NodeSeries(store).with_instance(_tag(0))
    series.append(h, _list(row(61), row(125)))
    var txns = store[].commit_stats().txns
    series.append(h, _list(row(61), row(125)))
    assert_equal(store[].commit_stats().txns, txns)
    assert_true(
        _keys_are(
            keys_under(store, NODE_PREFIX), node_key(h, 1), node_key(h, 2)
        )
    )


def test_a_retried_flush_writes_nothing() raises:  # (ported)
    _a_retried_flush_writes_nothing(fresh_fake())
    _a_retried_flush_writes_nothing(fresh_sqlite())


def _an_instance_row_merges_by_minute_in_one_transaction[
    S: Store
](store: ArcPointer[S]) raises:
    var mine = _tag(3)
    var h = host("n1")
    NodeSeries(store).append(h, _list(row(61), row(62)))
    var series = NodeSeries(store).with_instance(mine)
    var txns = store[].commit_stats().txns
    series.append(h, _list(_other(61), row(64)))
    assert_equal(store[].commit_stats().txns, txns + 1)
    var higher = _other(62)
    higher.cpu_millis = _other(62).cpu_millis + 1
    var again = _other(61)
    again.cpu_millis = _other(61).cpu_millis + 1
    series.append(h, _list(higher, again))
    # 61 replaced, 62 added, one row.
    assert_true(
        _same(
            _pack(store, instance_key(h, 1, mine), 1), _list(again, higher)
        )
    )
    assert_true(
        _keys_are(
            keys_under(store, NODE_PREFIX),
            node_key(h, 1),
            instance_key(h, 1, mine),
        )
    )
    var read = NodeSeries(store).read_range(h, 0, 200, 10)
    var at_62 = higher
    at_62.ws_max_bytes = row(62).ws_max_bytes
    var at_61 = again
    at_61.ws_max_bytes = row(61).ws_max_bytes
    assert_true(_same(read, _list(at_61, at_62, row(64))))


def test_an_instance_row_merges_by_minute_in_one_transaction() raises:  # (ported)
    _an_instance_row_merges_by_minute_in_one_transaction(fresh_fake())
    _an_instance_row_merges_by_minute_in_one_transaction(fresh_sqlite())


def _a_limit_on_an_hour_split_over_two_pages_reads_its_instance_row[
    S: Store
](store: ArcPointer[S]) raises:
    var h = host("n1")
    var packs = List[NodeMinute]()
    for hour in range(41):
        packs.append(row(UInt64(hour * 60)))
    NodeSeries(store).append(h, packs)
    var parts = List[NodeMinute]()
    for hour in range(1, 41):
        parts.append(_other(UInt64(hour * 60)))
    NodeSeries(store).with_instance(_tag(0)).append(h, parts)
    var read = NodeSeries(store).read_range(h, 0, UInt64.MAX, 33)
    assert_equal(len(read), 33)
    assert_true(read[0] == row(0))
    assert_true(read[32] == _folded(32 * 60))
    var all = NodeSeries(store).read_range(h, 0, UInt64.MAX, 100)
    assert_equal(len(all), 41)
    assert_true(all[40] == _folded(40 * 60))


def test_a_limit_on_an_hour_split_over_two_pages_reads_its_instance_row() raises:  # (ported)
    _a_limit_on_an_hour_split_over_two_pages_reads_its_instance_row(
        fresh_fake()
    )
    _a_limit_on_an_hour_split_over_two_pages_reads_its_instance_row(
        fresh_sqlite()
    )


def _the_last_hour_of_a_range_includes_its_instance_rows[
    S: Store
](store: ArcPointer[S]) raises:
    var h = host("n1")
    NodeSeries(store).append(h, _list(row(61), row(121)))
    NodeSeries(store).with_instance(_tag(0)).append(
        h, _list(_other(61), _other(121))
    )
    var read = NodeSeries(store).read_range(h, 0, 119, 10)
    assert_true(_same(read, _list(_folded(61))))


def test_the_last_hour_of_a_range_includes_its_instance_rows() raises:  # (ported)
    _the_last_hour_of_a_range_includes_its_instance_rows(fresh_fake())
    _the_last_hour_of_a_range_includes_its_instance_rows(fresh_sqlite())


def _a_corrupt_instance_row_is_an_error[S: Store](store: ArcPointer[S]) raises:
    var mine = _tag(0)
    var h = host("n1")
    NodeSeries(store).append(h, _list(row(61)))
    var key = instance_key(h, 1, mine)
    put(store, key, _u8(2, 1))
    var series = NodeSeries(store).with_instance(mine)
    var appended = False
    try:
        series.append(h, _list(_other(61)))
    except e:
        appended = True
        assert_true(e.is_corrupt())
        assert_equal(e.key, key)
    assert_true(appended)
    var ranged = False
    try:
        _ = series.read_range(h, 0, 200, 5)
    except e:
        ranged = True
        assert_true(e.is_corrupt())
        assert_equal(e.key, key)
    assert_true(ranged)
    var stored = store[].get(key).value().value.copy()
    assert_equal(len(stored), 2)
    assert_equal(stored[0], UInt8(2))
    assert_equal(stored[1], UInt8(1))


def test_a_corrupt_instance_row_is_an_error() raises:  # (ported)
    _a_corrupt_instance_row_is_an_error(fresh_fake())
    _a_corrupt_instance_row_is_an_error(fresh_sqlite())


def test_a_pack_changed_since_its_read_fails_the_instance_write_whole() raises:  # (ported)
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var store = ArcPointer(wrapped.copy())
    var mine = _tag(0)
    var h = host("n1")
    NodeSeries(store).append(h, _list(row(61)))
    var key = node_key(h, 1)
    var theirs = encode_hour(_list(row(62)))
    wrapped.write_after_get(key, theirs)
    var conflicted = False
    try:
        NodeSeries(store).with_instance(mine).append(
            h, _list(_other(61), row(63))
        )
    except e:
        conflicted = True
        assert_true(e == UsageError.conflict(key))
    assert_true(conflicted)
    var stored = inner[].get(key).value().value.copy()
    assert_equal(len(stored), len(theirs))
    for i in range(len(theirs)):
        assert_equal(stored[i], theirs[i])
    assert_true(not Bool(inner[].get(instance_key(h, 1, mine))))


def _the_prune_deletes_old_instance_rows_and_leaves_foreign_keys[
    S: Store
](store: ArcPointer[S]) raises:
    var mine = _tag(0)
    var h = host("n1")
    var old = UInt64(100)
    var kept = UInt64(101)
    NodeSeries(store).append(h, _list(row(old * 60), row(kept * 60)))
    NodeSeries(store).with_instance(mine).append(
        h, _list(_other(old * 60), _other(kept * 60))
    )
    var foreign = List[String]()
    foreign.append(node_key(h, old) + "/x-1")
    foreign.append(NODE_PREFIX + "n1/x/1-2-3")
    foreign.append(NODE_PREFIX + "n1/000000010x")
    for i in range(len(foreign)):
        put_text(store, foreign[i], "not a row")
    var stats = NodeSeries(store).prune(kept * 60 + NODE_RETENTION_MINUTES)
    assert_true(
        stats
        == PruneStats(scanned=7, deleted=2, rewritten=0, unrecognized=3)
    )
    var left = keys_under(store, NODE_PREFIX)
    var want = List[String]()
    want.append(node_key(h, kept))
    want.append(instance_key(h, kept, mine))
    for i in range(len(foreign)):
        want.append(foreign[i])
    # The scan is in key order; sort the expected keys the same way.
    for i in range(len(want)):
        for j in range(i + 1, len(want)):
            if want[j] < want[i]:
                var swap = want[i].copy()
                want[i] = want[j].copy()
                want[j] = swap^
    assert_equal(len(left), len(want))
    for i in range(len(want)):
        assert_equal(left[i], want[i])


def test_the_prune_deletes_old_instance_rows_and_leaves_foreign_keys() raises:  # (ported)
    _the_prune_deletes_old_instance_rows_and_leaves_foreign_keys(fresh_fake())
    _the_prune_deletes_old_instance_rows_and_leaves_foreign_keys(
        fresh_sqlite()
    )


def test_an_instance_tag_orders_and_prints_by_its_text() raises:
    """A tag is its start, process and nth joined by dashes; tags order by that
    text, and two with the same text are equal.

    Catches a tag that drops a part or compares by the wrong field."""
    var a = _tag(0)
    var b = _tag(1)
    assert_equal(String(a), "1700000000000-42-0")
    assert_equal(a.as_str(), "1700000000000-42-0")
    assert_true(a < b and a <= b and b > a and b >= a)
    assert_true(a != b and a == _tag(0))


def main() raises:
    test_a_minute_two_instances_flushed_keeps_both_parts()
    test_a_retried_flush_writes_nothing()
    test_an_instance_row_merges_by_minute_in_one_transaction()
    test_a_limit_on_an_hour_split_over_two_pages_reads_its_instance_row()
    test_the_last_hour_of_a_range_includes_its_instance_rows()
    test_a_corrupt_instance_row_is_an_error()
    test_a_pack_changed_since_its_read_fails_the_instance_write_whole()
    test_the_prune_deletes_old_instance_rows_and_leaves_foreign_keys()
    test_an_instance_tag_orders_and_prints_by_its_text()
    print("test_instance_rows: PASS")
