# =============================================================================
# test_memory_windows.mojo: the two windows of a class's memory checks and
# their stored form (`StoredMemoryChecks`).
#
# The ported tests of crates/js-sizing/src/tests/memory_windows.rs:
# stored_memory_checks_round_trip,
# a_stored_memory_checks_record_that_is_not_exactly_one_record_does_not_decode
# and a_held_out_window_counts_the_capacity_of_its_pairs_of_flags.
#
# The last Rust test reads the capacity of the window's buffer; the port counts
# two bytes a run the window holds (see memory_checks.mojo), and the test asserts
# that.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CHECK_RUNS,
    HeldOutWindow,
    StoredMemoryChecks,
)


def _b(*values: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _rep(value: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(value)
    return out^


def _cat(*parts: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _decodes(bytes: List[UInt8]) -> Bool:
    return Bool(StoredMemoryChecks.decode(bytes))


def _windows(series: List[Bool], scored_held: List[Bool], scored_under: List[Bool]) -> StoredMemoryChecks:
    """Checks that never ran, and a window that records both flags of each run,
    for a test to fill."""
    var checks = StoredMemoryChecks()
    for i in range(len(series)):
        checks.series.push(series[i])
    for i in range(len(scored_held)):
        checks.scored.push(scored_held[i], scored_under[i])
    return checks^


def _full() -> StoredMemoryChecks:
    """Windows that wrapped past 16 runs, with a mix of set and unset flags in
    each."""
    var series = List[Bool]()
    var held = List[Bool]()
    var under = List[Bool]()
    for n in range(20):
        series.append(n % 3 != 0)
        held.append(n % 2 == 0)
        under.append(n % 5 == 0)
    return _windows(series, held, under)


def test_stored_memory_checks_round_trip() raises:
    var empty = StoredMemoryChecks()
    assert_true(_same(empty.encode(), _b(1, 0, 0)))
    var back = StoredMemoryChecks.decode(_b(1, 0, 0))
    assert_true(Bool(back) and back.value() == empty)

    var full = _full()
    assert_equal(full.series.runs(), 16)
    assert_equal(full.scored.runs(), 16)
    var bytes = full.encode()
    assert_true(_same(bytes, full.encode()))
    assert_equal(len(bytes), 1 + 1 + 16 + 1 + 32)
    var round = StoredMemoryChecks.decode(bytes)
    assert_true(Bool(round) and round.value() == full)

    var series = List[Bool]()
    series.append(True)
    series.append(False)
    var held = List[Bool]()
    var under = List[Bool]()
    held.append(True)
    under.append(False)
    held.append(False)
    under.append(True)
    held.append(True)
    under.append(True)
    held.append(False)
    under.append(False)
    var mixed = _windows(series, held, under)
    assert_true(_same(mixed.encode(), _b(1, 2, 1, 0, 4, 1, 0, 0, 1, 1, 1, 0, 0)))
    var mixed_back = StoredMemoryChecks.decode(mixed.encode())
    assert_true(Bool(mixed_back) and mixed_back.value() == mixed)


def test_a_stored_memory_checks_record_that_is_not_exactly_one_record_does_not_decode() raises:
    var bytes = _full().encode()
    assert_false(_decodes(List[UInt8]()))
    for cut in range(len(bytes)):
        var head = List[UInt8]()
        for i in range(cut):
            head.append(bytes[i])
        assert_false(_decodes(head))
    assert_false(_decodes(_cat(bytes, _b(0))))
    var later = bytes.copy()
    later[0] = 2
    assert_false(_decodes(later))
    assert_false(_decodes(_b(1, 1, 2, 0)))
    assert_false(_decodes(_b(1, 0, 1, 2, 0)))
    assert_false(_decodes(_b(1, 0, 1, 0, 2)))
    assert_false(_decodes(_cat(_b(1, 17), _rep(1, 17), _b(0))))
    assert_false(_decodes(_cat(_b(1, 0, 17), _rep(0, 34))))
    assert_false(_decodes(_b(1, 0x80, 0, 0)))


def test_a_held_out_window_counts_the_capacity_of_its_pairs_of_flags() raises:
    var window = HeldOutWindow()
    assert_equal(window.heap_bytes(), 0)
    window.push(True, False)
    assert_true(window.heap_bytes() >= 2)
    assert_equal(window.heap_bytes() % 2, 0)
    for n in range(30):
        window.push(n % 2 == 0, n % 3 == 0)
    assert_equal(window.runs(), CHECK_RUNS)
    assert_true(window.heap_bytes() >= 2 * CHECK_RUNS)
    assert_equal(window.heap_bytes() % 2, 0)


def main() raises:
    test_stored_memory_checks_round_trip()
    test_a_stored_memory_checks_record_that_is_not_exactly_one_record_does_not_decode()
    test_a_held_out_window_counts_the_capacity_of_its_pairs_of_flags()
    print("test_memory_windows: PASS")
