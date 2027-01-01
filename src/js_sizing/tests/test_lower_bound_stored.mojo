# =============================================================================
# test_lower_bound_stored.mojo: the stored form of a key's lower bounds: a
# record of its own beside the summary's, which stays the record a build before
# the bounds reads (`encode_bounds`, `Summaries.insert_encoded_bounds`).
#
# The ported tests of crates/js-sizing/src/tests/lower_bound_stored.rs:
# a_bound_leaves_the_summary_record_as_a_build_before_it_writes_it,
# the_bounds_round_trip_through_their_own_record,
# a_key_with_a_floor_takes_its_bounds_back and
# a_bounds_record_that_is_not_exactly_one_is_refused.
#
# Differences from the Rust tests: the record is a `List[UInt8]`; the codec is
# the free functions `encode_summary` and `encode_bounds`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    BOUNDS_LEN,
    Basis,
    Bounds,
    Cfg,
    Day,
    Fallback,
    GIB,
    Instance,
    Key,
    Outcome,
    PlatformClass,
    Run,
    SUMMARY_LEN,
    Shape,
    Summaries,
    Summary,
    checksum,
    encode_bounds,
    encode_summary,
)


comptime DAY = Day(100)


def _bare() -> Key:
    """The bare key of the class these tests feed."""
    return Key(Instance("main"), PlatformClass("linux-x86_64"), Basis.Cgroup, Shape(7), Optional[Cfg]())


def _success(peak: UInt64) -> Run:
    """A success that used `peak`, booked high enough never to have touched its
    limit."""
    var booked = peak
    if booked < 4 * GIB:
        booked = 4 * GIB
    return Run(Outcome.Success, 2000000, peak, booked, None, 0, 0, 0, None, None, False)


def _cancelled(peak: UInt64) -> Run:
    """A cancelled run that held `peak`."""
    var run = _success(peak)
    run.outcome = Outcome.Cancelled
    return run^


def _heavy_kill() -> Run:
    """The kill that sets a 16 GiB floor (booked 4 GiB, ladder retries at 16
    GiB)."""
    var run = _success(0)
    run.outcome = Outcome.OwnLimitKill
    run.peak_memory_bytes = 6 * GIB + GIB // 2
    run.booked_memory_bytes = 4 * GIB
    run.raised_memory_bytes = 16 * GIB
    return run^


def _feed(mut s: Summaries, key: Key, run: Run, times: Int):
    for _ in range(times):
        _ = s.observe(key, run, DAY, Bounds.default())


def _with_cancel() -> Summaries:
    """A history of `_bare()` with three successes of 2 GiB around a cancel at
    24 GiB."""
    var s = Summaries()
    _feed(s, _bare(), _success(2 * GIB), 2)
    _feed(s, _bare(), _cancelled(24 * GIB), 1)
    _feed(s, _bare(), _success(2 * GIB), 1)
    return s^


def _without_cancel() -> Summaries:
    """The same history with the cancel left out."""
    var s = Summaries()
    _feed(s, _bare(), _success(2 * GIB), 3)
    return s^


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _reseal(var bytes: List[UInt8]) -> List[UInt8]:
    """`bytes` with its checksum written again over what it holds."""
    var sum = checksum(bytes, BOUNDS_LEN - 8)
    for i in range(8):
        bytes[BOUNDS_LEN - 8 + i] = UInt8((sum >> UInt64(8 * i)) & 0xFF)
    return bytes^


def _give(mut target: Summaries, bytes: List[UInt8]) -> Optional[Fallback]:
    """Why `target` refused the bounds record `bytes`, None when it took it."""
    try:
        target.insert_encoded_bounds(_bare(), bytes)
    except e:
        return Optional[Fallback](e)
    return None


def _refused(mut target: Summaries, bytes: List[UInt8]) raises:
    """The bounds record is refused as corrupt and the key keeps its bound."""
    var why = _give(target, bytes)
    assert_true(Bool(why) and why.value() == Fallback.Corrupt)
    assert_true(_some(target.memory_lower_bound(_bare(), DAY), 3 * GIB))


# The summary's own record is the one a build before the bounds writes and reads:
# a history with a cancel encodes its summary to the very bytes of the same
# history without it, a version 3 record of the length that build knows. Catches
# the bounds put in the summary's record, which a build before them would read as
# corrupt, starting every key cold.
def test_a_bound_leaves_the_summary_record_as_a_build_before_it_writes_it() raises:
    var with_cancel = _with_cancel()
    var without = _without_cancel()
    var bytes = encode_summary(with_cancel.get(_bare()).value())
    assert_equal(len(bytes), SUMMARY_LEN)
    assert_equal(bytes[0], 3)
    assert_true(_same(bytes, encode_summary(without.get(_bare()).value())))


# The bounds round-trip through their own record: a summary loaded from its
# record has no bound until its bounds record is given back, and then reads the
# 24 GiB it had, and ages it as the summary it came from does (it leaves with the
# 32nd run after it, not before). A summary with no bound has no record. Catches
# bounds lost at a restart and a record that drops the count of the runs that
# gave bounds (the bound would leave too early or too late).
def test_the_bounds_round_trip_through_their_own_record() raises:
    var live = _with_cancel()
    var without = _without_cancel()
    var summary = live.get(_bare()).value().copy()
    var record = encode_bounds(summary).value().copy()
    assert_equal(len(record), BOUNDS_LEN)
    assert_true(_same(record, encode_bounds(summary).value()))
    assert_false(Bool(encode_bounds(without.get(_bare()).value())))

    var restored = Summaries()
    restored.insert_encoded(_bare(), encode_summary(summary))
    assert_false(Bool(restored.memory_lower_bound(_bare(), DAY)))
    restored.insert_encoded_bounds(_bare(), record)
    assert_true(_some(restored.memory_lower_bound(_bare(), DAY), 24 * GIB))
    assert_true(restored.get(_bare()).value() == summary)

    _feed(live, _bare(), _success(GIB), 30)
    _feed(restored, _bare(), _success(GIB), 30)
    assert_true(_some(restored.memory_lower_bound(_bare(), DAY), 24 * GIB))
    _feed(live, _bare(), _success(GIB), 1)
    _feed(restored, _bare(), _success(GIB), 1)
    assert_false(Bool(restored.memory_lower_bound(_bare(), DAY)))
    assert_true(live.get(_bare()).value() == restored.get(_bare()).value())


# A key held in the safety table (it has a floor) takes its bounds back too.
# Catches bounds given back to the main table's keys alone.
def test_a_key_with_a_floor_takes_its_bounds_back() raises:
    var s = Summaries()
    _feed(s, _bare(), _heavy_kill(), 1)
    _feed(s, _bare(), _cancelled(20 * GIB), 1)
    var summary = s.get(_bare()).value().copy()
    assert_true(summary.holds_safety_state())
    var restored = Summaries()
    restored.insert_encoded(_bare(), encode_summary(summary))
    var record = encode_bounds(summary).value().copy()
    restored.insert_encoded_bounds(_bare(), record)
    assert_true(_some(restored.memory_lower_bound(_bare(), DAY), 20 * GIB))


# A bounds record that is not exactly one valid record is refused as corrupt and
# leaves the key's bounds as they were: a record cut short or one byte long, any
# one byte flipped, an unknown version, more runs than a summary may count and a
# ring with no bound, each resealed. A record for a key with no summary held is
# refused as missing. Catches a damaged record read as bounds, and bounds put
# where no summary holds them.
def test_a_bounds_record_that_is_not_exactly_one_is_refused() raises:
    var history = _with_cancel()
    var record = encode_bounds(history.get(_bare()).value()).value().copy()
    var target = Summaries()
    _feed(target, _bare(), _cancelled(3 * GIB), 1)

    _refused(target, List[UInt8](record[: BOUNDS_LEN - 1]))
    var longer = record.copy()
    longer.append(0)
    _refused(target, longer)
    for at in range(BOUNDS_LEN):
        var flipped = record.copy()
        flipped[at] ^= 1
        _refused(target, flipped)
    var version = record.copy()
    version[0] = 2
    _refused(target, _reseal(version^))
    var runs = record.copy()
    for i in range(8):
        runs[1 + i] = 0xFF
    _refused(target, _reseal(runs^))
    var empty = record.copy()
    for i in range(9, BOUNDS_LEN - 8):
        empty[i] = 0
    _refused(target, _reseal(empty^))

    var empty_store = Summaries()
    var why = _give(empty_store, record)
    assert_true(Bool(why) and why.value() == Fallback.Missing)


def main() raises:
    test_a_bound_leaves_the_summary_record_as_a_build_before_it_writes_it()
    test_the_bounds_round_trip_through_their_own_record()
    test_a_key_with_a_floor_takes_its_bounds_back()
    test_a_bounds_record_that_is_not_exactly_one_is_refused()
    print("test_lower_bound_stored: PASS")
