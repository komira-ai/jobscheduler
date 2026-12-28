# =============================================================================
# test_varint.mojo: the strict base-128 numbers of a stored profile row.
#
# Not a port of a Rust test: Rust reads them inside `codec::decode` and its tests
# reach them through a row (`numbers_out_of_range_are_refused`, ported in
# test_profile_row). These tests read the reader directly, so the cases of each
# bound are named.
#
# Catches: a tenth byte that carries bits past the 64th wrapping silently, ten
# bytes that all carry on, a number cut short read as a smaller one, and a read
# after a fault changing what the fault was.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_usage._varint import (
    ByteReader,
    READ_OK,
    READ_RANGE,
    READ_TRUNCATED,
    put_varint,
)


def _u8(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _u64(*values: Int) -> List[UInt64]:
    """`values` as 64-bit numbers."""
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(UInt64(values[i]))
    return out^


def _ints(*values: Int) -> List[Int]:
    """`values` as a list."""
    var out = List[Int]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _bytes_of(value: UInt64) -> List[UInt8]:
    var out = List[UInt8]()
    put_varint(out, value)
    return out^


def test_numbers_round_trip_with_the_shortest_bytes() raises:
    var values = _u64(0, 1, 127, 128, 300, 16384)
    values.append(UInt64(1) << 32)
    values.append(UInt64.MAX)
    var widths = _ints(1, 1, 1, 2, 2, 3, 5, 10)
    for i in range(len(values)):
        var bytes = _bytes_of(values[i])
        assert_equal(len(bytes), widths[i])
        var reader = ByteReader(bytes^)
        assert_equal(reader.varint(), values[i])
        assert_equal(reader.fault, READ_OK)
        assert_equal(reader.left(), 0)


def test_a_number_cut_short_is_truncated() raises:
    var reader = ByteReader(_u8(0x80, 0x80))
    assert_equal(reader.varint(), UInt64(0))
    assert_equal(reader.fault, READ_TRUNCATED)
    var empty = ByteReader(List[UInt8]())
    assert_equal(empty.byte(), UInt8(0))
    assert_equal(empty.fault, READ_TRUNCATED)


def test_a_number_past_64_bits_is_out_of_range() raises:
    var tenth = ByteReader(
        _u8(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02)
    )
    assert_equal(tenth.varint(), UInt64(0))
    assert_equal(tenth.fault, READ_RANGE)
    var eleven = ByteReader(
        _u8(
            0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00
        )
    )
    assert_equal(eleven.varint(), UInt64(0))
    assert_equal(eleven.fault, READ_RANGE)


def test_the_first_fault_stays_and_later_reads_give_zero() raises:
    var reader = ByteReader(_u8(0x80))
    _ = reader.varint()
    assert_equal(reader.fault, READ_TRUNCATED)
    assert_equal(reader.byte(), UInt8(0))
    assert_equal(reader.varint(), UInt64(0))
    assert_equal(reader.fault, READ_TRUNCATED)
    var again = ByteReader(
        _u8(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F)
    )
    _ = again.varint()
    assert_equal(again.fault, READ_RANGE)
    _ = again.varint()
    assert_equal(again.fault, READ_RANGE)
    assert_true(again.left() >= 0)


def main() raises:
    test_numbers_round_trip_with_the_shortest_bytes()
    test_a_number_cut_short_is_truncated()
    test_a_number_past_64_bits_is_out_of_range()
    test_the_first_fault_stays_and_later_reads_give_zero()
    print("test_varint: PASS")
