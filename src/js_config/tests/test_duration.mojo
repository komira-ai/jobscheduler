# =============================================================================
# test_duration.mojo: the duration readers of the server's flags and keys.
#
# The ported cases of `durations_parse_and_the_tick_flag_takes_them`
# (crates/js-lease-server/tests/server/startup.rs),
# `job_retention_defaults_to_seven_days`,
# `job_retention_of_zero_is_refused_naming_the_flag`
# (config/retention.rs), `job_feed_retention_defaults_to_one_hundred_thousand_
# changes`, `job_feed_retention_of_zero_or_a_non_number_is_refused_naming_the_
# flag` (config/feed_retention.rs), `max_job_wall_has_a_named_default`,
# `max_job_wall_reads_days_and_durations` and
# `max_job_wall_of_zero_is_refused_naming_the_flag` (config/job_wall.rs), with
# the exact reason of every refusal and the ends of every range: the largest
# count of each unit that fits a `UInt64` of milliseconds and one past it.
# Durations are milliseconds here, where Rust's are `Duration`s.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.duration import (
    DEFAULT_JOB_ALLOCATION_RETENTION_MS,
    DEFAULT_JOB_FEED_RETENTION,
    DEFAULT_JOB_RETENTION_MS,
    DEFAULT_MAX_JOB_WALL_MS,
    JOB_FEED_RETENTION_MUST,
    JOB_RETENTION_MUST,
    MAX_JOB_WALL_MUST,
    parse_duration,
    parse_job_feed_retention,
    parse_job_retention,
    parse_max_job_wall,
)

comptime ACCEPTED = "accepted"
comptime U64_MAX = UInt64(18446744073709551615)


def _duration_refusal(text: String) -> String:
    """The reason `parse_duration` refuses `text` with; `accepted` when it
    takes it."""
    try:
        _ = parse_duration(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _retention_refusal(text: String) -> String:
    try:
        _ = parse_job_retention(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _feed_refusal(text: String) -> String:
    try:
        _ = parse_job_feed_retention(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _wall_refusal(text: String) -> String:
    try:
        _ = parse_max_job_wall(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _ms(text: String) raises -> UInt64:
    return parse_duration(text)


def _retention(text: String) raises -> UInt64:
    return parse_job_retention(text)


def _wall(text: String) raises -> UInt64:
    return parse_max_job_wall(text)


def _feed(text: String) raises -> UInt64:
    return parse_job_feed_retention(text)


def _not_a_duration(text: String) -> String:
    """The refusal of `parse_duration` for `text`, as Rust writes it."""
    return (
        String('"')
        + text
        + '" is not a positive duration such as 600, 600s, 250ms, 10m or 1h'
    )


# ---------------------------------------------------------------------------
# parse_duration
# ---------------------------------------------------------------------------


def test_a_bare_count_is_seconds_and_each_unit_is_read() raises:
    assert_equal(_ms("90"), UInt64(90000))
    assert_equal(_ms("90s"), UInt64(90000))
    assert_equal(_ms("15m"), UInt64(900000))
    assert_equal(_ms("2h"), UInt64(7200000))
    assert_equal(_ms("1"), UInt64(1000))
    assert_equal(_ms("007"), UInt64(7000))


def test_milliseconds_are_taken_as_they_are() raises:
    assert_equal(_ms("1ms"), UInt64(1))
    assert_equal(_ms("250ms"), UInt64(250))
    assert_equal(_ms("1500ms"), UInt64(1500))
    assert_equal(_ms("90000ms"), UInt64(90000))


def test_text_that_is_not_a_positive_duration_is_refused_in_full() raises:
    var refused = List[String]()
    refused.append("")
    refused.append("0")
    refused.append("0s")
    refused.append("s")
    refused.append("-5")
    refused.append("1.5s")
    refused.append("5d")
    refused.append("0ms")
    refused.append("ms")
    refused.append("1.5ms")
    refused.append("5mss")
    refused.append("18446744073709551615ms0")
    refused.append("18446744073709551615m")
    refused.append("5 s")
    refused.append("99999999999999999999")
    refused.append("18446744073709551615h")
    refused.append("+5")
    refused.append(" 5")
    refused.append("5 ")
    refused.append("5S")
    refused.append("5M")
    refused.append("5H")
    refused.append("5MS")
    refused.append("0m")
    refused.append("0h")
    refused.append("m")
    refused.append("h")
    refused.append("5x")
    for i in range(len(refused)):
        assert_equal(_duration_refusal(refused[i]), _not_a_duration(refused[i]))


def test_the_refusal_quotes_hidden_characters_as_rust_writes_them() raises:
    assert_equal(
        _duration_refusal("5\n"),
        '"5\\n" is not a positive duration such as 600, 600s, 250ms, 10m or 1h',
    )
    assert_equal(
        _duration_refusal('a"b'),
        String('"a\\"b" is not a positive duration such as 600, 600s, 250ms, 10m or')
        + " 1h",
    )


def test_the_largest_count_of_each_unit_that_fits_is_taken_and_one_more_is_not() raises:
    assert_equal(_ms("18446744073709551615ms"), U64_MAX)
    assert_equal(
        _duration_refusal("18446744073709551616ms"),
        _not_a_duration("18446744073709551616ms"),
    )
    assert_equal(_ms("18446744073709551s"), UInt64(18446744073709551000))
    assert_equal(
        _duration_refusal("18446744073709552s"),
        _not_a_duration("18446744073709552s"),
    )
    assert_equal(_ms("18446744073709551"), UInt64(18446744073709551000))
    assert_equal(
        _duration_refusal("18446744073709552"),
        _not_a_duration("18446744073709552"),
    )
    assert_equal(_ms("307445734561825m"), UInt64(18446744073709500000))
    assert_equal(
        _duration_refusal("307445734561826m"),
        _not_a_duration("307445734561826m"),
    )
    assert_equal(_ms("5124095576030h"), UInt64(18446744073708000000))
    assert_equal(
        _duration_refusal("5124095576031h"),
        _not_a_duration("5124095576031h"),
    )


def test_one_millisecond_is_the_least_duration() raises:
    assert_equal(_ms("1ms"), UInt64(1))
    assert_equal(_duration_refusal("0ms"), _not_a_duration("0ms"))


# ---------------------------------------------------------------------------
# parse_job_retention
# ---------------------------------------------------------------------------


def test_job_retention_defaults_to_seven_days() raises:
    assert_equal(_retention("7d"), UInt64(604800000))
    assert_equal(DEFAULT_JOB_RETENTION_MS, UInt64(604800000))
    assert_equal(DEFAULT_JOB_RETENTION_MS, UInt64(7 * 24 * 3600 * 1000))
    assert_equal(_retention("14d"), DEFAULT_JOB_ALLOCATION_RETENTION_MS)
    assert_equal(DEFAULT_JOB_ALLOCATION_RETENTION_MS, UInt64(1209600000))


def test_a_job_retention_is_days_or_a_duration_of_at_least_a_minute() raises:
    assert_equal(_retention("1m"), UInt64(60000))
    assert_equal(_retention("60"), UInt64(60000))
    assert_equal(_retention("60000ms"), UInt64(60000))
    assert_equal(_retention("90m"), UInt64(5400000))
    assert_equal(_retention("36h"), UInt64(129600000))
    assert_equal(_retention("1d"), UInt64(86400000))
    assert_equal(_retention("30d"), UInt64(2592000000))
    assert_equal(_retention("0007d"), UInt64(604800000))


def test_a_job_retention_below_a_minute_or_malformed_is_refused() raises:
    var bad = List[String]()
    bad.append("0")
    bad.append("0d")
    bad.append("0s")
    bad.append("+7d")
    bad.append("-1d")
    bad.append("-7d")
    bad.append("1.5d")
    bad.append("d")
    bad.append("59s")
    bad.append("59999ms")
    bad.append("soon")
    bad.append("7 d")
    bad.append("7D")
    bad.append("18446744073709551615d")
    bad.append("")
    bad.append("7dd")
    bad.append("1 d")
    bad.append("d7")
    for i in range(len(bad)):
        assert_equal(_retention_refusal(bad[i]), String(JOB_RETENTION_MUST))
    assert_equal(
        String(JOB_RETENTION_MUST),
        "must be a duration of at least one minute, such as 7d, 36h or 90m",
    )


def test_the_job_retention_ends_are_one_minute_and_the_largest_millisecond_count() raises:
    assert_equal(_retention_refusal("59999ms"), String(JOB_RETENTION_MUST))
    assert_equal(_retention("60000ms"), UInt64(60000))
    assert_equal(_retention("213503982334d"), UInt64(18446744073657600000))
    assert_equal(_retention_refusal("213503982335d"), String(JOB_RETENTION_MUST))


def test_a_day_count_that_overflows_while_it_is_read_is_refused() raises:
    # Twenty digits that do not fit a u64 before the last digit is read, and
    # a longer count.
    assert_equal(
        _retention_refusal("99999999999999999999d"), String(JOB_RETENTION_MUST)
    )
    assert_equal(
        _retention_refusal("184467440737095516160d"), String(JOB_RETENTION_MUST)
    )
    assert_equal(
        _retention_refusal("1000000000000000000000000d"),
        String(JOB_RETENTION_MUST),
    )


# ---------------------------------------------------------------------------
# parse_job_feed_retention
# ---------------------------------------------------------------------------


def test_job_feed_retention_defaults_to_one_hundred_thousand_changes() raises:
    assert_equal(_feed("100000"), UInt64(100000))
    assert_equal(DEFAULT_JOB_FEED_RETENTION, UInt64(100000))


def test_a_feed_retention_is_a_whole_number_of_at_least_one() raises:
    assert_equal(_feed("1"), UInt64(1))
    assert_equal(_feed("007"), UInt64(7))
    assert_equal(_feed("100000"), UInt64(100000))
    assert_equal(_feed("18446744073709551615"), U64_MAX)


def test_a_feed_retention_of_zero_or_a_non_number_is_refused() raises:
    var bad = List[String]()
    bad.append("0")
    bad.append("000")
    bad.append("+5")
    bad.append("-5")
    bad.append("1.5")
    bad.append("5d")
    bad.append("5 ")
    bad.append(" 5")
    bad.append("many")
    bad.append("")
    bad.append("18446744073709551616")
    for i in range(len(bad)):
        assert_equal(_feed_refusal(bad[i]), String(JOB_FEED_RETENTION_MUST))
    assert_equal(
        String(JOB_FEED_RETENTION_MUST),
        String("must be a whole number of feed changes to keep, at least 1, such as")
        + " 100000",
    )


# ---------------------------------------------------------------------------
# parse_max_job_wall
# ---------------------------------------------------------------------------


def test_max_job_wall_has_a_named_default_of_thirty_days() raises:
    assert_equal(DEFAULT_MAX_JOB_WALL_MS, UInt64(30 * 24 * 3600 * 1000))
    assert_equal(DEFAULT_MAX_JOB_WALL_MS, UInt64(2592000000))
    assert_equal(_wall("30d"), DEFAULT_MAX_JOB_WALL_MS)


def test_max_job_wall_reads_days_and_durations() raises:
    assert_equal(_wall("30d"), UInt64(2592000000))
    assert_equal(_wall("12h"), UInt64(43200000))
    assert_equal(_wall("90m"), UInt64(5400000))
    assert_equal(_wall("3600s"), UInt64(3600000))
    assert_equal(_wall("600"), UInt64(600000))
    assert_equal(_wall("1s"), UInt64(1000))
    assert_equal(_wall("1000ms"), UInt64(1000))
    assert_equal(_wall("1d"), UInt64(86400000))


def test_a_max_job_wall_below_a_second_or_malformed_is_refused() raises:
    var bad = List[String]()
    bad.append("0")
    bad.append("0d")
    bad.append("0s")
    bad.append("-1d")
    bad.append("+1d")
    bad.append("1.5d")
    bad.append("999ms")
    bad.append("soon")
    bad.append("7D")
    bad.append("")
    bad.append("d")
    bad.append("18446744073709551615d")
    for i in range(len(bad)):
        assert_equal(_wall_refusal(bad[i]), String(MAX_JOB_WALL_MUST))
    assert_equal(
        String(MAX_JOB_WALL_MUST),
        "must be a duration of at least one second, such as 30d, 12h or 90m",
    )


def test_the_max_job_wall_ends_are_one_second_and_the_largest_day_count() raises:
    assert_equal(_wall_refusal("999ms"), String(MAX_JOB_WALL_MUST))
    assert_equal(_wall("1000ms"), UInt64(1000))
    assert_equal(_wall("213503982334d"), UInt64(18446744073657600000))
    assert_equal(_wall_refusal("213503982335d"), String(MAX_JOB_WALL_MUST))


def main() raises:
    test_a_bare_count_is_seconds_and_each_unit_is_read()
    test_milliseconds_are_taken_as_they_are()
    test_text_that_is_not_a_positive_duration_is_refused_in_full()
    test_the_refusal_quotes_hidden_characters_as_rust_writes_them()
    test_the_largest_count_of_each_unit_that_fits_is_taken_and_one_more_is_not()
    test_one_millisecond_is_the_least_duration()
    test_job_retention_defaults_to_seven_days()
    test_a_job_retention_is_days_or_a_duration_of_at_least_a_minute()
    test_a_job_retention_below_a_minute_or_malformed_is_refused()
    test_the_job_retention_ends_are_one_minute_and_the_largest_millisecond_count()
    test_a_day_count_that_overflows_while_it_is_read_is_refused()
    test_job_feed_retention_defaults_to_one_hundred_thousand_changes()
    test_a_feed_retention_is_a_whole_number_of_at_least_one()
    test_a_feed_retention_of_zero_or_a_non_number_is_refused()
    test_max_job_wall_has_a_named_default_of_thirty_days()
    test_max_job_wall_reads_days_and_durations()
    test_a_max_job_wall_below_a_second_or_malformed_is_refused()
    test_the_max_job_wall_ends_are_one_second_and_the_largest_day_count()
    print("test_duration: PASS")
