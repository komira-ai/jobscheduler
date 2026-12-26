# =============================================================================
# test_job_curve.mojo: a job's expected use as a step function of the offset
# from now (`JobCurve`): where each point begins and ends, what trailing zeros
# do, a held figure and a cap.
#
# The ported tests of crates/js-sizing/src/tests/job_curve.rs:
# a_job_curve_holds_each_point_to_where_the_next_begins,
# a_job_curve_ends_at_its_last_non_zero_point,
# a_held_curve_is_one_figure_for_a_time and
# a_capped_curve_holds_no_point_above_the_limit.
#
# Tests with no Rust counterpart, for what Rust gets from its derives and the
# iterator of `steps`: a_job_curve_is_equal_only_to_a_curve_of_the_same_points
# and a_job_curve_with_no_points_has_no_steps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import JobCurve, Step


def _v(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _same(a: List[UInt64], b: List[UInt64]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def test_a_job_curve_holds_each_point_to_where_the_next_begins() raises:
    var curve = JobCurve(16000, 3000, _v(10, 20, 30))
    assert_equal(curve.period_ms(), 16000)
    assert_equal(curve.into_first_ms(), 3000)
    assert_true(_same(curve.values(), _v(10, 20, 30)))
    assert_equal(curve.value_at(0), 10)
    assert_equal(curve.value_at(12999), 10)
    assert_equal(curve.value_at(13000), 20)
    assert_equal(curve.value_at(28999), 20)
    assert_equal(curve.value_at(29000), 30)
    assert_equal(curve.value_at(44999), 30)
    assert_equal(curve.value_at(45000), 0)
    assert_equal(curve.value_at(18446744073709551615), 0)
    assert_equal(curve.end_ms(), 45000)
    var steps = curve.steps()
    assert_equal(len(steps), 3)
    assert_true(steps[0] == Step(0, 13000, 10))
    assert_true(steps[1] == Step(13000, 29000, 20))
    assert_true(steps[2] == Step(29000, 45000, 30))


def test_a_job_curve_ends_at_its_last_non_zero_point() raises:
    var curve = JobCurve(1000, 2500, _v(0, 7, 0, 9, 0, 0))
    assert_true(_same(curve.values(), _v(0, 7, 0, 9)))
    assert_equal(curve.into_first_ms(), 500)
    assert_equal(curve.end_ms(), 4000 - 500)
    assert_false(curve.is_empty())
    var none = JobCurve(1000, 0, _v(0, 0))
    assert_true(none.is_empty())
    assert_equal(none.end_ms(), 0)
    assert_equal(none.value_at(0), 0)
    assert_true(none == JobCurve(1000, 0, List[UInt64]()))
    assert_equal(JobCurve(0, 5, _v(4)).period_ms(), 1)
    var default = JobCurve()
    assert_true(default.is_empty())
    assert_equal(default.value_at(123), 0)


def test_a_held_curve_is_one_figure_for_a_time() raises:
    var curve = JobCurve.held(700, 62000)
    assert_equal(curve.value_at(0), 700)
    assert_equal(curve.value_at(61999), 700)
    assert_equal(curve.value_at(62000), 0)
    assert_equal(curve.end_ms(), 62000)
    assert_true(JobCurve.held(0, 62000).is_empty())


def test_a_capped_curve_holds_no_point_above_the_limit() raises:
    var curve = JobCurve(2000, 500, _v(100, 900, 300, 50))
    var capped = curve.capped(300)
    assert_true(_same(capped.values(), _v(100, 300, 300, 50)))
    assert_equal(capped.period_ms(), 2000)
    assert_equal(capped.into_first_ms(), 500)
    assert_true(curve.capped(0).is_empty())


def test_a_job_curve_is_equal_only_to_a_curve_of_the_same_points() raises:
    var base = JobCurve(1000, 200, _v(5, 6))
    assert_true(base == JobCurve(1000, 200, _v(5, 6)))
    assert_false(base != JobCurve(1000, 200, _v(5, 6)))
    assert_true(base != JobCurve(1000, 200, _v(5, 7)))
    assert_true(base != JobCurve(1000, 200, _v(5, 6, 7)))
    assert_true(base != JobCurve(1000, 300, _v(5, 6)))
    assert_true(base != JobCurve(2000, 200, _v(5, 6)))
    assert_false(Step(1, 2, 3) == Step(1, 2, 4))
    assert_false(Step(1, 2, 3) == Step(1, 3, 3))
    assert_false(Step(1, 2, 3) == Step(0, 2, 3))
    assert_true(Step(1, 2, 3) != Step(1, 2, 4))


def test_a_job_curve_with_no_points_has_no_steps() raises:
    assert_equal(len(JobCurve().steps()), 0)
    assert_equal(len(JobCurve(1000, 0, _v(0, 0, 0)).steps()), 0)


def main() raises:
    test_a_job_curve_holds_each_point_to_where_the_next_begins()
    test_a_job_curve_ends_at_its_last_non_zero_point()
    test_a_held_curve_is_one_figure_for_a_time()
    test_a_capped_curve_holds_no_point_above_the_limit()
    test_a_job_curve_is_equal_only_to_a_curve_of_the_same_points()
    test_a_job_curve_with_no_points_has_no_steps()
    print("test_job_curve: PASS")
