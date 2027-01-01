# =============================================================================
# test_limits.mojo: the time rules of the job pass as one value (`JobLimits`),
# their defaults and their conversion from the farm's configuration.
#
# New tests: the Rust `JobLimits` is a plain record whose tests are those of
# the rules that read it (`job_expiry_tests.rs`); the conversion from
# `js_config`'s limits, which Rust makes from a pool's settings, is checked
# here.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.config import JobLimits as ConfigJobLimits

from js_server_passes.limits import DEFAULT_SILENCE_LIMIT_NS, JobLimits


def test_the_defaults_are_an_hour_fifteen_minutes_eight_sixty_seconds_and_thirty_minutes() raises:
    """The limits of a pool that sets none: a queue wait of one hour, a start
    timeout of fifteen minutes, eight capacity requeues, a capacity bar of
    sixty seconds, a silence limit of thirty minutes and an orphan ended after
    thirty days."""
    var limits = JobLimits.default()
    assert_equal(limits.max_queue_wait_ns, UInt64(3_600_000_000_000))
    assert_equal(limits.start_timeout_ns, UInt64(900_000_000_000))
    assert_equal(limits.capacity_requeues, 8)
    assert_equal(limits.capacity_refusal_bar_ns, UInt64(60_000_000_000))
    assert_equal(limits.silence_limit_ns, DEFAULT_SILENCE_LIMIT_NS)
    assert_equal(DEFAULT_SILENCE_LIMIT_NS, UInt64(1_800_000_000_000))
    assert_equal(limits.orphan_after_ns, UInt64(2_592_000_000_000_000))


def test_the_configuration_default_converts_to_the_default_limits() raises:
    """The configuration's own default, in milliseconds, is the default limits
    in nanoseconds."""
    assert_true(JobLimits.of(ConfigJobLimits.default()) == JobLimits.default())


def test_the_configuration_converts_each_limit_in_milliseconds_to_nanoseconds() raises:
    """Each limit of the configuration is the same limit in nanoseconds; the
    requeue count is carried as it is."""
    var made = JobLimits.of(
        ConfigJobLimits(
            UInt64(1), UInt64(2), UInt64(3), UInt64(4), UInt64(5), UInt64(6)
        )
    )
    assert_equal(made.max_queue_wait_ns, UInt64(1_000_000))
    assert_equal(made.start_timeout_ns, UInt64(2_000_000))
    assert_equal(made.capacity_requeues, 3)
    assert_equal(made.capacity_refusal_bar_ns, UInt64(4_000_000))
    assert_equal(made.silence_limit_ns, UInt64(5_000_000))
    assert_equal(made.orphan_after_ns, UInt64(6_000_000))


def test_a_configuration_beyond_what_nanoseconds_hold_saturates() raises:
    """A limit whose milliseconds do not fit nanoseconds is the largest
    duration, and a requeue count beyond `Int` is the largest count, not a
    wrapped one."""
    var made = JobLimits.of(
        ConfigJobLimits(
            UInt64.MAX,
            UInt64.MAX // 1_000_000 + 1,
            UInt64.MAX,
            UInt64.MAX // 1_000_000,
            UInt64(0),
            UInt64(1),
        )
    )
    assert_equal(made.max_queue_wait_ns, UInt64.MAX)
    assert_equal(made.start_timeout_ns, UInt64.MAX)
    assert_equal(made.capacity_requeues, Int.MAX)
    assert_equal(
        made.capacity_refusal_bar_ns, (UInt64.MAX // 1_000_000) * 1_000_000
    )
    assert_equal(made.silence_limit_ns, UInt64(0))
    assert_equal(made.orphan_after_ns, UInt64(1_000_000))


def test_the_servers_silence_limit_and_orphan_wait_replace_the_defaults() raises:
    """`with_silence_limit` and `with_orphan_after` change that one limit and
    leave the rest, and the value they were called on."""
    var base = JobLimits.default()
    var silent = base.with_silence_limit(UInt64(600_000_000_000))
    assert_equal(silent.silence_limit_ns, UInt64(600_000_000_000))
    assert_equal(silent.orphan_after_ns, base.orphan_after_ns)
    assert_equal(silent.max_queue_wait_ns, base.max_queue_wait_ns)
    assert_equal(base.silence_limit_ns, DEFAULT_SILENCE_LIMIT_NS)
    var walled = base.with_orphan_after(UInt64(86_400_000_000_000))
    assert_equal(walled.orphan_after_ns, UInt64(86_400_000_000_000))
    assert_equal(walled.silence_limit_ns, base.silence_limit_ns)
    assert_false(silent == base)
    assert_false(walled == base)
    assert_false(silent == walled)


def test_limits_are_equal_only_when_every_limit_is() raises:
    """A change of any one field makes two limits unequal."""
    var base = JobLimits.default()
    var same = JobLimits.default()
    assert_true(base == same)
    same.max_queue_wait_ns += 1
    assert_false(base == same)
    same = JobLimits.default()
    same.start_timeout_ns += 1
    assert_false(base == same)
    same = JobLimits.default()
    same.capacity_requeues += 1
    assert_false(base == same)
    same = JobLimits.default()
    same.capacity_refusal_bar_ns += 1
    assert_false(base == same)
    same = JobLimits.default()
    same.silence_limit_ns += 1
    assert_false(base == same)
    same = JobLimits.default()
    same.orphan_after_ns += 1
    assert_false(base == same)


def test_limits_write_as_their_fields() raises:
    """The limits are written as every field and its value."""
    assert_equal(
        String(JobLimits.default()),
        String("JobLimits { max_queue_wait_ns: 3600000000000, ")
        + "start_timeout_ns: 900000000000, capacity_requeues: 8, "
        + "capacity_refusal_bar_ns: 60000000000, "
        + "silence_limit_ns: 1800000000000, "
        + "orphan_after_ns: 2592000000000000 }",
    )


def main() raises:
    test_the_defaults_are_an_hour_fifteen_minutes_eight_sixty_seconds_and_thirty_minutes()
    test_the_configuration_default_converts_to_the_default_limits()
    test_the_configuration_converts_each_limit_in_milliseconds_to_nanoseconds()
    test_a_configuration_beyond_what_nanoseconds_hold_saturates()
    test_the_servers_silence_limit_and_orphan_wait_replace_the_defaults()
    test_limits_are_equal_only_when_every_limit_is()
    test_limits_write_as_their_fields()
    print("test_limits: PASS")
