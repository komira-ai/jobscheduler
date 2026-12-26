# =============================================================================
# test_host_sum_fit.mojo: whether a new job fits a host's total (`HostSum.fit`),
# how full the host gets with it (`HostSum.fullest`) and the earliest start at
# which it fits (`HostSum.earliest_start_from`).
#
# The ported tests of crates/js-sizing/src/tests/host_sum_fit.rs:
# the_first_point_that_does_not_fit_is_named_with_its_figures,
# a_point_is_tested_against_the_largest_total_in_it,
# a_point_where_the_new_job_uses_nothing_is_not_tested,
# a_later_start_is_tested_against_the_windows_it_falls_in,
# the_earliest_start_is_the_first_start_the_fit_accepts,
# the_earliest_start_is_found_beyond_128_seconds_and_a_job_that_cannot_fit_has_none,
# the_earliest_start_matches_the_fit_on_a_host_of_many_steps,
# the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it,
# a_host_whose_reading_fades_has_room_early_and_no_start_from_later,
# the_fullest_figure_is_the_largest_total_plus_the_new_point,
# the_largest_total_over_an_interval_is_found_with_where_it_is_first_reached,
# the_peaks_over_equal_windows_are_the_largest_total_in_each_and_the_last_is_open_ended,
# the_earliest_start_is_the_first_fit_tried_at_every_millisecond_over_bumps_apart and
# a_job_held_to_start_later_is_in_the_total_from_its_start_alone.
#
# A test with no Rust counterpart, for the message of a refusal:
# a_refusal_writes_its_figures.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import Binding, HostSum, JobCurve, JobTerm, Peak


def _v(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _terms(*terms: JobTerm) -> List[JobTerm]:
    var out = List[JobTerm]()
    for i in range(len(terms)):
        out.append(terms[i].copy())
    return out^


def _per_second(values: List[UInt64]) -> JobCurve:
    """A job of points of 1 s."""
    return JobCurve(1000, 0, values.copy())


def _fit(host: HostSum, new: JobCurve, start_ms: UInt64, limit: UInt64) -> Optional[Binding]:
    """The binding `fit` raised, None when the job fits."""
    try:
        host.fit(new, start_ms, limit)
    except refused:
        return Optional[Binding](refused)
    return None


def _fits(host: HostSum, new: JobCurve, start_ms: UInt64, limit: UInt64) -> Bool:
    return not Bool(_fit(host, new, start_ms, limit))


def _first_fit(host: HostSum, new: JobCurve, limit: UInt64, lo: UInt64, hi: UInt64) -> Optional[UInt64]:
    """The first start from `lo` to `hi` (not included), tried at every
    millisecond, at which the job fits."""
    var start = lo
    while start < hi:
        if _fits(host, new, start, limit):
            return Optional[UInt64](start)
        start += 1
    return None


def _same(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


def _same_list(a: List[UInt64], b: List[UInt64]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _many_steps_host() -> HostSum:
    var fine = JobTerm.reported(_per_second(_v(300, 900, 200, 700, 100, 600, 800, 100)), 650)
    var coarse = JobTerm(JobCurve(3000, 1500, _v(400, 1100, 300, 900)))
    return HostSum(_terms(fine, coarse), 150, -80)


def test_the_first_point_that_does_not_fit_is_named_with_its_figures() raises:
    var job = JobTerm.reported(JobCurve.held(1000, 10000), 1300)
    var sum = HostSum(_terms(job), 100, 50)
    assert_equal(sum.total_at(0), 1450)
    assert_equal(sum.total_at(2000), 1366)
    var new = _per_second(_v(0, 500, 0, 300))
    var refused = _fit(sum, new, 0, 1900)
    assert_true(Bool(refused))
    assert_true(refused.value() == Binding(1, 1000, 1000, 1450, 500, 350, 1900))
    assert_true(_fits(sum, new, 0, 1950))


def test_a_point_is_tested_against_the_largest_total_in_it() raises:
    var host = HostSum(_terms(JobTerm(_per_second(_v(100, 900)))), 0, 0)
    var new = JobCurve.held(50, 3000)
    var refused = _fit(host, new, 0, 900)
    assert_true(Bool(refused))
    assert_equal(refused.value().point, 0)
    assert_equal(refused.value().from_ms, 0)
    assert_equal(refused.value().at_ms, 1000)
    assert_equal(refused.value().total, 900)
    assert_equal(refused.value().new_term, 50)
    assert_equal(refused.value().correction, 0)
    assert_true(_fits(host, new, 0, 950))
    assert_false(_fits(host, new, 0, 949))


def test_a_point_where_the_new_job_uses_nothing_is_not_tested() raises:
    var host = HostSum(_terms(JobTerm(_per_second(_v(2000, 1000)))), 0, 0)
    assert_true(_fits(host, _per_second(_v(0, 400)), 0, 1500))
    assert_false(_fits(host, _per_second(_v(1, 400)), 0, 1500))
    assert_true(_fits(host, JobCurve(), 0, 1500))


def test_a_later_start_is_tested_against_the_windows_it_falls_in() raises:
    var host = HostSum(_terms(JobTerm(_per_second(_v(100, 2000, 100)))), 0, 0)
    var new = JobCurve.held(800, 1000)
    assert_true(_fits(host, new, 0, 2500))
    var at_bump = _fit(host, new, 1000, 2500)
    assert_true(Bool(at_bump))
    assert_equal(at_bump.value().from_ms, 1000)
    assert_equal(at_bump.value().at_ms, 1000)
    assert_equal(at_bump.value().total, 2000)
    var half = _fit(host, new, 1500, 2500)
    assert_true(Bool(half))
    assert_equal(half.value().from_ms, 1500)
    assert_equal(half.value().at_ms, 1500)
    assert_equal(half.value().total, 2000)
    assert_true(_fits(host, new, 2000, 2500))
    assert_true(_fits(host, new, 1000, 2800))
    assert_false(_fits(host, new, 1000, 2799))


def test_the_earliest_start_is_the_first_start_the_fit_accepts() raises:
    var host = HostSum(
        _terms(JobTerm(_per_second(_v(500, 2000, 500, 500, 500, 500, 500, 500, 500, 500)))), 0, 0
    )
    var new = _per_second(_v(800, 800, 800, 800))
    assert_true(_same(host.earliest_start_from(new, 2500, 0), Optional[UInt64](2000)))
    assert_true(_same(host.earliest_start_from(new, 2800, 0), Optional[UInt64](0)))
    assert_true(_same(_first_fit(host, new, 2500, 0, 12000), Optional[UInt64](2000)))
    assert_true(_same(host.earliest_start_from(JobCurve(), 0, 0), Optional[UInt64](0)))


def test_the_earliest_start_is_found_beyond_128_seconds_and_a_job_that_cannot_fit_has_none() raises:
    var host = HostSum(_terms(JobTerm(JobCurve.held(2000, 300000))), 0, 0)
    var new = JobCurve.held(800, 1000)
    assert_true(_same(host.earliest_start_from(new, 2500, 0), Optional[UInt64](300000)))
    assert_false(_fits(host, new, 299999, 2500))
    assert_true(_fits(host, new, 300000, 2500))
    var full = HostSum(List[JobTerm](), 3000, 0)
    assert_true(_same(full.earliest_start_from(JobCurve.held(100, 1000), 2500, 0), None))
    assert_true(_same(full.earliest_start_from(JobCurve.held(100, 1000), 3100, 0), Optional[UInt64](0)))


def test_the_earliest_start_matches_the_fit_on_a_host_of_many_steps() raises:
    var host = _many_steps_host()
    var new = JobCurve(3000, 0, _v(700, 0, 900))
    var limits = _v(1200, 1600, 1800, 2000, 2400)
    for i in range(len(limits)):
        var by_search = host.earliest_start_from(new, limits[i], 0)
        var by_trial = _first_fit(host, new, limits[i], 0, 40000)
        assert_true(_same(by_search, by_trial))


def test_the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it() raises:
    var host = _many_steps_host()
    var new = JobCurve(3000, 0, _v(700, 0, 900))
    var limits = _v(1200, 1600, 2000)
    var froms = _v(0, 1, 999, 1000, 2500, 7777, 12000, 30000)
    for l in range(len(limits)):
        var limit = limits[l]
        for f in range(len(froms)):
            var by_search = host.earliest_start_from(new, limit, froms[f])
            var by_trial = _first_fit(host, new, limit, froms[f], 40000)
            assert_true(_same(by_search, by_trial))
            if by_search:
                assert_true(by_search.value() >= froms[f])
        var from_now = host.earliest_start_from(new, limit, 0)
        var first_fit = _first_fit(host, new, limit, 0, 40000)
        assert_true(_same(from_now, first_fit))
        var earliest = UInt64(0)
        if from_now:
            earliest = from_now.value()
        var before = UInt64(0)
        if earliest > 0:
            before = earliest - 1
        var tries = _v(0, earliest // 2, before, earliest)
        for t in range(len(tries)):
            assert_true(_same(host.earliest_start_from(new, limit, tries[t]), from_now))
    var full = HostSum(_terms(JobTerm(_per_second(_v(100, 100)))), 3000, 0)
    assert_true(_same(full.earliest_start_from(_per_second(_v(100)), 2500, 500), None))
    assert_true(_same(full.earliest_start_from(_per_second(_v(100)), 3200, 500), Optional[UInt64](500)))


def test_a_host_whose_reading_fades_has_room_early_and_no_start_from_later() raises:
    var host = HostSum(List[JobTerm](), 1000, -600)
    var new = _per_second(_v(450))
    assert_true(_same(host.earliest_start_from(new, 1000, 0), Optional[UInt64](0)))
    assert_true(_same(host.earliest_start_from(new, 1000, 10000), None))
    assert_false(_fits(host, new, 10000, 1000))


def test_the_fullest_figure_is_the_largest_total_plus_the_new_point() raises:
    var host = HostSum(_terms(JobTerm(_per_second(_v(2000, 1000)))), 0, 0)
    assert_equal(host.fullest(_per_second(_v(300, 400))), 2300)
    assert_equal(host.fullest(_per_second(_v(0, 400))), 2000)
    assert_equal(host.fullest(_per_second(_v(0, 0, 5))), 2000)
    assert_equal(host.fullest(JobCurve()), 2000)


def test_the_largest_total_over_an_interval_is_found_with_where_it_is_first_reached() raises:
    var host = HostSum(_terms(JobTerm(_per_second(_v(100, 900, 300, 900)))), 0, 0)
    assert_true(host.peak() == Peak(900, 1000))
    assert_true(host.max_over(1500, 3000) == Peak(900, 1500))
    assert_true(host.max_over(2000, 3000) == Peak(300, 2000))
    assert_true(host.max_over(0, 1) == Peak(100, 0))
    assert_true(host.max_over(1000, 4000) == Peak(900, 1000))
    assert_true(host.max_over(10000, 20000) == Peak(0, 10000))


def test_the_peaks_over_equal_windows_are_the_largest_total_in_each_and_the_last_is_open_ended() raises:
    var host = HostSum(_terms(JobTerm(_per_second(_v(100, 900, 300, 900)))), 40, 0)
    assert_equal(host.leases(), 40)
    assert_true(_same_list(host.peaks(2000, 3), _v(940, 940, 40)))
    assert_true(_same_list(host.peaks(2000, 2), _v(940, 940)))
    assert_true(_same_list(host.peaks(1000, 6), _v(140, 940, 340, 940, 40, 40)))
    assert_true(_same_list(host.peaks(0, 2), _v(140, 940)))
    assert_equal(len(host.peaks(1000, 0)), 0)
    assert_true(_same_list(host.peaks(3000, 1), _v(940)))


def test_the_earliest_start_is_the_first_fit_tried_at_every_millisecond_over_bumps_apart() raises:
    var host = HostSum(
        _terms(
            JobTerm(_per_second(_v(500, 2000, 500, 500, 500, 500, 500, 500, 500, 500, 2000, 500))),
            JobTerm(JobCurve(16000, 0, _v(100, 300))),
        ),
        50,
        -40,
    )
    var jobs = List[JobCurve]()
    jobs.append(_per_second(_v(800, 0, 800)))
    jobs.append(_per_second(_v(800, 800)))
    jobs.append(JobCurve(16000, 0, _v(900)))
    var limits = _v(2000, 2600, 3000)
    for j in range(len(jobs)):
        for l in range(len(limits)):
            var first = _first_fit(host, jobs[j], limits[l], 0, 40000)
            assert_true(_same(host.earliest_start_from(jobs[j], limits[l], 0), first))
    assert_true(_same(host.earliest_start_from(_per_second(_v(100, 3001)), 3000, 0), None))


def test_a_job_held_to_start_later_is_in_the_total_from_its_start_alone() raises:
    var held = JobTerm.starting(_per_second(_v(300, 900)), 2500)
    var at = _v(0, 2499, 2500, 3499, 3500, 4499, 4500)
    var want = _v(0, 0, 300, 300, 900, 900, 0)
    for i in range(len(at)):
        assert_equal(held.at(at[i]), want[i])
    var running = JobTerm(JobCurve.held(1000, 3000))
    var host = HostSum(_terms(running, held), 0, 0)
    var totals = _v(0, 2499, 2500, 2999, 3000, 3499, 3500, 4499, 4500)
    var totals_want = _v(1000, 1000, 1300, 1300, 300, 300, 900, 900, 0)
    for i in range(len(totals)):
        assert_equal(host.total_at(totals[i]), totals_want[i])
    var new = JobCurve.held(400, 1000)
    assert_true(_fits(host, new, 0, 1500))
    assert_true(_fits(host, new, 1000, 1500))
    var refused = _fit(host, new, 2000, 1500)
    assert_true(Bool(refused))
    assert_equal(refused.value().at_ms, 2500)
    assert_equal(refused.value().total, 1300)
    assert_true(_same(host.earliest_start_from(new, 1500, 0), Optional[UInt64](0)))
    assert_true(_same(host.earliest_start_from(new, 1500, 1600), Optional[UInt64](3000)))
    assert_true(_same(_first_fit(host, new, 1500, 1600, 10000), Optional[UInt64](3000)))


def test_a_refusal_writes_its_figures() raises:
    var host = HostSum(_terms(JobTerm(JobCurve.held(900, 1000))), 0, 0)
    var refused = _fit(host, JobCurve.held(200, 1000), 0, 1000)
    assert_true(Bool(refused))
    assert_equal(String(refused.value()), "point 0 at 0 ms: total 900 + 200 is over 1000")
    assert_true(refused.value() == refused.value())
    var other = refused.value()
    other.limit = 999
    assert_true(refused.value() != other)
    other = refused.value()
    other.point = 1
    assert_true(refused.value() != other)
    other = refused.value()
    other.from_ms = 1
    assert_true(refused.value() != other)
    other = refused.value()
    other.at_ms = 1
    assert_true(refused.value() != other)
    other = refused.value()
    other.total = 1
    assert_true(refused.value() != other)
    other = refused.value()
    other.new_term = 1
    assert_true(refused.value() != other)
    other = refused.value()
    other.correction = 1
    assert_true(refused.value() != other)
    assert_true(Peak(1, 2) != Peak(1, 3))
    assert_true(Peak(1, 2) != Peak(2, 2))


def main() raises:
    test_the_first_point_that_does_not_fit_is_named_with_its_figures()
    test_a_point_is_tested_against_the_largest_total_in_it()
    test_a_point_where_the_new_job_uses_nothing_is_not_tested()
    test_a_later_start_is_tested_against_the_windows_it_falls_in()
    test_the_earliest_start_is_the_first_start_the_fit_accepts()
    test_the_earliest_start_is_found_beyond_128_seconds_and_a_job_that_cannot_fit_has_none()
    test_the_earliest_start_matches_the_fit_on_a_host_of_many_steps()
    test_the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it()
    test_a_host_whose_reading_fades_has_room_early_and_no_start_from_later()
    test_the_fullest_figure_is_the_largest_total_plus_the_new_point()
    test_the_largest_total_over_an_interval_is_found_with_where_it_is_first_reached()
    test_the_peaks_over_equal_windows_are_the_largest_total_in_each_and_the_last_is_open_ended()
    test_the_earliest_start_is_the_first_fit_tried_at_every_millisecond_over_bumps_apart()
    test_a_job_held_to_start_later_is_in_the_total_from_its_start_alone()
    test_a_refusal_writes_its_figures()
    print("test_host_sum_fit: PASS")
