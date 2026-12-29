# =============================================================================
# test_node_series.mojo: the node series over the in-memory fake and over a real
# SQLite file.
#
# The port of crates/js-usage/tests/node_series.rs: rows_round_trip_in_time_order,
# a_range_is_inclusive_and_clipped, a_long_range_pages_and_stops_at_its_limit,
# nodes_do_not_share_rows, an_append_merges_and_a_repeat_replaces,
# an_append_is_one_transaction, a_minute_past_the_key_width_is_refused,
# a_corrupt_row_is_an_error_and_is_left_alone,
# a_foreign_key_inside_the_range_is_skipped, a_second_writer_is_a_conflict,
# a_failing_store_is_a_store_error, a_flush_empties_the_buffer,
# a_failed_flush_keeps_its_minutes, one_bad_node_does_not_block_the_rest and
# the_buffer_drops_the_oldest_past_its_cap.
#
# Rust runs a test body over each store with `on_both`; here each body is a
# generic function and the test calls it with a fake and then with SQLite. The
# error arms are driven by `testkit.Wrapped`, a store that delegates and fails or
# interferes on cue.
#
# Catches: an unpadded hour (10 sorts before 9), a field mixed up in the row, an
# unordered range, `<` for `<=` on either end, whole hours returned, a limit
# applied to hours, a range that reads only the first page or pages past its
# limit, a prefix without its trailing separator, an append that overwrites the
# hour or keeps the old row, a write per minute, an unchecked 10-digit overflow, a
# bad row treated as empty and overwritten, a blind put that loses a second
# writer's minutes, a flush that forgets to clear or clears before the write
# succeeds, and a buffer that is unbounded or drops the newest.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_state import Store
from js_types import HostId
from js_usage import NodeBuffer, NodeMinute, NodeSeries, UsageError
from js_usage.minute import encode_hour
from js_usage.node_keys import (
    MAX_BUFFERED_PER_HOST,
    MAX_NODE_HOUR,
    MAX_NODE_MINUTE,
    NODE_PREFIX,
    node_key,
)
from js_usage.testkit import (
    Wrapped,
    fresh_fake,
    fresh_sqlite,
    host,
    keys_under,
    put,
    row,
)


def _u8(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _rows(*minutes: Int) -> List[NodeMinute]:
    var out = List[NodeMinute]()
    for i in range(len(minutes)):
        out.append(row(UInt64(minutes[i])))
    return out^


def _span(start: Int, end: Int) -> List[NodeMinute]:
    """The rows of the minutes `start` to `end`, the end not included."""
    var out = List[NodeMinute]()
    for m in range(start, end):
        out.append(row(UInt64(m)))
    return out^


def _is(got: List[NodeMinute], *want: Int) -> Bool:
    """Whether `got` is the minutes of `want`, in order."""
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i].minute != UInt64(want[i]):
            return False
    return True


def _same_rows(got: List[NodeMinute], want: List[NodeMinute]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _range[
    S: Store
](
    series: NodeSeries[S], h: HostId, start: UInt64, end: UInt64, limit: Int
) raises UsageError -> List[NodeMinute]:
    return series.read_range(h, start, end, limit)


def _rows_round_trip_in_time_order[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    series.append(h, _rows(10 * 60 + 5, 9 * 60 + 59, 9 * 60, 10 * 60))
    var got = _range(series, h, 0, UInt64.MAX, 100)
    assert_true(_is(got, 540, 599, 600, 605))
    assert_true(got[0] == row(540))
    assert_true(got[3] == row(605))
    var keys = keys_under(store, NODE_PREFIX)
    assert_equal(len(keys), 2)
    assert_equal(keys[0], node_key(h, 9))
    assert_equal(keys[1], node_key(h, 10))
    assert_equal(node_key(h, 9), "usage/node/n1/0000000009")


def test_rows_round_trip_in_time_order() raises:  # (ported)
    _rows_round_trip_in_time_order(fresh_fake())
    _rows_round_trip_in_time_order(fresh_sqlite())


def _a_range_is_inclusive_and_clipped[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    series.append(h, _span(120, 240))
    assert_true(_is(_range(series, h, 130, 132, 10), 130, 131, 132))
    assert_true(_is(_range(series, h, 150, 150, 10), 150))
    assert_true(_is(_range(series, h, 119, 120, 10), 120))
    assert_true(_is(_range(series, h, 239, 500, 10), 239))
    assert_equal(len(_range(series, h, 132, 130, 10)), 0)
    assert_true(_is(_range(series, h, 0, 999, 2), 120, 121))
    assert_equal(len(_range(series, h, 0, 119, 10)), 0)
    assert_equal(len(_range(series, h, 240, 400, 10)), 0)


def test_a_range_is_inclusive_and_clipped() raises:  # (ported)
    _a_range_is_inclusive_and_clipped(fresh_fake())
    _a_range_is_inclusive_and_clipped(fresh_sqlite())


def _a_long_range_pages_and_stops_at_its_limit[
    S: Store
](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    var rows = List[NodeMinute]()
    for hour in range(70):
        rows.append(row(UInt64(hour * 60 + 1)))
    series.append(h, rows)
    var all = _range(series, h, 0, UInt64.MAX, 1000)
    assert_equal(len(all), 70)
    assert_equal(all[69].minute, UInt64(69 * 60 + 1))
    assert_equal(len(_range(series, h, 0, UInt64.MAX, 66)), 66)
    assert_equal(len(_range(series, h, 0, UInt64.MAX, 3)), 3)


def test_a_long_range_pages_and_stops_at_its_limit() raises:  # (ported)
    _a_long_range_pages_and_stops_at_its_limit(fresh_fake())
    _a_long_range_pages_and_stops_at_its_limit(fresh_sqlite())


def _nodes_do_not_share_rows[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    series.append(host("a"), _rows(10))
    series.append(host("a-b"), _rows(20))
    series.append(host("a.b"), _rows(30))
    assert_true(_is(_range(series, host("a"), 0, 99, 9), 10))
    assert_true(_is(_range(series, host("a-b"), 0, 99, 9), 20))


def test_nodes_do_not_share_rows() raises:  # (ported)
    _nodes_do_not_share_rows(fresh_fake())
    _nodes_do_not_share_rows(fresh_sqlite())


def _an_append_merges_and_a_repeat_replaces[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    series.append(h, _rows(61, 62))
    var newer = row(62)
    newer.cpu_millis = 9999
    var latest = row(63)
    latest.cpu_millis = 4242
    var again = List[NodeMinute]()
    again.append(row(63))
    again.append(newer)
    again.append(latest)
    series.append(h, again)
    var got = _range(series, h, 0, 200, 10)
    var want = List[NodeMinute]()
    want.append(row(61))
    want.append(newer)
    want.append(latest)
    assert_true(_same_rows(got, want))
    assert_equal(len(keys_under(store, NODE_PREFIX)), 1)


def test_an_append_merges_and_a_repeat_replaces() raises:  # (ported)
    _an_append_merges_and_a_repeat_replaces(fresh_fake())
    _an_append_merges_and_a_repeat_replaces(fresh_sqlite())


def _an_append_is_one_transaction[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    var before = store[].commit_stats().txns
    series.append(h, List[NodeMinute]())
    assert_equal(store[].commit_stats().txns, before)
    series.append(h, _span(0, 180))
    assert_equal(store[].commit_stats().txns, before + 1)
    assert_equal(len(keys_under(store, NODE_PREFIX)), 3)


def test_an_append_is_one_transaction() raises:  # (ported)
    _an_append_is_one_transaction(fresh_fake())
    _an_append_is_one_transaction(fresh_sqlite())


def _a_minute_past_the_key_width_is_refused[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    var last = row(1)
    last.minute = MAX_NODE_MINUTE
    var one = List[NodeMinute]()
    one.append(last)
    series.append(h, one)
    var got = _range(series, h, MAX_NODE_MINUTE, UInt64.MAX, 5)
    assert_equal(len(got), 1)
    assert_true(got[0] == last)
    var past = row(1)
    past.minute = MAX_NODE_MINUTE + 1
    var rows = _rows(5)
    rows.append(past)
    var refused = False
    try:
        series.append(host("n2"), rows)
    except e:
        refused = True
        assert_true(e == UsageError.minute_out_of_range(MAX_NODE_MINUTE + 1))
    assert_true(refused)
    assert_equal(len(_range(series, host("n2"), 0, 100, 5)), 0)


def test_a_minute_past_the_key_width_is_refused() raises:  # (ported)
    assert_equal(MAX_NODE_MINUTE, MAX_NODE_HOUR * 60 + 59)
    _a_minute_past_the_key_width_is_refused(fresh_fake())
    _a_minute_past_the_key_width_is_refused(fresh_sqlite())


def _a_corrupt_row_is_an_error_and_is_left_alone[
    S: Store
](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    var key = node_key(h, 1)
    var bad_rows = List[List[UInt8]]()
    bad_rows.append(_u8(2, 1, 0))
    bad_rows.append(_u8(1, 1, 0, 0))
    for i in range(len(bad_rows)):
        var bad = bad_rows[i].copy()
        put(store, key, bad)
        var appended = False
        try:
            series.append(h, _rows(61))
        except e:
            appended = True
            assert_true(e.is_corrupt())
            assert_equal(e.key, key)
        assert_true(appended)
        var ranged = False
        try:
            _ = _range(series, h, 0, 200, 5)
        except e:
            ranged = True
            assert_true(e.is_corrupt())
        assert_true(ranged)
        var stored = store[].get(key).value().value.copy()
        assert_equal(len(stored), len(bad))
        for j in range(len(bad)):
            assert_equal(stored[j], bad[j])


def test_a_corrupt_row_is_an_error_and_is_left_alone() raises:  # (ported)
    _a_corrupt_row_is_an_error_and_is_left_alone(fresh_fake())
    _a_corrupt_row_is_an_error_and_is_left_alone(fresh_sqlite())


def _a_foreign_key_inside_the_range_is_skipped[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var h = host("n1")
    series.append(h, _rows(61))
    put(store, node_key(h, 1) + "x", List[UInt8]("not a row".as_bytes()))
    assert_true(_is(_range(series, h, 0, 200, 5), 61))


def test_a_foreign_key_inside_the_range_is_skipped() raises:  # (ported)
    _a_foreign_key_inside_the_range_is_skipped(fresh_fake())
    _a_foreign_key_inside_the_range_is_skipped(fresh_sqlite())


def test_a_second_writer_is_a_conflict() raises:  # (ported)
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var store = ArcPointer(wrapped.copy())
    var series = NodeSeries(store)
    var h = host("n1")
    series.append(h, _rows(61))
    var key = node_key(h, 1)
    var other = List[NodeMinute]()
    other.append(row(62))
    wrapped.write_after_get(key, encode_hour(other))
    var conflicted = False
    try:
        series.append(h, _rows(63))
    except e:
        conflicted = True
        assert_true(e == UsageError.conflict(key))
    assert_true(conflicted)
    assert_true(_is(_range(series, h, 0, 200, 5), 62))
    # A first write racing another first write conflicts as well.
    var key2 = node_key(h, 5)
    var racing = List[NodeMinute]()
    racing.append(row(300))
    wrapped.write_after_get(key2, encode_hour(racing))
    var raced = False
    try:
        series.append(h, _rows(301))
    except e:
        raced = True
        assert_true(e == UsageError.conflict(key2))
    assert_true(raced)


def _fails_with_store_error[
    S: Store
](series: NodeSeries[Wrapped[S]], h: HostId, reading: Bool) -> Bool:
    try:
        if reading:
            _ = series.read_range(h, 0, 200, 5)
        else:
            series.append(h, _rows(62))
    except e:
        return e.is_store()
    return False


def test_a_failing_store_is_a_store_error() raises:  # (ported)
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var series = NodeSeries(ArcPointer(wrapped.copy()))
    var h = host("n1")
    series.append(h, _rows(61))
    wrapped.set_fail_get(True)
    assert_true(_fails_with_store_error(series, h, False))
    wrapped.set_fail_get(False)
    wrapped.set_fail_batch(True)
    assert_true(_fails_with_store_error(series, h, False))
    wrapped.set_fail_batch(False)
    wrapped.set_fail_scan(True)
    assert_true(_fails_with_store_error(series, h, True))
    wrapped.set_fail_scan(False)
    assert_true(_is(_range(series, h, 0, 200, 5), 61))


def _a_flush_empties_the_buffer[S: Store](store: ArcPointer[S]) raises:
    var series = NodeSeries(store)
    var buffer = NodeBuffer()
    assert_true(buffer.is_empty())
    buffer.push(host("a"), row(61))
    buffer.push(host("a"), row(62))
    buffer.push(host("b"), row(61))
    assert_equal(len(buffer), 3)
    assert_false(buffer.is_empty())
    assert_equal(buffer.flush(series), 3)
    assert_equal(len(buffer), 0)
    var txns = store[].commit_stats().txns
    assert_equal(buffer.flush(series), 0)
    assert_equal(store[].commit_stats().txns, txns)
    assert_true(_is(_range(series, host("a"), 0, 200, 9), 61, 62))
    assert_true(_is(_range(series, host("b"), 0, 200, 9), 61))


def test_a_flush_empties_the_buffer() raises:  # (ported)
    _a_flush_empties_the_buffer(fresh_fake())
    _a_flush_empties_the_buffer(fresh_sqlite())


def test_a_failed_flush_keeps_its_minutes() raises:  # (ported)
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var series = NodeSeries(ArcPointer(wrapped.copy()))
    var buffer = NodeBuffer()
    buffer.push(host("a"), row(61))
    wrapped.set_fail_batch(True)
    var failed = False
    try:
        _ = buffer.flush(series)
    except e:
        failed = True
        assert_true(e.is_store())
    assert_true(failed)
    assert_equal(len(buffer), 1)
    wrapped.set_fail_batch(False)
    assert_equal(buffer.flush(series), 1)
    var got = _range(series, host("a"), 0, 200, 9)
    assert_equal(len(got), 1)
    assert_true(got[0] == row(61))


def test_one_bad_node_does_not_block_the_rest() raises:  # (ported)
    var store = fresh_fake()
    var series = NodeSeries(store)
    put(store, node_key(host("a"), 1), _u8(9))
    var buffer = NodeBuffer()
    buffer.push(host("a"), row(61))
    buffer.push(host("b"), row(61))
    var failed = False
    try:
        _ = buffer.flush(series)
    except e:
        failed = True
        assert_true(e.is_corrupt())
    assert_true(failed)
    assert_equal(len(buffer), 1)
    var got = _range(series, host("b"), 0, 200, 9)
    assert_equal(len(got), 1)
    assert_true(got[0] == row(61))


def test_the_buffer_drops_the_oldest_past_its_cap() raises:  # (ported)
    var store = fresh_fake()
    var series = NodeSeries(store)
    var buffer = NodeBuffer()
    var total = MAX_BUFFERED_PER_HOST + 3
    for minute in range(total):
        buffer.push(host("a"), row(UInt64(minute)))
    assert_equal(len(buffer), MAX_BUFFERED_PER_HOST)
    assert_equal(buffer.dropped(), UInt64(3))
    _ = buffer.flush(series)
    var got = _range(series, host("a"), 0, UInt64.MAX, 5000)
    assert_equal(got[0].minute, UInt64(3))
    assert_equal(got[len(got) - 1].minute, UInt64(total - 1))


def test_a_limit_below_one_reads_as_one_and_the_store_handle_is_the_same() raises:
    """A limit of zero or less returns the first minute (Rust's limit cannot be
    zero), and `NodeSeries.store()` is the store the series was made over.

    Catches a zero limit returning nothing or everything."""
    var store = fresh_fake()
    var series = NodeSeries(store)
    series.append(host("n1"), _rows(5, 6))
    assert_true(_is(_range(series, host("n1"), 0, 100, 0), 5))
    assert_true(_is(_range(series, host("n1"), 0, 100, -4), 5))
    assert_equal(len(keys_under(series.store(), NODE_PREFIX)), 1)


def test_buffered_nodes_flush_in_key_order_and_a_node_keeps_its_own_queue() raises:
    """Pushed in the order `b`, `a`, `b`, the nodes are written each with its own
    minutes; a node pushed between two of another does not take its minutes.

    Catches queues shared between nodes, and an index kept past an insert."""
    var store = fresh_fake()
    var series = NodeSeries(store)
    var buffer = NodeBuffer()
    buffer.push(host("b"), row(61))
    buffer.push(host("a"), row(62))
    buffer.push(host("b"), row(63))
    buffer.push(host("c"), row(64))
    assert_equal(len(buffer), 4)
    assert_equal(buffer.flush(series), 4)
    assert_true(_is(_range(series, host("a"), 0, 200, 9), 62))
    assert_true(_is(_range(series, host("b"), 0, 200, 9), 61, 63))
    assert_true(_is(_range(series, host("c"), 0, 200, 9), 64))


def main() raises:
    test_rows_round_trip_in_time_order()
    test_a_range_is_inclusive_and_clipped()
    test_a_long_range_pages_and_stops_at_its_limit()
    test_nodes_do_not_share_rows()
    test_an_append_merges_and_a_repeat_replaces()
    test_an_append_is_one_transaction()
    test_a_minute_past_the_key_width_is_refused()
    test_a_corrupt_row_is_an_error_and_is_left_alone()
    test_a_foreign_key_inside_the_range_is_skipped()
    test_a_second_writer_is_a_conflict()
    test_a_failing_store_is_a_store_error()
    test_a_flush_empties_the_buffer()
    test_a_failed_flush_keeps_its_minutes()
    test_one_bad_node_does_not_block_the_rest()
    test_the_buffer_drops_the_oldest_past_its_cap()
    test_a_limit_below_one_reads_as_one_and_the_store_handle_is_the_same()
    test_buffered_nodes_flush_in_key_order_and_a_node_keeps_its_own_queue()
    print("test_node_series: PASS")
