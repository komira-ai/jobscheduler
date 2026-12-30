# =============================================================================
# test_history_memory.mojo: the memory series of an ended-allocation row: its
# stored form after the attempt, a row from before it, and the values a reader
# refuses.
#
# The port of crates/js-usage/src/history/memory_series_tests.rs:
# a_memory_series_alone_is_stored_after_three_absent_slots,
# a_memory_series_round_trips_beside_every_earlier_field,
# a_row_from_before_the_memory_series_reads_with_none,
# a_memory_series_that_is_not_well_formed_is_not_written,
# a_truncated_memory_series_is_refused_at_every_length,
# a_memory_series_that_cannot_be_read_is_refused and
# a_row_with_a_memory_series_reads_back_through_the_history.
#
# Catches: a series stored before the attempt or in another order, a slot left out, a
# point cut to 16 bits and a flag inverted; a memory series that drops or shifts a
# field before it, one read into the CPU series, a row an older build would misread;
# a byte written for an absent series; a number cut to fit, a refusal named for the
# CPU series, a series no agent writes read as one; a series lost between the row and
# the store.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import CpuSeries, MemorySeries
from js_usage import EndedHistory, EndedRow, EndedRowError
from js_usage.history_kit import (
    alloc,
    cat,
    fails_as,
    head,
    reads_as,
    row,
    tail_of,
    u16s,
    u32s,
    u8,
    zeros,
)
from js_usage.history_row import encode
from js_usage.testkit import fresh_fake


def _memory() -> MemorySeries:
    """Four points, one past a byte, one past 16 bits and one at the top of 32
    bits, so the varints have one, two, three and five bytes."""
    return MemorySeries.new(2, u32s(0, 128, 70_000, Int(UInt32.MAX)), 12_345_678, True).value().copy()


def _memory_bytes() -> List[UInt8]:
    """The stored form of `_memory` after its presence byte."""
    return u8(
        2, 0xCE, 0xC2, 0xF1, 0x05, 1, 4, 0, 0x80, 0x01, 0xF0, 0xA2, 0x04, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F
    )


def _with(memory_series: Optional[MemorySeries]) -> EndedRow:
    var out = row(9)
    out.memory_series = memory_series.copy()
    return out^


def test_a_memory_series_alone_is_stored_after_three_absent_slots() raises:  # (ported)
    var bytes = encode(_with(Optional[MemorySeries](_memory())))
    var base = encode(row(9))
    assert_true(head(bytes, len(base)) == base, msg="prefix")
    assert_true(tail_of(bytes, len(base)) == cat(u8(0, 0, 0, 1), _memory_bytes()), msg="tail")
    assert_true(reads_as(bytes, _with(Optional[MemorySeries](_memory()))), msg="back")
    var whole = _with(MemorySeries.new(1, List[UInt32](), 0, False))
    assert_true(tail_of(encode(whole), len(base)) == u8(0, 0, 0, 1, 1, 0, 0, 0), msg="empty")
    assert_true(reads_as(encode(whole), whole), msg="empty back")


def test_a_memory_series_round_trips_beside_every_earlier_field() raises:  # (ported)
    var cpu = CpuSeries.new(1, u16s(3, 4), 2_000_000, False)
    for a in range(2):
        for b in range(2):
            for c in range(2):
                var without = row(9)
                if a == 1:
                    without.cpu_series = cpu.copy()
                if b == 1:
                    without.class_ = Optional[String]("cell//pkg:name build")
                if c == 1:
                    without.attempt = Optional[UInt32](2)
                var full = without.copy()
                full.memory_series = Optional[MemorySeries](_memory())
                var bytes = encode(full)
                assert_true(reads_as(bytes, full), msg="round trip")
                var tail = cat(u8(1), _memory_bytes())
                var before = len(bytes) - len(tail)
                assert_true(tail_of(bytes, before) == tail, msg="tail")
                assert_true(reads_as(head(bytes, before), without), msg="before")
                var older = encode(without)
                if a == 0 and b == 0 and c == 0:
                    older.append(0)
                if b == 0 and c == 0:
                    older.append(0)
                if c == 0:
                    older.append(0)
                assert_true(head(bytes, before) == older, msg="slots")


def test_a_row_from_before_the_memory_series_reads_with_none() raises:  # (ported)
    assert_true(encode(_with(Optional[MemorySeries]())) == encode(row(9)), msg="bytes")
    for slots in range(5):
        var bytes = cat(encode(row(9)), zeros(slots))
        assert_true(reads_as(bytes, row(9)), msg=String(slots) + " slots")


def test_a_memory_series_that_is_not_well_formed_is_not_written() raises:  # (ported)
    var granularities = List[UInt32]()
    var counts = List[Int]()
    granularities.append(3)
    counts.append(1)
    granularities.append(UInt32(1) << 16)
    counts.append(1)
    granularities.append(0)
    counts.append(1)
    granularities.append(1)
    counts.append(129)
    for i in range(len(granularities)):
        var points = List[UInt32]()
        for _ in range(counts[i]):
            points.append(1)
        var ill = Optional[MemorySeries](
            MemorySeries(
                granularity_secs=granularities[i],
                points=points^,
                run_usec=1,
                partial=False,
                counts_swap=False,
            )
        )
        assert_true(encode(_with(ill)) == encode(row(9)), msg="alone")
        var attempted = row(9)
        attempted.attempt = Optional[UInt32](2)
        var ill_attempted = attempted.copy()
        ill_attempted.memory_series = ill.copy()
        assert_true(encode(ill_attempted) == encode(attempted), msg="beside an attempt")


def test_a_truncated_memory_series_is_refused_at_every_length() raises:  # (ported)
    var bytes = encode(_with(Optional[MemorySeries](_memory())))
    var start = len(encode(row(9))) + 3
    assert_true(reads_as(head(bytes, start), row(9)), msg="at the start")
    for cut in range(start + 1, len(bytes)):
        assert_true(
            fails_as(head(bytes, cut), EndedRowError.truncated()),
            msg="cut at " + String(cut),
        )


def _read(tail: List[UInt8]) -> List[UInt8]:
    return cat(cat(encode(row(9)), u8(0, 0, 0)), tail)


def test_a_memory_series_that_cannot_be_read_is_refused() raises:  # (ported)
    var field = EndedRowError.field("memory_series")
    var out_of_range = EndedRowError.out_of_range()
    assert_true(
        fails_as(_read(u8(1, 0x80, 0x80, 0x80, 0x80, 0x10, 0, 0, 0)), out_of_range),
        msg="wide granularity",
    )
    assert_true(
        fails_as(_read(u8(1, 1, 0, 0, 1, 0x80, 0x80, 0x80, 0x80, 0x10)), out_of_range),
        msg="wide point",
    )
    assert_true(fails_as(_read(u8(2)), field), msg="presence")
    assert_true(fails_as(_read(u8(1, 1, 0, 2, 0)), field), msg="flag")
    assert_true(fails_as(_read(u8(1, 3, 0, 0, 0)), field), msg="granularity 3")
    assert_true(fails_as(_read(u8(1, 0, 0, 0, 0)), field), msg="granularity 0")
    assert_true(fails_as(_read(u8(1, 0x80, 0x80, 0x04, 0, 0, 0)), field), msg="granularity 2^16")
    assert_true(
        reads_as(
            _read(u8(1, 1, 0, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F)),
            _with(MemorySeries.new(1, u32s(Int(UInt32.MAX)), 0, False)),
        ),
        msg="top point",
    )
    var many = cat(u8(1, 1, 0, 0, 0x81, 0x01), zeros(129))
    assert_true(fails_as(_read(many), field), msg="129 points")
    var most = cat(u8(1, 1, 0, 0, 0x80, 0x01), zeros(128))
    assert_true(
        reads_as(
            _read(most),
            _with(MemorySeries.new(1, List[UInt32](length=128, fill=UInt32(0)), 0, False)),
        ),
        msg="128 points",
    )


def test_a_row_with_a_memory_series_reads_back_through_the_history() raises:  # (ported)
    var store = fresh_fake()
    var history = EndedHistory(store)
    var held = _with(Optional[MemorySeries](_memory()))
    held.id = alloc("7-124")
    assert_true(history.put(_with(Optional[MemorySeries]())), msg="put without")
    assert_true(history.put(held), msg="put with")
    var got = history.range(0, UInt64.MAX, 10)
    assert_equal(got.skipped, UInt64(0))
    assert_equal(len(got.rows), 2)
    assert_true(got.rows[0] == _with(Optional[MemorySeries]()))
    assert_true(got.rows[1] == held)


def main() raises:
    test_a_memory_series_alone_is_stored_after_three_absent_slots()
    test_a_memory_series_round_trips_beside_every_earlier_field()
    test_a_row_from_before_the_memory_series_reads_with_none()
    test_a_memory_series_that_is_not_well_formed_is_not_written()
    test_a_truncated_memory_series_is_refused_at_every_length()
    test_a_memory_series_that_cannot_be_read_is_refused()
    test_a_row_with_a_memory_series_reads_back_through_the_history()
    print("test_history_memory: PASS")
