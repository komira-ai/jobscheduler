# =============================================================================
# test_sizes_profile_read.mojo: the equality of `Read`, a series as a result
# records it: two reads are equal only when each of their four parts is.
# Covers the comparisons of js_placer/sizes_profile_read.mojo.
# =============================================================================

from std.testing import assert_false, assert_true

from js_placer.sizes_profile_read import Read


def _points(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _read(granularity_secs: UInt32, points: List[UInt32], run_usec: UInt64, partial: Bool) -> Read:
    return Read(
        granularity_secs=granularity_secs, points=points.copy(), run_usec=run_usec, partial=partial
    )


# Asserts that two reads are equal only when their granularity, run time, partial flag and every
# point are: a read equals a copy of itself and differs from reads that change one part each (the
# granularity, the run time, the partial flag, the number of points, one point), by `==` and
# by `!=`. Catches an equality that ignores one part, such as the granularity or the last point,
# which would take a series learned at another resolution for the one already learned.
def test_a_read_is_equal_to_another_only_when_every_part_is() raises:
    var base = _read(2, _points(1, 2, 3), 6_000_000, False)
    assert_true(base == _read(2, _points(1, 2, 3), 6_000_000, False), "a copy")
    assert_false(base != _read(2, _points(1, 2, 3), 6_000_000, False), "a copy is not unequal")
    assert_false(base == _read(1, _points(1, 2, 3), 6_000_000, False), "granularity")
    assert_false(base == _read(2, _points(1, 2, 3), 5_000_000, False), "run time")
    assert_false(base == _read(2, _points(1, 2, 3), 6_000_000, True), "partial")
    assert_false(base == _read(2, _points(1, 2), 6_000_000, False), "fewer points")
    assert_false(base == _read(2, _points(1, 2, 4), 6_000_000, False), "one point")
    assert_true(base != _read(2, _points(1, 2, 4), 6_000_000, False), "one point is unequal")


def main() raises:
    test_a_read_is_equal_to_another_only_when_every_part_is()
    print("test_sizes_profile_read: PASS")
