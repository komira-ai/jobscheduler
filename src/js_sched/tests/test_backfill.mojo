# =============================================================================
# test_backfill.mojo: backfill on a held worker: how long later work counts,
# the margin kept before a start, and the start a hold keeps.
#
# The ported tests of crates/js-sched/src/backfill.rs, in its order:
# `the_margin_is_a_minute_unless_set_and_rides_in_the_ask`,
# `the_ceiling_counts_only_where_bounds_are_enforced`,
# `the_check_keeps_the_asks_margin`,
# `a_duration_needs_an_enforced_bound_no_longer_than_the_ceiling`,
# `the_p90_is_cut_to_the_bound`, `work_fits_up_to_the_start_less_the_margin`,
# `a_kept_hold_never_starts_later`. Two of them follow the Mojo types: a
# duration is nanoseconds, so the longest ceiling and margin are `UInt64.MAX`
# nanoseconds, whose milliseconds fit (Rust's `Duration::MAX` saturates to
# `u64::MAX` milliseconds); and the P90 is a value, so where Rust counts that
# the closure is not read, the test asserts that the answer is the same
# whatever the P90 when the bound does not count. Then tests of what those
# leave unrun: the settings' equality, the equality of an ask, and the
# milliseconds of a duration in nanoseconds, truncated.
#
# Catches: a default margin other than one minute, a margin set on a setting
# not kept by it, the margin dropped from the ask, a margin that changes
# whether bounds are enforced or the ceiling; a ceiling read while bounds are
# not enforced, or nanoseconds read as milliseconds; a bound counted while
# bounds are not enforced, a bound above the ceiling trusted, the ceiling
# itself refused (`<` for `<=`), work with no bound given a duration, the P90
# changing a duration whose bound does not count; the estimate trusted past
# the bound, the bound used when a shorter estimate is known, minutes read as
# seconds; the margin left out of the check or added twice, a past or unknown
# start admitting work, an end past the end of time admitting work; a hold
# made again taking a later start, or losing a known start.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import Backfill
from js_sched.backfill import Ask, kept

# A minute, in milliseconds.
comptime MIN: UInt64 = 60_000
# A second, in nanoseconds.
comptime SEC: UInt64 = 1_000_000_000


def _some(v: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](v)


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


def _p90(minutes: UInt32) -> Optional[UInt32]:
    return Optional[UInt32](minutes)


def _no_p90() -> Optional[UInt32]:
    return Optional[UInt32]()


def _on(ceiling_s: UInt64) -> Backfill:
    """Backfill on, with a ceiling of `ceiling_s` seconds."""
    return Backfill.enforced(ceiling_s * SEC)


def _fits(now: UInt64, duration: Optional[UInt64], start: Optional[UInt64]) -> Bool:
    """Whether work of `duration` fits at `now` before `start` with the
    default margin."""
    return Ask(duration=duration, margin_ms=MIN).fits(now, start)


def test_the_margin_is_a_minute_unless_set_and_rides_in_the_ask() raises:
    """(ported)"""
    assert_equal(Backfill.DEFAULT_MARGIN_NS, 60 * SEC)
    assert_equal(Backfill.default().margin_ms(), MIN)
    assert_equal(_on(600).margin_ms(), MIN)
    var wide = _on(600).with_margin(5 * 60 * SEC)
    assert_equal(wide.margin_ms(), 5 * MIN)
    assert_equal(_on(600).margin_ms(), MIN)
    var wall = _some(600 * SEC)
    var ask = wide.ask(wall, _no_p90())
    assert_true(ask == Ask(duration=_some(10 * MIN), margin_ms=5 * MIN))
    var off = Backfill.default().with_margin(SEC)
    assert_true(off.ask(wall, _no_p90()) == Ask(duration=_none(), margin_ms=1_000))
    assert_true(wide.ceiling_ms() == _on(600).ceiling_ms())
    assert_false(Bool(off.ceiling_ms()))
    var huge = _on(600).with_margin(UInt64.MAX)
    assert_equal(huge.margin_ms(), UInt64.MAX // 1_000_000)


def test_the_ceiling_counts_only_where_bounds_are_enforced() raises:
    """(ported)"""
    assert_false(Bool(Backfill.default().ceiling_ms()))
    assert_true(_on(600).ceiling_ms() == _some(10 * MIN))
    assert_true(
        Backfill.enforced(UInt64.MAX).ceiling_ms() == _some(UInt64.MAX // 1_000_000)
    )


def test_the_check_keeps_the_asks_margin() raises:
    """(ported) Work of a minute at 0 before a start at 3 min fits with a
    margin of 2 min, and not with one of 2 min and a millisecond."""
    assert_true(Ask(duration=_some(MIN), margin_ms=2 * MIN).fits(0, _some(3 * MIN)))
    assert_false(
        Ask(duration=_some(MIN), margin_ms=2 * MIN + 1).fits(0, _some(3 * MIN))
    )


def test_a_duration_needs_an_enforced_bound_no_longer_than_the_ceiling() raises:
    """(ported)"""
    var wall = _some(600 * SEC)
    assert_false(Bool(Backfill.default().duration(wall, _p90(1))))
    assert_false(Bool(_on(599).duration(wall, _p90(1))))
    assert_true(_on(600).duration(wall, _p90(1)) == _some(MIN))
    assert_false(Bool(Backfill.default().duration(wall, _no_p90())))
    assert_true(_on(600).duration(wall, _no_p90()) == _some(10 * MIN))
    assert_false(Bool(_on(599).duration(wall, _no_p90())))
    assert_false(Bool(_on(600).duration(_none(), _p90(1))))
    assert_false(Bool(_on(600).duration(_none(), _no_p90())))
    var unbounded = Backfill.enforced(UInt64.MAX)
    var year = _some(365 * 86_400 * SEC)
    assert_true(unbounded.duration(year, _no_p90()) == _some(365 * 86_400_000))


def test_the_p90_is_cut_to_the_bound() raises:
    """(ported)"""
    var wall = _some(600 * SEC)
    assert_true(_on(3_600).duration(wall, _p90(3)) == _some(3 * MIN))
    assert_true(_on(3_600).duration(wall, _p90(10)) == _some(10 * MIN))
    assert_true(_on(3_600).duration(wall, _p90(11)) == _some(10 * MIN))
    assert_true(_on(3_600).duration(wall, _p90(UInt32.MAX)) == _some(10 * MIN))


def test_work_fits_up_to_the_start_less_the_margin() raises:
    """(ported)"""
    var now: UInt64 = 1_000
    assert_true(_fits(now, _some(MIN), _some(now + 2 * MIN)))
    assert_false(_fits(now, _some(MIN + 1), _some(now + 2 * MIN)))
    assert_false(_fits(now, _some(0), _some(now)))
    assert_false(_fits(now, _some(0), _some(now - 1)))
    assert_false(_fits(now, _none(), _some(UInt64.MAX)))
    assert_false(_fits(now, _some(1), _none()))
    # A start at the end of time: 30 s left is less than the margin, and a
    # start equal to now leaves nothing.
    assert_false(_fits(UInt64.MAX - 30_000, _some(1), _some(UInt64.MAX)))
    assert_false(_fits(UInt64.MAX, _some(0), _some(UInt64.MAX)))
    assert_true(_fits(UInt64.MAX - MIN - 1, _some(1), _some(UInt64.MAX)))


def test_a_kept_hold_never_starts_later() raises:
    """(ported)"""
    assert_true(kept(_some(500), _some(900)) == _some(500))
    assert_true(kept(_some(500), _some(300)) == _some(300))
    assert_true(kept(_some(500), _none()) == _some(500))
    assert_true(kept(_none(), _some(300)) == _some(300))
    assert_false(Bool(kept(_none(), _none())))


def test_settings_are_equal_only_with_the_same_bounds_ceiling_and_margin() raises:
    """Two settings are equal when bounds are enforced alike, with the same
    ceiling and margin. Catches an equality that ignores one of the three,
    which would let a changed setting read as unchanged."""
    assert_true(Backfill.default() == Backfill.default())
    assert_true(_on(600) == _on(600))
    assert_false(Backfill.default() == _on(0))
    assert_true(Backfill.default() != _on(0))
    assert_false(_on(600) == _on(601))
    assert_false(_on(600) == _on(600).with_margin(SEC))
    assert_true(_on(600).with_margin(60 * SEC) == _on(600))


def test_asks_are_equal_only_with_the_same_duration_and_margin() raises:
    """Catches an ask's equality that ignores its duration or its margin."""
    var ask = Ask(duration=_some(MIN), margin_ms=MIN)
    assert_true(ask == Ask(duration=_some(MIN), margin_ms=MIN))
    assert_false(ask == Ask(duration=_some(MIN + 1), margin_ms=MIN))
    assert_false(ask == Ask(duration=_none(), margin_ms=MIN))
    assert_false(ask == Ask(duration=_some(MIN), margin_ms=MIN + 1))
    assert_true(ask != Ask(duration=_some(MIN), margin_ms=0))


def test_nanoseconds_truncate_to_milliseconds() raises:
    """A ceiling, a margin and a max wall time count their whole
    milliseconds, as `Duration::as_millis` truncates: a wall time a
    nanosecond short of a millisecond more still fits the ceiling it equals in
    milliseconds only if its nanoseconds do. Catches milliseconds rounded up
    or to the nearest."""
    var ms: UInt64 = 1_000_000
    assert_equal(_on(600).with_margin(2 * ms - 1).margin_ms(), 1)
    assert_true(Backfill.enforced(600 * SEC + ms - 1).ceiling_ms() == _some(600_000))
    var on = Backfill.enforced(600 * SEC + ms - 1)
    assert_true(on.duration(_some(600 * SEC + ms - 1), _no_p90()) == _some(600_000))
    assert_false(Bool(on.duration(_some(600 * SEC + ms), _no_p90())))


def main() raises:
    test_the_margin_is_a_minute_unless_set_and_rides_in_the_ask()
    test_the_ceiling_counts_only_where_bounds_are_enforced()
    test_the_check_keeps_the_asks_margin()
    test_a_duration_needs_an_enforced_bound_no_longer_than_the_ceiling()
    test_the_p90_is_cut_to_the_bound()
    test_work_fits_up_to_the_start_less_the_margin()
    test_a_kept_hold_never_starts_later()
    test_settings_are_equal_only_with_the_same_bounds_ceiling_and_margin()
    test_asks_are_equal_only_with_the_same_duration_and_margin()
    test_nanoseconds_truncate_to_milliseconds()
    print("test_backfill: PASS")
