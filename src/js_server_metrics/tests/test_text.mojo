# =============================================================================
# test_text.mojo: the pieces every family is written from (js_server_metrics.text).
#
# Ported from crates/js-lease-server/src/metrics/tests.rs
# (`a_label_value_escapes_backslash_quote_and_line_feed`) and
# telemetry_tests.rs (`the_sum_of_a_ratio_histogram_is_written_as_an_exact_decimal`),
# and new: the seconds text of a duration, which is what `Duration::as_secs_f64`
# writes.
# =============================================================================

from std.testing import assert_equal

from js_server_metrics import (
    counter,
    decimal,
    family,
    label,
    pair,
    sample,
    seconds_ns,
    seconds_parts,
    seconds_us,
)


def test_a_label_value_escapes_backslash_quote_and_line_feed() raises:
    """A label value escapes the three bytes the format gives a meaning and
    keeps every other, UTF-8 included."""
    assert_equal(label('a"b\\c\nd é-1'), 'a\\"b\\\\c\\nd é-1')
    assert_equal(pair("host", 'a"b'), 'host="a\\"b"')


def test_a_duration_is_written_as_the_seconds_rust_writes() raises:
    """A duration is written as the shortest decimal of its seconds: no
    exponent, no `.0`, and the sum of the two Float64 terms."""
    assert_equal(seconds_ns(0), "0")
    assert_equal(seconds_ns(90_064_000_000), "90.064")
    assert_equal(seconds_ns(5_000_000), "0.005")
    assert_equal(seconds_ns(3_000_000_000), "3")
    assert_equal(seconds_ns(1_500_000_000), "1.5")
    assert_equal(seconds_us(1), "0.000001")
    assert_equal(seconds_us(86_403_001_000), "86403.001")
    assert_equal(seconds_us(3_080_000), "3.08")
    assert_equal(seconds_parts(1_800_000_123, 450_000_000), "1800000123.45")
    assert_equal(seconds_parts(3, 750_000_000), "3.75")


def test_the_sum_of_a_ratio_histogram_is_written_as_an_exact_decimal() raises:
    """A ratio in thousandths is written as an exact decimal: 0 as `0`, 1000
    as `1`, 2500 as `2.5`, 1 as `0.001`, 1250 as `1.25` and 12000 as `12`."""
    assert_equal(decimal(0), "0")
    assert_equal(decimal(1000), "1")
    assert_equal(decimal(2500), "2.5")
    assert_equal(decimal(1), "0.001")
    assert_equal(decimal(1250), "1.25")
    assert_equal(decimal(12_000), "12")
    assert_equal(decimal(10_500), "10.5")
    assert_equal(decimal(10_502), "10.502")
    assert_equal(decimal(250), "0.25")


def test_a_family_is_its_header_then_its_samples() raises:
    """A family is its HELP line as given, its TYPE line and its samples; a
    counter with no label is one sample."""
    var out = String()
    family(out, "js_x", "gauge", "Some help.")
    assert_equal(out, "# HELP js_x Some help.\n# TYPE js_x gauge\n")
    sample(out, "js_x", 'a="1",b="2"', "7")
    assert_equal(
        out, "# HELP js_x Some help.\n# TYPE js_x gauge\njs_x{a=\"1\",b=\"2\"} 7\n"
    )
    var count = String()
    counter(count, "js_y_total", "Counts.", 5)
    assert_equal(
        count, "# HELP js_y_total Counts.\n# TYPE js_y_total counter\njs_y_total 5\n"
    )


def main() raises:
    test_a_label_value_escapes_backslash_quote_and_line_feed()
    test_a_duration_is_written_as_the_seconds_rust_writes()
    test_the_sum_of_a_ratio_histogram_is_written_as_an_exact_decimal()
    test_a_family_is_its_header_then_its_samples()
    print("test_text: PASS")
