# =============================================================================
# test_tail_values.mojo: the tail counters' plain values, their stored rows and
# the errors that name a row that does not read.
#
# The port of the tests of crates/js-usage/tests/tail.rs that need no store:
# deltas_merge_and_totals_add_by_counter and
# the_sink_that_keeps_nothing_loads_zero_and_takes_every_delta. The rest tests
# what Rust gets from its derives and its integer types: the saturation of every
# counter, the bytes of a counter row and of the edges row, the rows that do not
# read, and the texts of the errors.
#
# Catches: a merge that keeps only the last delta, and a field left out of the sum;
# a default sink that fails (a registry with no store would then report a load
# failure) or that counts a fault on every delta; a count that wraps; a sum read
# back unsigned; a row that reads with a wrong length or version.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreError
from js_usage import (
    NoTail,
    TAIL_BUCKETS,
    TailDelta,
    TailRowError,
    TailSinkCounters,
    TailSinkError,
    TailTotals,
)
from js_usage.tail import (
    COUNTERS,
    SUM,
    clamp,
    decode_edges,
    decode_value,
    encode_edges,
    encode_value,
    index_of,
    name_of,
)
from js_usage.tail_kit import bytes_of, edges, every, totals


def test_deltas_merge_and_totals_add_by_counter() raises:  # (ported)
    var d = every()
    d.merge(every())
    var t = totals(every())
    t.add(every())
    assert_equal(len(TailTotals().error_buckets), TAIL_BUCKETS)
    var want = List[UInt64]()
    for i in range(8):
        want.append(UInt64(2 * (i + 1)))
    assert_true(d.error_buckets == want)
    assert_true(t.error_buckets == d.error_buckets)
    assert_equal(d.started_on_marked, UInt64(6))
    assert_equal(d.error_sum_ms, Int64(-80_000))
    assert_true(t == totals(d))
    assert_false(d.is_empty())
    assert_true(TailDelta().is_empty())


def test_the_sink_that_keeps_nothing_loads_zero_and_takes_every_delta() raises:  # (ported)
    var sink = NoTail()
    assert_true(sink.load() == TailTotals())
    sink.add(every())
    assert_true(sink.counters() == TailSinkCounters.zero())


def test_every_counter_saturates_at_the_ends_of_its_range() raises:
    """A count stops at its largest value and at zero, the sum at either end of
    the signed range, whichever way the counters are grouped."""
    var high = TailDelta()
    high.started_on_marked = UInt64.MAX
    high.ended_estimated = UInt64.MAX
    high.error_sum_ms = Int64.MAX
    high.error_buckets[7] = UInt64.MAX
    var t = totals(high)
    t.add(high)
    assert_equal(t.started_on_marked, UInt64.MAX)
    assert_equal(t.ended_estimated, UInt64.MAX)
    assert_equal(t.error_sum_ms, Int64.MAX)
    assert_equal(t.error_buckets[7], UInt64.MAX)
    assert_equal(t.backfilled, UInt64(0))
    var low = TailDelta()
    low.error_sum_ms = Int64.MIN
    t.add(low)
    t.add(low)
    t.add(low)
    assert_equal(t.error_sum_ms, Int64.MIN)
    var merged = low.copy()
    merged.merge(low)
    assert_equal(merged.error_sum_ms, Int64.MIN)
    assert_equal(clamp(0, Int128(-5)), Int128(0))
    assert_equal(clamp(SUM, Int128(-5)), Int128(-5))
    assert_equal(clamp(0, Int128(UInt64.MAX) + 1), Int128(UInt64.MAX))
    assert_equal(clamp(SUM, Int128(Int64.MAX) + 1), Int128(Int64.MAX))


def test_counters_are_named_and_found_by_row_name() raises:
    """Counter `i` is named by its field, the eight buckets by their index, and a
    name finds its counter; a name this build does not know finds none."""
    assert_equal(name_of(0), "started_on_marked")
    assert_equal(name_of(1), "backfilled")
    assert_equal(name_of(2), "ended_estimated")
    assert_equal(name_of(3), "ended_unestimated")
    assert_equal(name_of(SUM), "error_sum_ms")
    assert_equal(name_of(5), "error_bucket_0")
    assert_equal(name_of(COUNTERS - 1), "error_bucket_7")
    for i in range(COUNTERS):
        assert_equal(index_of(name_of(i)).value(), i)
    assert_false(Bool(index_of("a_later_field")))
    assert_false(Bool(index_of("error_edges_ms")))


def test_a_counter_row_is_a_version_and_eight_little_endian_bytes() raises:
    """A count is its unsigned value, the sum its two's complement; both read back
    and no byte moves."""
    assert_true(
        encode_value(0, Int128(0x0102030405060708))
        == bytes_of(1, 8, 7, 6, 5, 4, 3, 2, 1)
    )
    assert_true(
        encode_value(SUM, Int128(-2))
        == bytes_of(1, 0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF)
    )
    assert_equal(
        decode_value(SUM, encode_value(SUM, Int128(-40_000))), Int128(-40_000)
    )
    assert_equal(
        decode_value(3, encode_value(3, Int128(UInt64.MAX))), Int128(UInt64.MAX)
    )
    # A value is clamped into its range before it is written.
    assert_true(encode_value(1, Int128(-7)) == bytes_of(1, 0, 0, 0, 0, 0, 0, 0, 0))


def test_a_counter_row_that_does_not_read_names_why() raises:
    """An empty row, a newer version and a length other than nine bytes each fail
    with their own reason."""
    var empty = Optional[TailRowError]()
    try:
        _ = decode_value(0, List[UInt8]())
    except e:
        empty = Optional[TailRowError](e)
    assert_true(empty.value() == TailRowError.empty())
    var newer = Optional[TailRowError]()
    try:
        _ = decode_value(0, bytes_of(2, 0, 0, 0, 0, 0, 0, 0, 0))
    except e:
        newer = Optional[TailRowError](e)
    assert_true(newer.value() == TailRowError.version(2))
    var short = Optional[TailRowError]()
    try:
        _ = decode_value(0, bytes_of(1, 0, 0))
    except e:
        short = Optional[TailRowError](e)
    assert_true(short.value() == TailRowError.bad_length(3))
    var long = Optional[TailRowError]()
    try:
        _ = decode_value(0, bytes_of(1, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    except e:
        long = Optional[TailRowError](e)
    assert_true(long.value() == TailRowError.bad_length(10))


def test_the_edges_row_is_a_version_a_count_and_the_edges() raises:
    """The row of this build's edges is 58 bytes that read back to the edges; a
    row cut short, with a count that does not match its length, of a newer
    version, or empty does not read."""
    var row = encode_edges(edges())
    assert_equal(len(row), 58)
    assert_equal(row[0], UInt8(1))
    assert_equal(row[1], UInt8(7))
    assert_true(decode_edges(row) == edges())
    assert_true(len(decode_edges(bytes_of(1, 0))) == 0)
    var cases = List[List[UInt8]]()
    cases.append(List[UInt8]())
    cases.append(bytes_of(1))
    cases.append(bytes_of(1, 7, 0))
    cases.append(bytes_of(2, 0))
    var reasons = List[TailRowError]()
    reasons.append(TailRowError.empty())
    reasons.append(TailRowError.bad_length(1))
    reasons.append(TailRowError.bad_length(3))
    reasons.append(TailRowError.version(2))
    for i in range(len(cases)):
        var got = Optional[TailRowError]()
        try:
            _ = decode_edges(cases[i])
        except e:
            got = Optional[TailRowError](e)
        assert_true(got.value() == reasons[i])


def test_the_errors_write_the_rust_texts() raises:
    """Each reason and each error writes the Rust text, and an error equals only
    one of its own kind with the same fields."""
    assert_equal(String(TailRowError.empty()), "the row is empty")
    assert_equal(
        String(TailRowError.version(2)),
        "the row has version 2, which this build does not read",
    )
    assert_equal(
        String(TailRowError.bad_length(3)),
        "the row's 3 bytes do not match its version",
    )
    var store = TailSinkError.store(StoreError.failed("down"))
    assert_true(store.is_store())
    assert_equal(String(store), "tail counters: state store failure: down")
    var stored = List[Int64]()
    stored.append(1)
    stored.append(-2)
    var other = TailSinkError.other_edges(stored, edges())
    assert_equal(
        String(other),
        "the stored tail counters use bucket edges [1, -2], this build"
        " [-300000, -60000, -10000, 0, 10000, 60000, 300000]",
    )
    assert_equal(
        String(TailSinkError.unreadable("usage/tail/error_edges_ms", TailRowError.empty())),
        "tail counter row usage/tail/error_edges_ms does not read: the row is"
        " empty",
    )
    assert_equal(
        String(TailSinkError.no_edges()),
        "tail counter rows are stored with no edges row; their buckets cannot"
        " be read",
    )
    var conflict = TailSinkError.conflict(8)
    assert_true(conflict.is_conflict())
    assert_equal(
        String(conflict), "tail counter rows changed under each of 8 tries of a write"
    )
    assert_true(conflict == TailSinkError.conflict(8))
    assert_true(conflict != TailSinkError.conflict(7))
    assert_true(other != TailSinkError.other_edges(stored, stored))
    assert_true(store != TailSinkError.store(StoreError.failed("up")))
    assert_true(TailSinkError.no_edges() != conflict)
    assert_true(
        TailSinkError.unreadable("a", TailRowError.empty())
        != TailSinkError.unreadable("b", TailRowError.empty())
    )
    assert_true(
        String(totals(every())).startswith("TailTotals { started_on_marked: 3,")
    )
    assert_true(String(every()).startswith("TailDelta { started_on_marked: 3,"))


def main() raises:
    test_deltas_merge_and_totals_add_by_counter()
    test_the_sink_that_keeps_nothing_loads_zero_and_takes_every_delta()
    test_every_counter_saturates_at_the_ends_of_its_range()
    test_counters_are_named_and_found_by_row_name()
    test_a_counter_row_is_a_version_and_eight_little_endian_bytes()
    test_a_counter_row_that_does_not_read_names_why()
    test_the_edges_row_is_a_version_a_count_and_the_edges()
    test_the_errors_write_the_rust_texts()
    print("test_tail_values: PASS")
