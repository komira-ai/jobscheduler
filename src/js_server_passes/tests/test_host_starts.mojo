# =============================================================================
# test_host_starts.mojo: the start streak's rules on their own: what a
# listing's starts and refusals do to a host's streak, when a pass may offer
# the host, how the wait between probes grows, and what is counted of each
# change.
#
# The port of crates/js-lease-server/src/host_starts_tests.rs: the tests
# the_refusal_that_reaches_the_bound_holds_the_host_back,
# a_start_clears_the_streak_in_listing_order,
# a_refusal_before_the_probe_time_moves_nothing,
# each_probe_refused_doubles_the_wait_to_the_longest,
# the_wait_is_doubled_and_held_to_the_longest, a_pass_offers_by_the_streak and
# each_change_is_counted_and_nothing_else. The eighth,
# only_a_start_the_host_refused_for_its_own_cause_counts, is in
# test_retry_next.mojo, with the retry decision it reads.
#
# Differences from the Rust tests: a time is a `StoreTime` of nanoseconds
# and a wait a `UInt64` of nanoseconds; the counts of `tell` are the list of
# changes a `PassMetrics` was told, oldest first (Rust's recorder keeps a count
# of each).
#
# Catches: a host held back before its bound or never held back; a start that
# does not clear the streak, or one that clears what came after it in the same
# listing; a refusal of a job placed before the host was held back that moves
# the probe time; a probe refused that does not hold the host back longer, a
# wait that does not grow or that grows past the longest; a change of the
# streak an operator is not told of, and one told that is no change.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import StartStreak
from js_state import StoreTime
from js_types import HostId

from js_server_passes import PassMetrics, StreakChange, StreakTold
from js_server_passes.host_starts import (
    Admit,
    FIRST_PROBE_NS,
    HELD_BACK_AFTER,
    LONGEST_PROBE_NS,
    StartSign,
    admit,
    after,
    tell,
    wait,
)

comptime _SECOND_NS: UInt64 = 1_000_000_000


def _at(secs: UInt64) -> StoreTime:
    """The store's clock `secs` seconds from its origin."""
    return StoreTime(secs * _SECOND_NS)


def _streak(failed: UInt32, probes: UInt32, next: Optional[UInt64]) -> StartStreak:
    """A streak of `failed` refusals and `probes` refused probes, with its
    next probe at `next` seconds when given."""
    var at = Optional[StoreTime]()
    if next:
        at = Optional[StoreTime](_at(next.value()))
    return StartStreak(failed=failed, probes=probes, next_probe=at^)


def _signs(*items: StartSign) -> List[StartSign]:
    """The signs `items`, in order."""
    var out = List[StartSign]()
    for item in items:
        out.append(item)
    return out^


def test_the_refusal_that_reaches_the_bound_holds_the_host_back() raises:
    var below = after(
        StartStreak.default(),
        _signs(StartSign.Refused, StartSign.Refused),
        _at(100),
    )
    assert_true(below == _streak(2, 0, Optional[UInt64]()))
    assert_equal(admit(below, _at(100)), Admit.Open)
    var held = after(below, _signs(StartSign.Refused), _at(110))
    assert_true(held == _streak(3, 0, Optional[UInt64](140)))
    assert_equal(admit(held, _at(110)), Admit.HeldBack)
    # Three refusals in one listing hold it back alike.
    var one_listing = after(
        StartStreak.default(),
        _signs(StartSign.Refused, StartSign.Refused, StartSign.Refused),
        _at(110),
    )
    assert_true(one_listing == held)


def test_a_start_clears_the_streak_in_listing_order() raises:
    var held = _streak(5, 2, Optional[UInt64](500))
    assert_true(
        after(held, _signs(StartSign.Started), _at(400)) == StartStreak.default()
    )
    assert_true(
        after(held, _signs(StartSign.Refused, StartSign.Started), _at(600))
        == StartStreak.default()
    )
    assert_true(
        after(held, _signs(StartSign.Started, StartSign.Refused), _at(400))
        == _streak(1, 0, Optional[UInt64]())
    )
    assert_true(after(held, List[StartSign](), _at(600)) == held)


def test_a_refusal_before_the_probe_time_moves_nothing() raises:
    var held = _streak(3, 0, Optional[UInt64](140))
    assert_true(
        after(held, _signs(StartSign.Refused, StartSign.Refused), _at(139))
        == _streak(5, 0, Optional[UInt64](140))
    )


def test_each_probe_refused_doubles_the_wait_to_the_longest() raises:
    var now = UInt64(140)
    var held = _streak(3, 0, Optional[UInt64](now))
    var waits = List[UInt64]()
    waits.append(60)
    waits.append(120)
    waits.append(240)
    waits.append(300)
    waits.append(300)
    waits.append(300)
    for n in range(len(waits)):
        var probes = UInt32(n + 1)
        var waited = waits[n]
        held = after(held, _signs(StartSign.Refused), _at(now))
        assert_true(held == _streak(3 + probes, probes, Optional[UInt64](now + waited)))
        assert_equal(admit(held, _at(now + waited - 1)), Admit.HeldBack)
        assert_equal(admit(held, _at(now + waited)), Admit.Probe)
        now += waited + 5
    # Two refusals in one listing at the probe time are one probe: the second
    # is before the probe time the first set.
    var two = after(
        _streak(3, 0, Optional[UInt64](140)),
        _signs(StartSign.Refused, StartSign.Refused),
        _at(150),
    )
    assert_true(two == _streak(5, 1, Optional[UInt64](210)))


def test_the_wait_is_doubled_and_held_to_the_longest() raises:
    assert_equal(wait(0), FIRST_PROBE_NS)
    assert_equal(wait(3), 240 * _SECOND_NS)
    assert_equal(wait(4), LONGEST_PROBE_NS)
    assert_equal(wait(UInt32.MAX), LONGEST_PROBE_NS)
    assert_equal(FIRST_PROBE_NS, 30 * _SECOND_NS)
    assert_equal(LONGEST_PROBE_NS, 300 * _SECOND_NS)
    assert_equal(HELD_BACK_AFTER, UInt32(3))


def test_a_pass_offers_by_the_streak() raises:
    assert_equal(admit(StartStreak.default(), _at(0)), Admit.Open)
    assert_equal(admit(_streak(2, 0, Optional[UInt64](900)), _at(0)), Admit.Open)
    assert_equal(
        admit(_streak(3, 0, Optional[UInt64](900)), _at(899)), Admit.HeldBack
    )
    assert_equal(
        admit(_streak(3, 0, Optional[UInt64](900)), _at(900)), Admit.Probe
    )
    assert_equal(admit(_streak(3, 0, Optional[UInt64]()), _at(0)), Admit.Probe)


def test_each_change_is_counted_and_nothing_else() raises:
    var host = HostId.new("host-a")
    var metrics = PassMetrics()
    var none = Optional[UInt64]()
    tell(host, _streak(1, 0, none), _streak(2, 0, none), metrics)
    tell(host, _streak(2, 0, none), _streak(3, 0, Optional[UInt64](130)), metrics)
    tell(
        host,
        _streak(3, 0, Optional[UInt64](130)),
        _streak(4, 0, Optional[UInt64](130)),
        metrics,
    )
    tell(
        host,
        _streak(4, 0, Optional[UInt64](130)),
        _streak(5, 1, Optional[UInt64](160)),
        metrics,
    )
    tell(host, _streak(5, 1, Optional[UInt64](160)), StartStreak.default(), metrics)
    tell(host, StartStreak.default(), StartStreak.default(), metrics)
    var told = metrics.streaks()
    assert_equal(len(told), 3)
    assert_true(told[0] == StreakTold(host.copy(), StreakChange.HeldBack))
    assert_true(told[1] == StreakTold(host.copy(), StreakChange.ProbeRefused))
    assert_true(told[2] == StreakTold(host.copy(), StreakChange.Recovered))


def main() raises:
    test_the_refusal_that_reaches_the_bound_holds_the_host_back()
    test_a_start_clears_the_streak_in_listing_order()
    test_a_refusal_before_the_probe_time_moves_nothing()
    test_each_probe_refused_doubles_the_wait_to_the_longest()
    test_the_wait_is_doubled_and_held_to_the_longest()
    test_a_pass_offers_by_the_streak()
    test_each_change_is_counted_and_nothing_else()
    print("test_host_starts: PASS")
