# =============================================================================
# test_curves.mojo: the fitted curves held in memory and served to admission.
#
# The port of the tests of crates/js-usage/src/curves.rs:
# only_a_mapped_key_with_a_held_curve_has_one,
# a_fit_without_cores_is_served_as_a_memory_only_curve,
# a_key_idle_more_than_60_days_has_no_curve_until_touched,
# a_life_is_served_by_profile_name_under_the_staleness_rule,
# putting_no_fit_or_removing_drops_the_curve and
# a_fit_too_long_for_a_curve_is_not_held.
#
# Catches: a curve or a life served for a key that was not put, for the wrong
# class, or for a name that is not a profile key; the memory-only mark lost on the
# way to admission; staleness `>=` for `>`; a clock that never moves; a touch that
# does not renew or that lowers the day; a key that lost its fit or was removed
# still served; a fit over the point limit held.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types.sched import WorkKey
from js_types.sched.usage import CurveSource, MinutePoint
from js_usage import Fit, KeyMap, MappedCurves, ProfileCurves, ProfileKey


struct _ByDedup(KeyMap):
    """The test's mapping: only class "c" has a profile, named by its dedup
    text."""

    def __init__(out self):
        pass

    def map(self, key: WorkKey) -> Optional[ProfileKey]:
        if key.class_ != "c":
            return Optional[ProfileKey]()
        try:
            return Optional[ProfileKey](ProfileKey.parse(key.dedup))
        except:
            return Optional[ProfileKey]()


def _pk(s: String) raises -> ProfileKey:
    return ProfileKey.parse(s)


def _wk(class_: String, dedup: String) -> WorkKey:
    return WorkKey.new(class_, dedup)


def _fit(cores: UInt32, life: UInt32) -> Fit:
    var points = List[MinutePoint]()
    points.append(MinutePoint(cores_milli=cores, working_set_bytes=5))
    return Fit(
        points=points^, cores_learned=True, runs=4, wall_minutes_p90=life
    )


def _source(curves: ProfileCurves) -> MappedCurves[_ByDedup]:
    return MappedCurves(curves, _ByDedup())


def test_only_a_mapped_key_with_a_held_curve_has_one() raises:  # (ported)
    var c = ProfileCurves()
    var s = _source(c)
    c.put(_pk("a"), 10, Optional[Fit](_fit(700, 3)))
    var got = s.curve(_wk("c", "a")).value().copy()
    assert_equal(got.points()[0].cores_milli, UInt32(700))
    assert_equal(got.runs(), UInt16(4))
    assert_equal(s.wall_minutes_p90(_wk("c", "a")).value(), UInt32(3))
    assert_false(Bool(s.curve(_wk("c", "b"))), "not held")
    assert_false(
        Bool(s.curve(_wk("other", "a"))), "no profile name for the class"
    )
    assert_false(Bool(s.curve(_wk("c", "A B"))), "not a profile key")
    assert_false(Bool(s.wall_minutes_p90(_wk("c", "b"))))
    assert_false(Bool(s.wall_minutes_p90(_wk("other", "a"))))


def test_a_fit_without_cores_is_served_as_a_memory_only_curve() raises:  # (ported)
    var c = ProfileCurves()
    var s = _source(c)
    c.put(_pk("a"), 10, Optional[Fit](_fit(700, 3)))
    assert_true(s.curve(_wk("c", "a")).value().cores_known())
    var f = _fit(0, 3)
    f.cores_learned = False
    c.put(_pk("a"), 10, Optional[Fit](f^))
    var got = s.curve(_wk("c", "a")).value().copy()
    assert_false(got.cores_known())
    assert_equal(got.points()[0].working_set_bytes, UInt64(5))


def test_a_key_idle_more_than_60_days_has_no_curve_until_touched() raises:  # (ported)
    var c = ProfileCurves()
    var s = _source(c)
    c.put(_pk("a"), 100, Optional[Fit](_fit(1, 1)))
    c.set_today(160)
    assert_true(Bool(s.curve(_wk("c", "a"))), "idle 60 days")
    c.set_today(161)
    assert_false(Bool(s.curve(_wk("c", "a"))), "idle 61 days")
    assert_false(Bool(s.wall_minutes_p90(_wk("c", "a"))))
    c.touch(_pk("a"), 150)
    assert_true(Bool(s.curve(_wk("c", "a"))))
    c.touch(_pk("a"), 120)
    c.set_today(210)
    assert_true(
        Bool(s.curve(_wk("c", "a"))), "an older touch does not lower the day"
    )
    c.touch(_pk("absent"), 999)
    assert_false(Bool(c.curve_of_name(_pk("absent"))))


def test_a_life_is_served_by_profile_name_under_the_staleness_rule() raises:  # (ported)
    var c = ProfileCurves()
    var s = _source(c)
    c.put(_pk("a"), 100, Optional[Fit](_fit(1, 7)))
    c.set_today(160)
    assert_equal(c.wall_minutes_p90_of(_pk("a")).value(), UInt32(7))
    assert_equal(s.wall_minutes_p90(_wk("c", "a")).value(), UInt32(7))
    assert_false(Bool(c.wall_minutes_p90_of(_pk("b"))))
    c.set_today(161)
    assert_false(Bool(c.wall_minutes_p90_of(_pk("a"))))


def test_putting_no_fit_or_removing_drops_the_curve() raises:  # (ported)
    var c = ProfileCurves()
    var s = _source(c)
    c.put(_pk("a"), 1, Optional[Fit](_fit(1, 1)))
    c.put(_pk("a"), 1, Optional[Fit]())
    assert_false(Bool(s.curve(_wk("c", "a"))))
    c.put(_pk("a"), 1, Optional[Fit](_fit(1, 1)))
    c.remove(_pk("a"))
    assert_false(Bool(s.curve(_wk("c", "a"))))


def test_a_fit_too_long_for_a_curve_is_not_held() raises:  # (ported)
    var c = ProfileCurves()
    var s = _source(c)
    var long = _fit(1, 1)
    long.points = List[MinutePoint]()
    for _ in range(65):
        long.points.append(MinutePoint.default())
    c.put(_pk("a"), 1, Optional[Fit](long^))
    assert_false(Bool(s.curve(_wk("c", "a"))))


def test_a_copy_of_the_curves_is_the_same_set() raises:
    """A copy of a `ProfileCurves` sees what the original is given, and a source
    made from a copy serves it.

    Catches a copy that forks the state, so the store fills one set and admission
    reads another."""
    var c = ProfileCurves()
    var copy = c.copy()
    var s = _source(copy)
    c.put(_pk("a"), 1, Optional[Fit](_fit(5, 2)))
    assert_equal(
        s.curve(_wk("c", "a")).value().points()[0].cores_milli, UInt32(5)
    )
    c.set_today(1000)
    assert_false(Bool(s.curve(_wk("c", "a"))))


def main() raises:
    test_only_a_mapped_key_with_a_held_curve_has_one()
    test_a_fit_without_cores_is_served_as_a_memory_only_curve()
    test_a_key_idle_more_than_60_days_has_no_curve_until_touched()
    test_a_life_is_served_by_profile_name_under_the_staleness_rule()
    test_putting_no_fit_or_removing_drops_the_curve()
    test_a_fit_too_long_for_a_curve_is_not_held()
    test_a_copy_of_the_curves_is_the_same_set()
    print("test_curves: PASS")
