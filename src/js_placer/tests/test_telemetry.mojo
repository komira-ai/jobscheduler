# Ported from crates/js-sched-placer/src/telemetry_tests.rs
#
# Not ported (they build `Engine` or `SchedPlacer`, which the Mojo `js_sched` has
# no Scheduler for): an_engine_with_no_host_reads_as_nothing,
# a_host_up_with_readings_shows_its_capacity_and_its_load_and_a_host_with_no_worker_is_absent
# and the_placer_gives_the_telemetry_of_its_engine.

from std.testing import assert_equal, assert_true

from js_placer.telemetry import RatioHistogram, fit_bounds_permille


# Behaviour: an observation exactly at a bound is in that bound's bucket, one thousandth above
# it in the next, 0 in the first and one above the last bound in the last bucket (the one
# past the nine bounds); each is counted once, and the sum is the sum of the observations.
# Catches a bound that is exclusive, and a value placed a bucket off.
def test_an_observation_is_in_the_bucket_of_the_first_bound_it_does_not_pass() raises:
    var bounds = fit_bounds_permille()
    for index in range(len(bounds)):
        var bound = bounds[index]
        var exact = RatioHistogram()
        exact.observe(bound)
        assert_equal(exact.counts[index], UInt64(1), "at " + String(bound))
        assert_equal(exact.count(), UInt64(1), "at " + String(bound))
        var above = RatioHistogram()
        above.observe(bound + 1)
        assert_equal(above.counts[index + 1], UInt64(1), "above " + String(bound))
        assert_equal(above.count(), UInt64(1), "above " + String(bound))
    var ratios = RatioHistogram()
    ratios.observe(0)
    ratios.observe(5000)
    ratios.observe(5001)
    var expected = List[UInt64]()
    for value in [1, 0, 0, 0, 0, 0, 0, 0, 1, 1]:
        expected.append(UInt64(value))
    assert_true(ratios.counts == expected)
    assert_equal(ratios.count(), UInt64(3))
    assert_equal(ratios.sum_permille, UInt64(10_001))


# Behaviour: the sum stops at `u64::MAX` and the count goes on. Catches a sum that wraps to a
# small one.
def test_the_sum_of_a_histogram_stops_at_the_largest_number() raises:
    var ratios = RatioHistogram()
    ratios.observe(UInt64.MAX)
    ratios.observe(7)
    assert_equal(ratios.sum_permille, UInt64.MAX)
    assert_equal(ratios.counts[9], UInt64(1))
    assert_equal(ratios.count(), UInt64(2))


def main() raises:
    test_an_observation_is_in_the_bucket_of_the_first_bound_it_does_not_pass()
    test_the_sum_of_a_histogram_stops_at_the_largest_number()
    print("test_telemetry: PASS")
