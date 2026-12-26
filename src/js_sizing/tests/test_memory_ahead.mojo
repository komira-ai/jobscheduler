# =============================================================================
# test_memory_ahead.mojo: what a running job is charged as still to hold at each
# slot ahead of it (`MemoryCurve.ahead`): the 90th percentile by run, at each
# slot, of what the kept runs that reached its own slot held there.
#
# The ported tests of crates/js-sizing/src/tests/memory_ahead.rs:
# a_job_whose_runs_peak_late_is_charged_its_peak_only_where_they_held_it,
# a_job_is_charged_by_the_runs_that_reached_its_age and
# the_tail_the_flat_booking_and_a_job_past_its_runs.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sizing import (
    GIB,
    HALF_LIFE_MS,
    MEMORY_SLOTS,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Profile,
    RunSeries,
    TAIL_SLOT,
    TailSpans,
)

# When the runs of these tests end, and when every profile is read: each run
# weighs the same.
comptime E: UInt64 = 10 * HALF_LIFE_MS


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _series(*parts: Int) -> List[UInt32]:
    """The seconds as the parts `seconds, MiB` in order, flattened."""
    var out = List[UInt32]()
    var i = 0
    while i + 1 < len(parts):
        for _ in range(parts[i]):
            out.append(UInt32(parts[i + 1]))
        i += 2
    return out^


def _margined(mib: UInt64) -> UInt64:
    """`mib` with the margin of the flat memory booking, in bytes: `1.2 x mib +
    128 MiB`."""
    return (mib + (mib + 4) // 5 + 128) * MIB


def _learn(mut p: Profile, points: List[UInt32], n: Int):
    """`n` clean runs of `points` ending at `E`."""
    for _ in range(n):
        _ = p.check_and_learn(_pts(points), E, True)


def _curve(p: Profile) -> MemoryCurve:
    """The curve of `p` for a class booked flat at 4 GiB, from its first kept
    run."""
    var found = MemoryCurve.from_first_run(p, TailSpans(), 4 * GIB, E)
    return found.take()


def _slots(n: Int, value: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(n):
        out.append(value)
    return out^


def _cat(*parts: List[UInt64]) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _same(a: List[UInt64], b: List[UInt64]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def test_a_job_whose_runs_peak_late_is_charged_its_peak_only_where_they_held_it() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, _series(10, 1000, 10, 3000), 24)
    var c = _curve(p)
    var young = _cat(
        _slots(5, _margined(1000)),
        _slots(5, _margined(3000)),
        _slots(MEMORY_SLOTS - 10, 0),
    )
    assert_true(_same(c.ahead(0), young))
    var older = _cat(_slots(4, _margined(3000)), _slots(MEMORY_SLOTS - 4, 0))
    assert_true(_same(c.ahead(12000), older))
    var ages = List[UInt64]()
    ages.append(0)
    ages.append(4000)
    ages.append(12000)
    ages.append(18000)
    for a in range(len(ages)):
        var most = c.remaining_max(ages[a])
        var row = c.ahead(ages[a])
        for i in range(len(row)):
            assert_true(row[i] <= most)


def test_a_job_is_charged_by_the_runs_that_reached_its_age() raises:
    var short = _series(10, 2000)
    var long = _series(10, 2000, 20, 3000)
    var p = Profile(MEMORY_UNIT)
    _learn(p, short, 22)
    _learn(p, long, 2)
    var c = _curve(p)
    var young = _cat(_slots(5, _margined(2000)), _slots(MEMORY_SLOTS - 5, 0))
    assert_true(_same(c.ahead(0), young))
    var older = _cat(_slots(9, _margined(3000)), _slots(MEMORY_SLOTS - 9, 0))
    assert_true(_same(c.ahead(12000), older))


def test_the_tail_the_flat_booking_and_a_job_past_its_runs() raises:
    var long = _series(60, 1000, 10, 5000, 58, 1000, 12, 2000)
    var p = Profile(MEMORY_UNIT)
    _learn(p, long, 24)
    var c = _curve(p)
    var young = c.ahead(0)
    assert_equal(young[0], _margined(1000))
    # 5000 MiB is above the 4 GiB flat booking.
    assert_equal(young[30], 4 * GIB)
    assert_equal(young[TAIL_SLOT], _margined(2000))
    var tail = _cat(_slots(15, _margined(2000)), _slots(MEMORY_SLOTS - 15, 0))
    assert_true(_same(c.ahead(130000), tail))
    var shorter = Profile(MEMORY_UNIT)
    _learn(shorter, _series(10, 1000), 24)
    assert_true(_same(_curve(shorter).ahead(20000), _slots(MEMORY_SLOTS, 4 * GIB)))


def main() raises:
    test_a_job_whose_runs_peak_late_is_charged_its_peak_only_where_they_held_it()
    test_a_job_is_charged_by_the_runs_that_reached_its_age()
    test_the_tail_the_flat_booking_and_a_job_past_its_runs()
    print("test_memory_ahead: PASS")
