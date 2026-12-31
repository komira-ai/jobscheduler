# =============================================================================
# test_curve_fill.mojo: how a fill compares, and from when a job's memory curve
# fits a host's memory sum, on sums the tests write out term by term.
#
# The port of crates/js-sched-placer/src/curve_fill_tests.rs: the tests
# a_fill_compares_as_the_share_of_its_limit_it_takes,
# a_hosts_memory_fill_is_its_fullest_offset_with_the_job_added,
# a_jobs_memory_start_is_the_first_offset_from_which_it_fits_at_every_point,
# a_jobs_memory_start_reads_the_hosts_later_terms_at_the_jobs_shifted_age,
# a_job_with_leading_zero_points_is_told_no_start_where_a_job_for_life_ends and
# a_job_that_is_no_term_of_the_sum_has_no_term_at_any_offset. The tests that
# build an `Engine` (a_start_is_the_first_moment_both_curves_fit_not_the_later_of_their_earliest_starts,
# a_start_is_told_on_curve_hosts_only_and_only_where_both_sums_ever_have_room,
# the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it) are not ported:
# they need the engine and its scheduler.
#
# Differences from the Rust tests: `Fill`'s `partial_cmp` is the ordering
# operators; `fill_of_table` is the free function of `HostTable.fill`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.curve_room_book import Fill, fill_of_table
from js_placer.curve_table import HostTable
from js_placer.memory_charge import HostCharge
from js_placer.memory_room import FOR_LIFE_MS
from js_sizing import HostSum, JobCurve, JobTerm
from js_types import JobId

comptime GIB: UInt64 = 1 << 30


def _sum_of(terms: List[JobCurve], leases: UInt64, host: Int64) raises -> HostCharge:
    """The host sum of 100 GiB of room that holds `terms`, one job each,
    `leases` for the leases and `host` as the readings' correction."""
    var jobs = List[JobId]()
    var held = List[JobTerm]()
    for i in range(len(terms)):
        jobs.append(JobId.parse("job-" + String(i)))
        held.append(JobTerm(terms[i].copy()))
    return HostCharge(HostSum(held^, leases, host), jobs^, 100 * GIB, 0)


def _host(held: UInt64, secs: UInt64) raises -> HostCharge:
    """A host of 100 GiB whose running jobs hold `held` GiB for the first `secs`
    seconds ahead and nothing after, with nothing else in use."""
    var terms = List[JobCurve]()
    terms.append(JobCurve.held(held * GIB, secs * 1_000))
    return _sum_of(terms, 0, 0)


def _job(gib: UInt64, secs: UInt64) -> JobCurve:
    """A job that holds `gib` for `secs` seconds."""
    return JobCurve.held(gib * GIB, secs * 1_000)


def _held_at(spans: List[Tuple[Int, Int]]) raises -> HostCharge:
    """A host of 100 GiB whose running jobs hold 70 GiB for the seconds from
    `from` to `to` of each of `spans`, a term each, and nothing else."""
    var terms = List[JobCurve]()
    for i in range(len(spans)):
        var points = List[UInt64]()
        for second in range(spans[i][1]):
            points.append(70 * GIB if second >= spans[i][0] else UInt64(0))
        terms.append(JobCurve(1_000, 0, points^))
    return _sum_of(terms, 0, 0)


def _is(found: Optional[UInt64], expected: UInt64) raises:
    assert_true(Bool(found))
    assert_equal(found.value(), expected)


def _none(found: Optional[UInt64]) raises:
    assert_false(Bool(found))


# Asserts that a fill compares as the fraction it is: a third below a half, two
# quarters equal to one half, and a limit of 0 read as 1, so nothing of nothing
# is empty and 5 of nothing is fuller than 4 of 1. Catches a fill compared by
# what it uses alone, or by its limit alone, and one that divides by a limit of
# 0.
def test_a_fill_compares_as_the_share_of_its_limit_it_takes() raises:
    assert_true(Fill.new(1, 3) < Fill.new(1, 2))
    assert_true(Fill.new(2, 4) == Fill.new(1, 2))
    assert_true(Fill.new(3, 4) > Fill.new(2, 3))
    assert_true(Fill.new(0, 0) == Fill.new(0, 5))
    assert_true(Fill.new(5, 0) > Fill.new(4, 1))
    assert_true(Fill.new(1, 2) <= Fill.new(1, 2))
    assert_true(Fill.new(1, 2) >= Fill.new(1, 2))
    assert_false(Fill.new(1, 2) < Fill.new(1, 2))
    assert_false(Fill.new(1, 2) > Fill.new(1, 2))
    assert_true(Fill.new(1, 2) != Fill.new(1, 3))
    assert_true(Fill.new(1, 3) <= Fill.new(1, 2))
    assert_true(Fill.new(1, 2) >= Fill.new(1, 3))
    # A product of two `UInt64`s that does not fit one is compared exactly.
    assert_true(Fill.new(UInt64.MAX, UInt64.MAX - 1) > Fill.new(UInt64.MAX - 1, UInt64.MAX))


# Asserts that a host's memory fill is the fullest its sum gets over the job's
# curve with the job added, of its schedulable memory: 60 GiB held for 10 s and a
# job of 30 GiB fill the host to 90 of its 100 GiB, the same as a host holding 90
# GiB with nothing added; a job of 50 GiB over a host holding 60 fills it past its
# limit (110 of 100); a job that starts after the host's term has ended (a curve
# of 10 s of nothing and then 30 GiB) adds its 30 GiB to what the host holds
# then, 0, so the host is fullest, at 60 GiB, while the job is still using
# nothing; and a host with no job at all reads its leases and the readings'
# correction. Catches a fill of the host's sum alone, of the job's alone, or of
# the host's sum at its emptiest offset.
def test_a_hosts_memory_fill_is_its_fullest_offset_with_the_job_added() raises:
    var busy = _host(60, 10)
    assert_equal(busy.fullest(_job(30, 30)), 90 * GIB)
    assert_equal(_host(90, 10).fullest(JobCurve()), 90 * GIB)
    assert_equal(busy.fullest(_job(50, 5)), 110 * GIB)
    var late_points = List[UInt64]()
    late_points.append(0)
    late_points.append(30 * GIB)
    var late = JobCurve(10_000, 0, late_points^)
    assert_equal(busy.fullest(late), 60 * GIB)
    var bare = _sum_of(List[JobCurve](), GIB, Int64(2 * GIB))
    assert_equal(bare.fullest(JobCurve()), 3 * GIB)
    assert_true(Fill.new(bare.fullest(JobCurve()), bare.limit()) == Fill.new(3 * GIB, 100 * GIB))


# Asserts the first start from which a job's memory curve fits a host's sum: at
# once when it fits now (60 GiB held, a job of 40); from 20 s when 70 GiB are held
# for the next 20 s (the boundary: 70 + 40 is over the 100 GiB, 0 + 40 is not),
# and from 128 s when they are held for 128; from no start when the 70 GiB are
# held for the life of a job that named its memory, nor when the job alone is
# above the host. A job's curve is shifted to its start: beside 70 GiB held from
# 5 s to 10 s only, a job of 40 GiB for 2 s fits at once, and one of 40 GiB for 60
# s only from 10 s. Catches a start read from the host's sum now alone, one that
# does not shift the job's curve, and one that tells a start where a job charged
# for its life ends.
def test_a_jobs_memory_start_is_the_first_offset_from_which_it_fits_at_every_point() raises:
    _is(_host(60, 20).earliest(_job(40, 60), 0), 0)
    _is(_host(70, 20).earliest(_job(40, 60), 0), 20_000)
    _is(_host(70, 128).earliest(_job(40, 60), 0), 128_000)
    var for_life_terms = List[JobCurve]()
    for_life_terms.append(JobCurve.held(70 * GIB, FOR_LIFE_MS))
    var for_life = _sum_of(for_life_terms, 0, 0)
    _none(for_life.earliest(_job(40, 60), 0))
    _none(_host(0, 0).earliest(_job(101, 60), 0))
    var spans = List[Tuple[Int, Int]]()
    spans.append((5, 10))
    var middle = _held_at(spans)
    _is(middle.earliest(_job(40, 2), 0), 0)
    _is(middle.earliest(_job(40, 60), 0), 10_000)


# Asserts that a start shifts a job's curve over the host's later terms by its
# age: beside 70 GiB held for the first 60 s and again from 128 s to 192 s, a job
# of 40 GiB for 2 s fits from 60 s, where the first has ended and its 2 s end
# before 128 s, while one of 200 s fits only from 192 s, when the second has ended
# too. Catches a shift that reads the host's sum at the job's own offset rather
# than at its shifted one, and one that lets a job's later points pass a term the
# host holds.
def test_a_jobs_memory_start_reads_the_hosts_later_terms_at_the_jobs_shifted_age() raises:
    var spans = List[Tuple[Int, Int]]()
    spans.append((0, 60))
    spans.append((128, 192))
    var held = _held_at(spans)
    _is(held.earliest(_job(40, 2), 0), 60_000)
    _is(held.earliest(_job(40, 200), 0), 192_000)


# Asserts a job whose first points are 0 is not told a start by a job charged for
# its life: beside 70 GiB held for life, a job of 40 GiB whose first 10 s are 0
# fits from no start, where the end of the held job less the job's own 10 s would
# be a start, and beside 70 GiB held for 20 s it fits from 10 s, the start at which
# its first point above 0 comes where they have ended. Catches a start that is
# only where a job charged for its life ends, reached by the leading points of 0.
def test_a_job_with_leading_zero_points_is_told_no_start_where_a_job_for_life_ends() raises:
    var points = List[UInt64]()
    points.append(0)
    points.append(40 * GIB)
    var late = JobCurve(10_000, 0, points^)
    var for_life_terms = List[JobCurve]()
    for_life_terms.append(JobCurve.held(70 * GIB, FOR_LIFE_MS))
    var for_life = _sum_of(for_life_terms, 0, 0)
    _none(for_life.earliest(late, 0))
    _is(_host(70, 20).earliest(late, 0), 10_000)
    _is(_host(70, 20).earliest(JobCurve(), 0), 0)


# Asserts what a job's term is at an offset is told for the jobs of the sum alone:
# the term of the job named is its curve there, and a job that is no term of the
# sum has none, so it is not told as a term of 0. Catches an absent job read as
# the first term's, or as holding nothing.
def test_a_job_that_is_no_term_of_the_sum_has_no_term_at_any_offset() raises:
    var held = _host(60, 20)
    var named = JobId.parse("job-0")
    _is(held.job_at(named, 0), 60 * GIB)
    _is(held.job_at(named, 20_000), 0)
    _none(held.job_at(JobId.parse("absent"), 0))


# Asserts the fill of a host's CPU table is its fullest sum with the job added of
# the host's cores, and that a job above the cores is held to them first: 2 cores
# held and a job of 9 cores fill the 4-core host to 6 cores, not 11. Catches a
# fill that reads the job's curve unheld, or the limit as anything but the cores.
def test_the_fill_of_a_cpu_table_is_its_fullest_sum_of_its_cores() raises:
    var terms = List[JobTerm]()
    terms.append(JobTerm(JobCurve.held(2_000, 10_000)))
    var table = HostTable.new(HostSum(terms^, 0, 0), 4_000)
    assert_true(fill_of_table(table, JobCurve.held(1_000, 5_000)) == Fill.new(3_000, 4_000))
    assert_true(fill_of_table(table, JobCurve.held(9_000, 5_000)) == Fill.new(6_000, 4_000))
    assert_true(fill_of_table(table, JobCurve()) == Fill.new(2_000, 4_000))


def main() raises:
    test_a_fill_compares_as_the_share_of_its_limit_it_takes()
    test_a_hosts_memory_fill_is_its_fullest_offset_with_the_job_added()
    test_a_jobs_memory_start_is_the_first_offset_from_which_it_fits_at_every_point()
    test_a_jobs_memory_start_reads_the_hosts_later_terms_at_the_jobs_shifted_age()
    test_a_job_with_leading_zero_points_is_told_no_start_where_a_job_for_life_ends()
    test_a_job_that_is_no_term_of_the_sum_has_no_term_at_any_offset()
    test_the_fill_of_a_cpu_table_is_its_fullest_sum_of_its_cores()
    print("test_curve_fill: PASS")
