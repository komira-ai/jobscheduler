# The wait after a failed exchange, ported from the tests of crates/js-agent/src/backoff.rs: the
# ceiling doubles from one second to the cap, the wait is from half the ceiling to the ceiling, a
# server's `Retry-After` is the floor of the wait up to its bound of 120 s, and a success starts the
# run again. The jitter is fixed by the test, so every wait is a number, never a measured time.
#
# Catches: a wait that ignores `Retry-After` (the agent would come back while the server still
# sheds load), a `Retry-After` obeyed past its bound (a server could silence the host for good),
# a ceiling that grows past the cap, a run that a success does not reset, and a jitter that draws
# past what it was allowed.

from std.testing import assert_equal, assert_true

from js_agent_core.backoff import BASE_MS, CAP_MS, Backoff, SystemJitter
from js_agent_core.fake import FixedJitter


def test_the_wait_doubles_from_half_its_ceiling_up_to_the_cap() raises:
    var low = Backoff()
    var none = FixedJitter(0)
    assert_equal(low.next(none, None), BASE_MS // 2)
    assert_equal(low.next(none, None), 1_000)
    assert_equal(low.next(none, None), CAP_MS // 2)
    assert_equal(low.next(none, None), CAP_MS // 2)
    var high = Backoff()
    var all = FixedJitter(100)
    assert_equal(high.next(all, None), BASE_MS)
    assert_equal(high.next(all, None), 2_000)
    assert_equal(high.next(all, None), CAP_MS)
    for _ in range(10):
        assert_equal(high.next(all, None), CAP_MS)


def test_retry_after_is_the_floor_of_the_wait() raises:
    var backoff = Backoff()
    var all = FixedJitter(100)
    assert_equal(backoff.next(all, UInt64(30_000)), 30_000, "the server asked for more than the backoff")
    assert_equal(backoff.next(all, UInt64(500)), 2_000, "the backoff is longer than the server asked")
    assert_equal(backoff.next(all, UInt64(0)), CAP_MS)


def test_a_retry_after_past_its_bound_waits_the_bound() raises:
    var backoff = Backoff()
    var none = FixedJitter(0)
    assert_equal(backoff.next(none, UInt64(3_600_000)), 120_000)
    assert_equal(backoff.next(none, UInt64.MAX), 120_000)


def test_a_success_starts_the_run_again() raises:
    var backoff = Backoff()
    var none = FixedJitter(0)
    _ = backoff.next(none, None)
    _ = backoff.next(none, None)
    _ = backoff.next(none, None)
    backoff.reset()
    assert_equal(backoff.next(none, None), BASE_MS // 2)


def test_a_backoff_up_to_another_cap_stops_there() raises:
    var backoff = Backoff.up_to(60_000)
    var all = FixedJitter(100)
    var waits = List[UInt64]()
    for _ in range(9):
        waits.append(backoff.next(all, None))
    var want: List[UInt64] = [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]
    assert_equal(len(waits), len(want))
    for i in range(len(want)):
        assert_equal(waits[i], want[i])


def test_the_system_jitter_stays_within_its_bound() raises:
    var jitter = SystemJitter()
    for _ in range(64):
        assert_true(jitter.up_to(10) <= 10)
    assert_equal(jitter.up_to(0), 0)
    _ = jitter.up_to(UInt64.MAX)


def main() raises:
    test_the_wait_doubles_from_half_its_ceiling_up_to_the_cap()
    test_retry_after_is_the_floor_of_the_wait()
    test_a_retry_after_past_its_bound_waits_the_bound()
    test_a_success_starts_the_run_again()
    test_a_backoff_up_to_another_cap_stops_there()
    test_the_system_jitter_stays_within_its_bound()
    print("test_backoff: PASS")
