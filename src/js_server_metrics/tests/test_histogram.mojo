# =============================================================================
# test_histogram.mojo: a histogram of durations over fixed buckets
# (js_server_metrics.histogram).
#
# Ported from crates/js-lease-server/src/metrics/tests.rs
# (`a_duration_on_a_bound_falls_in_its_bucket_and_one_past_the_last_only_in_inf`);
# new: the bounds of each family and the text of a histogram, with and without
# a label.
# =============================================================================

from std.testing import assert_equal

from js_server_metrics import (
    Bound,
    Histogram,
    job_pass_bounds,
    job_start_bounds,
    queue_wait_bounds,
    request_bounds,
    submit_phase_bounds,
)


def _les(bounds: List[Bound]) -> String:
    var out = String()
    for i in range(len(bounds)):
        if i > 0:
            out += " "
        out += bounds[i].le
    return out^


def test_a_duration_on_a_bound_falls_in_its_bucket_and_one_past_the_last_only_in_inf() raises:
    """A value on a bound is in that bound's bucket, one just over it in the
    next, one over the last only in `+Inf`; the buckets are written
    cumulative and the sum is exact."""
    var histogram = Histogram(queue_wait_bounds())
    histogram.observe(1_000_000_000)
    histogram.observe(1_001_000_000)
    histogram.observe(86_401_000_000_000)
    assert_equal(histogram.count(), 3)
    assert_equal(histogram.sum_micros, 86_403_001_000)
    var out = String()
    histogram.write(out, "js_w", "Help.")
    assert_equal(
        out,
        "# HELP js_w Help.\n# TYPE js_w histogram\n"
        + 'js_w_bucket{le="1"} 1\n'
        + 'js_w_bucket{le="5"} 2\n'
        + 'js_w_bucket{le="30"} 2\n'
        + 'js_w_bucket{le="60"} 2\n'
        + 'js_w_bucket{le="300"} 2\n'
        + 'js_w_bucket{le="900"} 2\n'
        + 'js_w_bucket{le="3600"} 2\n'
        + 'js_w_bucket{le="14400"} 2\n'
        + 'js_w_bucket{le="86400"} 2\n'
        + 'js_w_bucket{le="+Inf"} 3\n'
        + "js_w_sum 86403.001\njs_w_count 3\n",
    )


def test_a_series_is_written_under_its_label() raises:
    """A series of a labelled family has the label before `le` in each bucket
    and on its sum and count."""
    var histogram = Histogram(job_pass_bounds())
    histogram.observe(3_000_000)
    var out = String()
    histogram.write_series(out, "js_p", "pass", "always")
    assert_equal(
        out,
        'js_p_bucket{pass="always",le="0.001"} 0\n'
        + 'js_p_bucket{pass="always",le="0.005"} 1\n'
        + 'js_p_bucket{pass="always",le="0.01"} 1\n'
        + 'js_p_bucket{pass="always",le="0.05"} 1\n'
        + 'js_p_bucket{pass="always",le="0.1"} 1\n'
        + 'js_p_bucket{pass="always",le="0.5"} 1\n'
        + 'js_p_bucket{pass="always",le="1"} 1\n'
        + 'js_p_bucket{pass="always",le="5"} 1\n'
        + 'js_p_bucket{pass="always",le="+Inf"} 1\n'
        + 'js_p_sum{pass="always"} 0.003\n'
        + 'js_p_count{pass="always"} 1\n',
    )


def test_a_sum_in_microseconds_truncates_and_stops_at_the_largest_count() raises:
    """An observation adds its whole microseconds, so 1999 ns adds 1, and the
    sum stops at the largest count instead of wrapping."""
    var histogram = Histogram(request_bounds())
    histogram.observe(1999)
    assert_equal(histogram.sum_micros, 1)
    for _ in range(1100):
        histogram.observe(UInt64.MAX)
    assert_equal(histogram.sum_micros, UInt64.MAX)
    assert_equal(histogram.counts[len(histogram.counts) - 1], 1100)


def test_the_bounds_of_each_family_are_the_rust_bounds() raises:
    """The `le` text of each bounds list is the Rust list's, and each bound is
    the duration its text says."""
    assert_equal(_les(queue_wait_bounds()), "1 5 30 60 300 900 3600 14400 86400")
    assert_equal(_les(job_pass_bounds()), "0.001 0.005 0.01 0.05 0.1 0.5 1 5")
    assert_equal(
        _les(submit_phase_bounds()),
        "0.0001 0.00025 0.0005 0.001 0.0025 0.005 0.01 0.025 0.05 0.1 0.25 1",
    )
    assert_equal(_les(job_start_bounds()), "0.05 0.1 0.25 0.5 1 2.5 5 10 30 60")
    assert_equal(
        _les(request_bounds()),
        "0.001 0.0025 0.005 0.01 0.025 0.05 0.1 0.25 0.5 1 2.5 5 10",
    )
    assert_equal(submit_phase_bounds()[1].upto_ns, 250_000)
    assert_equal(request_bounds()[1].upto_ns, 2_500_000)
    assert_equal(queue_wait_bounds()[8].upto_ns, 86_400_000_000_000)


def main() raises:
    test_a_duration_on_a_bound_falls_in_its_bucket_and_one_past_the_last_only_in_inf()
    test_a_series_is_written_under_its_label()
    test_a_sum_in_microseconds_truncates_and_stops_at_the_largest_count()
    test_the_bounds_of_each_family_are_the_rust_bounds()
    print("test_histogram: PASS")
