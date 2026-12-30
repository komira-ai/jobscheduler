# =============================================================================
# test_limit.mojo: the hello rate limit (js_agent_service.limit).
#
# The port of the limiter's cases of crates/js-lease-server/src/agent_api/
# limit.rs and rate.rs, and of the waits `hello_rate_limit_holds_a_credential
# _not_the_others` (tests/server/agents.rs) asserts. The cases:
#   * a burst of 2 admits two hellos of a credential and holds the third,
#     whose wait is the whole interval (10 s); 3 s later the wait is 7 s, and
#     once the interval passed one more is admitted;
#   * another credential's hellos are not held by the first's;
#   * a bucket that earned back to full is forgotten, and the credential
#     starts again with a full burst;
#   * a second hello at the instant the burst was spent waits the whole
#     interval;
#   * a burst of 0 holds every hello, and an interval of 0 counts as 1 ms;
#   * a wait is whole seconds, rounded up and never 0.
#
# The time is a `ManualClock` the test moves.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_agent_service.limit import HelloLimiter, retry_after
from js_config.config import HelloLimit
from js_registry import Credential
from js_registry.testing import host

comptime _MS = UInt64(1_000_000)


def _who(name: String) -> Credential:
    return Credential.of_host_certificate(host(name))


def test_a_burst_then_one_per_interval() raises:
    """Burst 2, interval 10 s: the third hello waits 10 s, 3 s later 7 s, and
    after the interval one more is admitted."""
    var clock = ManualClock(UInt64(1000) * _MS)
    var limiter = HelloLimiter[ManualClock](HelloLimit(2, 10_000), clock.copy())
    var a = _who("farm-1")
    assert_false(Bool(limiter.admit(a)))
    assert_false(Bool(limiter.admit(a)))
    var held = limiter.admit(a)
    assert_equal(held.value(), UInt64(10_000))
    assert_equal(retry_after(held.value()), UInt64(10))
    clock.advance_ns(UInt64(3000) * _MS)
    var later = limiter.admit(a)
    assert_equal(later.value(), UInt64(7_000))
    assert_equal(retry_after(later.value()), UInt64(7))
    clock.advance_ns(UInt64(7000) * _MS)
    assert_false(Bool(limiter.admit(a)), "one hello was earned back")
    assert_true(Bool(limiter.admit(a)), "and only one")


def test_another_credential_is_not_held() raises:
    """A credential that spent its burst holds no other's hellos."""
    var clock = ManualClock()
    var limiter = HelloLimiter[ManualClock](HelloLimit(1, 10_000), clock.copy())
    assert_false(Bool(limiter.admit(_who("farm-1"))))
    assert_true(Bool(limiter.admit(_who("farm-1"))))
    assert_false(Bool(limiter.admit(_who("farm-2"))))
    assert_equal(limiter.held(), 2)


def test_a_full_bucket_is_forgotten() raises:
    """A bucket that earned back to full is dropped at the next hello of any
    credential; the credential then starts with a full burst again."""
    var clock = ManualClock()
    var limiter = HelloLimiter[ManualClock](HelloLimit(2, 1000), clock.copy())
    assert_false(Bool(limiter.admit(_who("farm-1"))))
    assert_false(Bool(limiter.admit(_who("farm-2"))))
    assert_equal(limiter.held(), 2)
    clock.advance_ns(UInt64(1000) * _MS)
    assert_false(Bool(limiter.admit(_who("farm-2"))))
    assert_equal(limiter.held(), 1, "farm-1's bucket is full again, and forgotten")
    assert_false(Bool(limiter.admit(_who("farm-1"))))
    assert_false(Bool(limiter.admit(_who("farm-1"))))
    assert_true(Bool(limiter.admit(_who("farm-1"))))


def test_a_burst_of_zero_and_an_interval_of_zero() raises:
    """A burst of 0 holds every hello, for at least 1 ms; an interval of 0
    earns a hello back each millisecond."""
    var clock = ManualClock()
    var none = HelloLimiter[ManualClock](HelloLimit(0, 0), clock.copy())
    assert_equal(none.admit(_who("farm-1")).value(), UInt64(1))
    var fast = HelloLimiter[ManualClock](HelloLimit(1, 0), clock.copy())
    assert_false(Bool(fast.admit(_who("farm-1"))))
    assert_equal(fast.admit(_who("farm-1")).value(), UInt64(1))
    clock.advance_ns(_MS)
    assert_false(Bool(fast.admit(_who("farm-1"))))


def test_a_hello_at_the_same_instant_earns_nothing() raises:
    """A second hello at the instant the burst of 1 was spent earns nothing
    back and waits the whole interval."""
    var clock = ManualClock(UInt64(5000) * _MS)
    var limiter = HelloLimiter[ManualClock](HelloLimit(1, 1000), clock.copy())
    assert_false(Bool(limiter.admit(_who("farm-1"))))
    assert_equal(limiter.admit(_who("farm-1")).value(), UInt64(1000))


def test_a_wait_is_whole_seconds_never_zero() raises:
    """0 and 1 ms wait 1 s, 1000 ms 1 s, 1001 ms 2 s, 7000 ms 7 s."""
    assert_equal(retry_after(UInt64(0)), UInt64(1))
    assert_equal(retry_after(UInt64(1)), UInt64(1))
    assert_equal(retry_after(UInt64(1000)), UInt64(1))
    assert_equal(retry_after(UInt64(1001)), UInt64(2))
    assert_equal(retry_after(UInt64(7000)), UInt64(7))


def main() raises:
    test_a_burst_then_one_per_interval()
    test_another_credential_is_not_held()
    test_a_full_bucket_is_forgotten()
    test_a_burst_of_zero_and_an_interval_of_zero()
    test_a_hello_at_the_same_instant_earns_nothing()
    test_a_wait_is_whole_seconds_never_zero()
    print("test_limit: PASS")
