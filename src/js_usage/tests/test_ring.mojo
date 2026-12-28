# =============================================================================
# test_ring.mojo: the ring of a key's last runs and the run a series makes.
#
# The port of the tests of crates/js-usage/src/ring.rs:
# the_33rd_run_evicts_the_oldest, bucket_63_holds_the_maximum_of_every_later_minute,
# a_run_under_a_minute_is_one_bucket, more_than_a_fifth_missing_is_refused,
# a_run_with_no_minute_is_empty, a_minute_given_twice_keeps_the_larger_values
# and a_huge_minute_index_is_refused_not_overflowed.
#
# Catches: a ring that keeps the newest run out, or keeps 33; minutes past 63
# dropped or averaged; a run under a minute refused or given more than one
# bucket; the missing-minutes rule off by one; a minute given twice taking the
# first value; a minute index near `UInt32.MAX` overflowing the expected count.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_usage import (
    Admitted,
    BUCKETS,
    Bucket,
    RING_RUNS,
    Ring,
    Run,
    RunMinute,
    RunSeries,
)
from js_usage.testkit import series


def _pairs(*values: Int) -> List[Tuple[UInt32, UInt64]]:
    """The (cores, working set) pairs of `values`, two numbers to a pair."""
    var out = List[Tuple[UInt32, UInt64]]()
    var i = 0
    while i < len(values):
        out.append((UInt32(values[i]), UInt64(values[i + 1])))
        i += 2
    return out^


def _bucket(cores: UInt32, ws: UInt64) -> Optional[Bucket]:
    return Optional[Bucket](Bucket(cores_milli=cores, ws_bytes=ws))


def _sparse(present: List[Int]) -> RunSeries:
    """A run with the minutes `present`, each 1 core and 1 byte."""
    var minutes = List[RunMinute]()
    for i in range(len(present)):
        minutes.append(
            RunMinute(minute=UInt32(present[i]), cores_milli=1, ws_bytes=1)
        )
    return RunSeries(minutes=minutes^, flags=0)


def _ints(*values: Int) -> List[Int]:
    var out = List[Int]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _refusal(s: RunSeries) -> Optional[Admitted]:
    """Why `s` makes no run, or empty when it makes one."""
    try:
        _ = Run.from_series(s)
    except e:
        return Optional[Admitted](e)
    return Optional[Admitted]()


def test_the_33rd_run_evicts_the_oldest() raises:  # (ported)
    var ring = Ring()
    assert_true(ring.is_empty())
    for i in range(33):
        assert_true(ring.push(series(_pairs(i, 0))) == Admitted.Yes)
    assert_equal(len(ring), RING_RUNS)
    assert_equal(ring.run_at(0).buckets[0].value().cores_milli, UInt32(1))
    assert_equal(
        ring.run_at(len(ring) - 1).buckets[0].value().cores_milli, UInt32(32)
    )
    var runs = ring.runs()
    assert_equal(len(runs), RING_RUNS)
    assert_equal(runs[0].buckets[0].value().cores_milli, UInt32(1))


def test_bucket_63_holds_the_maximum_of_every_later_minute() raises:  # (ported)
    var minutes = List[Tuple[UInt32, UInt64]]()
    for _ in range(90):
        minutes.append((UInt32(100), UInt64(1)))
    minutes[63] = (UInt32(300), UInt64(5))
    minutes[80] = (UInt32(700), UInt64(2))
    minutes[89] = (UInt32(200), UInt64(9))
    var run = Run.from_series(series(minutes))
    assert_equal(len(run.buckets), BUCKETS)
    assert_true(run.buckets[62].value() == Bucket(100, 1))
    assert_true(run.buckets[63].value() == Bucket(700, 9))
    assert_equal(run.wall_minutes, UInt32(90))


def test_a_run_under_a_minute_is_one_bucket() raises:  # (ported)
    var run = Run.from_series(series(_pairs(250, 1000)))
    assert_equal(len(run.buckets), 1)
    assert_true(run.buckets[0].value() == Bucket(250, 1000))
    assert_equal(run.wall_minutes, UInt32(1))


def test_more_than_a_fifth_missing_is_refused() raises:  # (ported)
    # Minutes 0..=9 are expected: 8 present is a fifth missing, which enters.
    var fifth = Run.from_series(_sparse(_ints(0, 1, 2, 3, 4, 5, 6, 9)))
    assert_false(Bool(fifth.buckets[7]))
    assert_true(Bool(fifth.buckets[6]))
    var missing = _refusal(_sparse(_ints(0, 1, 2, 3, 4, 5, 9)))
    assert_true(Bool(missing) and missing.value() == Admitted.MissingMinutes)
    # Duplicates do not make up for missing minutes.
    var repeated = _refusal(_sparse(_ints(0, 0, 0, 0, 0, 0, 0, 0, 0, 9)))
    assert_true(
        Bool(repeated) and repeated.value() == Admitted.MissingMinutes
    )
    var ring = Ring()
    assert_true(ring.push(_sparse(_ints(0, 9))) == Admitted.MissingMinutes)
    assert_true(ring.is_empty())


def test_a_run_with_no_minute_is_empty() raises:  # (ported)
    var ring = Ring()
    assert_true(ring.push(RunSeries.default()) == Admitted.Empty)
    assert_true(ring.is_empty())


def test_a_minute_given_twice_keeps_the_larger_values() raises:  # (ported)
    var s = series(_pairs(100, 9))
    s.minutes.append(RunMinute(minute=0, cores_milli=300, ws_bytes=4))
    s.flags = RunSeries.CENSORED | RunSeries.NODE_PRESSURE
    var run = Run.from_series(s)
    assert_equal(len(run.buckets), 1)
    assert_true(run.buckets[0].value() == Bucket(300, 9))
    assert_equal(run.flags, UInt8(3))
    assert_true(run.under_node_pressure())
    assert_false(Run.from_series(series(_pairs(1, 1))).under_node_pressure())


def test_a_huge_minute_index_is_refused_not_overflowed() raises:  # (ported)
    var minutes = List[RunMinute]()
    minutes.append(RunMinute(minute=UInt32.MAX, cores_milli=1, ws_bytes=1))
    var s = RunSeries(minutes=minutes^, flags=0)
    var refused = _refusal(s)
    assert_true(Bool(refused) and refused.value() == Admitted.MissingMinutes)


def test_a_run_and_a_ring_compare_by_what_they_hold() raises:
    """Two runs are equal when their wall minutes, flags and every bucket are,
    holes included; two rings, when their runs are.

    Catches an equality that ignores a hole, a flag or the length."""
    var a = Run.from_series(series(_pairs(1, 1, 2, 2)))
    var b = Run.from_series(series(_pairs(1, 1, 2, 2)))
    assert_true(a == b)
    assert_false(a != b)
    var other = Run.from_series(series(_pairs(1, 1, 3, 2)))
    assert_true(a != other)
    var longer = Run.from_series(series(_pairs(1, 1, 2, 2, 3, 3)))
    assert_true(a != longer)
    var flagged = Run.from_series(series(_pairs(1, 1, 2, 2)))
    flagged.flags = 1
    assert_true(a != flagged)
    var walled = Run.from_series(series(_pairs(1, 1, 2, 2)))
    walled.wall_minutes = 9
    assert_true(a != walled)
    var hole = Run.from_series(series(_pairs(1, 1, 2, 2)))
    hole.buckets[1] = Optional[Bucket]()
    assert_true(a != hole)
    assert_true(hole == hole)
    var one = Ring()
    var two = Ring()
    _ = one.push(series(_pairs(1, 1)))
    _ = two.push(series(_pairs(1, 1)))
    assert_true(one == two)
    _ = two.push(series(_pairs(2, 2)))
    assert_true(one != two)


def test_admitted_prints_its_name() raises:
    """Each outcome of a push writes its own name."""
    assert_equal(String(Admitted.Yes), "Yes")
    assert_equal(String(Admitted.MissingMinutes), "MissingMinutes")
    assert_equal(String(Admitted.Empty), "Empty")
    assert_true(Admitted.Yes != Admitted.Empty)


def main() raises:
    test_the_33rd_run_evicts_the_oldest()
    test_bucket_63_holds_the_maximum_of_every_later_minute()
    test_a_run_under_a_minute_is_one_bucket()
    test_more_than_a_fifth_missing_is_refused()
    test_a_run_with_no_minute_is_empty()
    test_a_minute_given_twice_keeps_the_larger_values()
    test_a_huge_minute_index_is_refused_not_overflowed()
    test_a_run_and_a_ring_compare_by_what_they_hold()
    test_admitted_prints_its_name()
    print("test_ring: PASS")
