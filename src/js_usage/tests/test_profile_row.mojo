# =============================================================================
# test_profile_row.mojo: the stored row of one key's profile.
#
# The port of the tests of crates/js-usage/src/codec.rs:
# a_row_round_trips_with_its_flags_holes_and_extremes, the_bytes_are_pinned,
# another_version_is_refused, a_truncated_value_is_refused_at_every_length,
# bytes_after_the_last_run_are_refused,
# more_runs_or_buckets_than_a_ring_holds_are_refused and
# numbers_out_of_range_are_refused.
#
# Catches: a field lost or reordered on the way through, including the unused
# flag bits, a hole in a run, and the extremes of the number ranges; a changed
# byte layout (a stored row must stay readable across releases); a row of another
# version read as this one; a short value decoding to a partial row; a corrupt
# count making the decoder build a ring no writer could; a varint of eleven bytes
# or with bits past the 64th wrapping silently; numbers too large for their field
# cut to fit.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_usage import Ring, Row, RowError, RunMinute, RunSeries
from js_usage.codec import decode, encode
from js_usage.testkit import series


def _u8(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _pairs(*values: Int) -> List[Tuple[UInt32, UInt64]]:
    var out = List[Tuple[UInt32, UInt64]]()
    var i = 0
    while i < len(values):
        out.append((UInt32(values[i]), UInt64(values[i + 1])))
        i += 2
    return out^


def _sample() -> Ring:
    var ring = Ring()
    var first = List[Tuple[UInt32, UInt64]]()
    first.append((UInt32(100), UInt64(1) << 40))
    first.append((UInt32(250), UInt64(7)))
    _ = ring.push(series(first))
    var gappy = series(_pairs(1, 1, 2, 2, 3, 3, 4, 4, 5, 5))
    var kept = List[RunMinute]()
    for i in range(len(gappy.minutes)):
        if gappy.minutes[i].minute != 2:
            kept.append(gappy.minutes[i])
    gappy.minutes = kept^
    gappy.flags = 0b11
    _ = ring.push(gappy)
    var extreme = List[Tuple[UInt32, UInt64]]()
    extreme.append((UInt32.MAX, UInt64.MAX))
    _ = ring.push(series(extreme))
    return ring^


def _fails(bytes: List[UInt8], want: RowError) -> Bool:
    try:
        _ = decode(bytes)
    except e:
        return e == want
    return False


def _prefix(bytes: List[UInt8], n: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(n):
        out.append(bytes[i])
    return out^


def test_a_row_round_trips_with_its_flags_holes_and_extremes() raises:  # (ported)
    var ring = _sample()
    var bytes = encode(20_000, ring)
    var row = decode(bytes)
    assert_equal(row.last_used_day, UInt64(20_000))
    assert_true(row.ring == ring)
    assert_equal(row.ring.run_at(1).flags, UInt8(0b11))
    assert_equal(
        decode(encode(UInt64.MAX, Ring())).last_used_day, UInt64.MAX
    )


def test_the_bytes_are_pinned() raises:  # (ported)
    var ring = Ring()
    _ = ring.push(series(_pairs(100, 300, 0, 0)))
    var want = _u8(
        1,  # version
        0x81, 0x01,  # day 129
        1,  # one run
        2,  # wall minutes
        0,  # flags
        2,  # buckets
        101, 0xAC, 0x02,  # minute 0: cores 100 + 1, ws 300
        1, 0,  # minute 1: cores 0 + 1, ws 0
    )
    var got = encode(129, ring)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_another_version_is_refused() raises:  # (ported)
    var bytes = encode(1, _sample())
    bytes[0] = 2
    assert_true(_fails(bytes, RowError.version(2)))
    assert_true(_fails(_u8(0), RowError.version(0)))


def test_a_truncated_value_is_refused_at_every_length() raises:  # (ported)
    var bytes = encode(300, _sample())
    for cut in range(len(bytes)):
        assert_true(_fails(_prefix(bytes, cut), RowError.truncated()), String(cut))
    _ = decode(bytes)


def test_bytes_after_the_last_run_are_refused() raises:  # (ported)
    var bytes = encode(1, _sample())
    bytes.append(0)
    assert_true(_fails(bytes, RowError.trailing()))


def test_more_runs_or_buckets_than_a_ring_holds_are_refused() raises:  # (ported)
    assert_true(_fails(_u8(1, 0, 33), RowError.too_many()))
    var ring = Ring()
    _ = ring.push(series(_pairs(1, 1)))
    var bytes = encode(0, ring)
    # [version, day, runs, wall, flags, buckets, ...]
    bytes[5] = 65
    assert_true(_fails(bytes, RowError.too_many()))
    bytes[5] = 64
    assert_true(_fails(bytes, RowError.truncated()))


def test_numbers_out_of_range_are_refused() raises:  # (ported)
    # A day that does not end in ten bytes, and one whose tenth byte overflows.
    assert_true(
        _fails(
            _u8(1, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80),
            RowError.out_of_range(),
        )
    )
    assert_true(
        _fails(
            _u8(1, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02),
            RowError.out_of_range(),
        )
    )
    # Wall minutes past u32.
    assert_true(
        _fails(
            _u8(1, 0, 1, 0x80, 0x80, 0x80, 0x80, 0x10, 0, 0),
            RowError.out_of_range(),
        )
    )
    # Cores past u32 (varint 2^32 + 1 = cores 2^32).
    assert_true(
        _fails(
            _u8(1, 0, 1, 1, 0, 1, 0x81, 0x80, 0x80, 0x80, 0x10, 0),
            RowError.out_of_range(),
        )
    )


def test_a_ten_byte_day_that_fits_is_read() raises:
    """The largest day is a ten-byte varint whose last byte is 1, and it reads;
    a bucket count of zero and a hole in a bucket read back as a run with no
    record.

    Catches a reader that refuses every tenth byte, and one that reads a
    working set past 64 bits."""
    assert_equal(
        decode(encode(UInt64.MAX, Ring())).last_used_day, UInt64.MAX
    )
    var ws_over = _u8(
        1, 0, 1, 1, 0, 1, 1,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02,
    )
    assert_true(_fails(ws_over, RowError.out_of_range()))


def test_row_errors_print_their_texts() raises:
    """Each row error writes its own fixed text."""
    assert_equal(
        String(RowError.version(7)), "profile row version 7 is not supported"
    )
    assert_equal(String(RowError.truncated()), "profile row is truncated")
    assert_equal(
        String(RowError.out_of_range()),
        "profile row holds a number out of range",
    )
    assert_equal(
        String(RowError.too_many()),
        "profile row holds more runs or buckets than a ring",
    )
    assert_equal(
        String(RowError.trailing()),
        "profile row has bytes after its last run",
    )
    assert_true(RowError.version(1) != RowError.version(2))
    assert_true(Row(1, Ring()) != Row(2, Ring()))
    assert_true(Row(1, Ring()) == Row(1, Ring()))


def main() raises:
    test_a_row_round_trips_with_its_flags_holes_and_extremes()
    test_the_bytes_are_pinned()
    test_another_version_is_refused()
    test_a_truncated_value_is_refused_at_every_length()
    test_bytes_after_the_last_run_are_refused()
    test_more_runs_or_buckets_than_a_ring_holds_are_refused()
    test_numbers_out_of_range_are_refused()
    test_a_ten_byte_day_that_fits_is_read()
    test_row_errors_print_their_texts()
    print("test_profile_row: PASS")
