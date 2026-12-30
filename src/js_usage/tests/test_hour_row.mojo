# =============================================================================
# test_hour_row.mojo: the row of one node hour, and the texts of the errors.
#
# The port of crates/js-usage/tests/codec.rs: the_row_bytes_are_fixed,
# a_full_hour_round_trips, a_bad_row_is_refused_for_its_own_reason,
# the_edges_of_an_hour_read and errors_say_what_is_wrong.
#
# Catches: a changed field order, width or endianness (rows written by one build
# unreadable by the next); a swapped field; a reader that forgets the hour; one
# reader check folded into another or dropped; an hour's last minute refused or a
# huge hour overflowing; an error text that goes empty or echoes a value.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreError
from js_usage import CodecError, UsageError
from js_usage.minute import ENTRY_LEN, NodeMinute, ROW_VERSION, decode_hour, encode_hour


def _u8(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _minute(m: UInt64) -> NodeMinute:
    return NodeMinute(
        minute=m,
        cpu_millis=1500,
        ws_max_bytes=0x0102_0304_0506_0708,
        leases=3,
    )


def _rows(*minutes: Int) -> List[NodeMinute]:
    var out = List[NodeMinute]()
    for i in range(len(minutes)):
        out.append(_minute(UInt64(minutes[i])))
    return out^


def _fails_with(hour: UInt64, bytes: List[UInt8], want: CodecError) -> Bool:
    try:
        _ = decode_hour(hour, bytes)
    except e:
        return e == want
    return False


def _prefix(bytes: List[UInt8], n: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(n):
        out.append(bytes[i])
    return out^


def test_the_row_bytes_are_fixed() raises:  # (ported)
    var bytes = encode_hour(_rows(7 * 60 + 5))
    var expect = _u8(
        1, 1,  # version, count
        5,  # minute within the hour
        0xDC, 0x05, 0, 0,  # cpu_millis 1500
        8, 7, 6, 5, 4, 3, 2, 1,  # ws_max_bytes
        3, 0, 0, 0,  # leases
    )
    assert_equal(len(bytes), len(expect))
    for i in range(len(expect)):
        assert_equal(bytes[i], expect[i])
    assert_equal(ROW_VERSION, UInt8(1))
    assert_equal(len(bytes), 2 + ENTRY_LEN)


def test_a_full_hour_round_trips() raises:  # (ported)
    var hour = UInt64(411_000)
    var rows = List[NodeMinute]()
    for i in range(60):
        rows.append(
            NodeMinute(
                minute=hour * 60 + UInt64(i),
                cpu_millis=UInt32.MAX - UInt32(i),
                ws_max_bytes=UInt64.MAX - UInt64(i),
                leases=UInt32(i) * 3,
            )
        )
    var bytes = encode_hour(rows)
    assert_equal(len(bytes), 2 + 60 * ENTRY_LEN)
    var back = decode_hour(hour, bytes)
    assert_equal(len(back), 60)
    for i in range(60):
        assert_true(back[i] == rows[i])


def test_a_bad_row_is_refused_for_its_own_reason() raises:  # (ported)
    var good = encode_hour(_rows(5, 9))
    assert_true(_fails_with(0, List[UInt8](), CodecError.short()))
    assert_true(_fails_with(0, _u8(1), CodecError.short()))
    var wrong = good.copy()
    wrong[0] = 2
    assert_true(_fails_with(0, wrong, CodecError.version(2)))
    assert_true(
        _fails_with(0, _prefix(good, len(good) - 1), CodecError.length())
    )
    var extra = good.copy()
    extra.append(0)
    assert_true(_fails_with(0, extra, CodecError.length()))
    assert_true(_fails_with(0, _u8(1, 0), CodecError.length()))
    var sixty_one = _u8(1, 61)
    for _ in range(2 + 61 * ENTRY_LEN - 2):
        sixty_one.append(0)
    assert_true(_fails_with(0, sixty_one, CodecError.length()))
    var late = good.copy()
    late[2] = 60
    assert_true(_fails_with(0, late, CodecError.minute()))
    var repeated = good.copy()
    repeated[2 + ENTRY_LEN] = repeated[2]
    assert_true(_fails_with(0, repeated, CodecError.order()))
    var descending = good.copy()
    descending[2] = 10
    assert_true(_fails_with(0, descending, CodecError.order()))
    assert_equal(len(decode_hour(0, good)), 2)


def test_the_edges_of_an_hour_read() raises:  # (ported)
    var last = encode_hour(_rows(59))
    assert_equal(decode_hour(0, last)[0].minute, UInt64(59))
    assert_equal(decode_hour(UInt64.MAX, last)[0].minute, UInt64.MAX)


def test_errors_say_what_is_wrong() raises:  # (ported)
    var corrupt = UsageError.corrupt(
        "usage/node/h/0000000001", CodecError.version(9)
    )
    assert_equal(
        String(corrupt),
        "row usage/node/h/0000000001 is corrupt: the row has version 9, which"
        " this build does not read",
    )
    assert_equal(
        String(UsageError.minute_out_of_range(5)),
        "wall minute 5 is past the last one a series can key",
    )
    assert_equal(
        String(UsageError.conflict("k")),
        "row k changed under the writer; another writer is active",
    )
    var store = UsageError.store(StoreError.failed("x"))
    assert_equal(String(store), "state store failure: x")
    assert_true("too short" in String(CodecError.short()))
    assert_true("length" in String(CodecError.length()))
    assert_true("within an hour" in String(CodecError.minute()))
    assert_true("ascend" in String(CodecError.order()))


def test_the_kinds_of_a_usage_error_tell_themselves_apart() raises:
    """Each constructor of a usage error is its own kind and no other, and two
    errors are equal when their kind and payload are.

    Catches a kind test answering for another kind, and an equality that ignores
    the payload."""
    var store = UsageError.store(StoreError.failed("x"))
    var corrupt = UsageError.corrupt("k", CodecError.short())
    var range = UsageError.minute_out_of_range(1)
    var conflict = UsageError.conflict("k")
    assert_true(store.is_store() and not store.is_corrupt())
    assert_true(corrupt.is_corrupt() and not corrupt.is_conflict())
    assert_true(range.is_minute_out_of_range() and not range.is_store())
    assert_true(conflict.is_conflict() and not conflict.is_minute_out_of_range())
    assert_true(range == UsageError.minute_out_of_range(1))
    assert_true(range != UsageError.minute_out_of_range(2))
    assert_true(conflict != UsageError.conflict("j"))
    assert_true(corrupt != UsageError.corrupt("k", CodecError.length()))
    assert_true(store != UsageError.store(StoreError.failed("y")))
    assert_true(store != conflict)
    assert_equal(
        String(CodecError.version(3)),
        "the row has version 3, which this build does not read",
    )


def main() raises:
    test_the_row_bytes_are_fixed()
    test_a_full_hour_round_trips()
    test_a_bad_row_is_refused_for_its_own_reason()
    test_the_edges_of_an_hour_read()
    test_errors_say_what_is_wrong()
    test_the_kinds_of_a_usage_error_tell_themselves_apart()
    print("test_hour_row: PASS")
