# =============================================================================
# test_curve_table_more.mojo: the waiting job added to a copy of a host's table, the table's
# live-job totals and the view of its sum.
#
# Covers `HostTable.with_waiter`, `HostTable.with_terms` and `HostTable.view` of
# js_placer/curve_table.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.curve_table import HostTable
from js_placer.curves import SumView, TermSource, TermTotals
from js_sizing import HostSum, JobCurve, JobTerm, Peak

# A host of 88 cores.
comptime CORES: UInt64 = 88_000


# A curve of points of 1 s.
def _curve(*values: UInt64) -> JobCurve:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return JobCurve(1_000, 0, out^)


# The two figures of a term total.
def _pair(first: UInt64, second: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(first)
    out.append(second)
    return out^


# The table of a host of `CORES` whose sum is of `terms`, `leases` and a host term of `host`.
def _table(var terms: List[JobTerm], leases: UInt64, host: Int64) -> HostTable:
    return HostTable.new(HostSum(terms^, leases, host), CORES)


# Asserts a waiting job is in the returned table from its start on, held to the host's cores, and
# the table it was added to is unchanged: a host leased 1000 m with a waiter of 100 000 m then
# 5000 m, starting at 2000 ms, totals 1000 m before 2000 ms, 89 000 m (the term held to 88 000 m)
# at 2000 ms, 6000 m at 3000 ms and 1000 m from 4000 ms, with its peak 89 000 m at 2000 ms; the
# original keeps 1000 m at every one of those offsets. Catches a waiter that counts before its
# start, one not held to the cores, and one added to the table it was read from.
def test_a_waiting_job_is_in_the_copy_from_its_start_held_to_the_cores() raises:
    var host = _table(List[JobTerm](), 1_000, 0)
    var waited = host.with_waiter(_curve(100_000, 5_000), 2_000)
    assert_equal(waited.total_at(0), UInt64(1_000))
    assert_equal(waited.total_at(1_000), UInt64(1_000))
    assert_equal(waited.total_at(2_000), UInt64(89_000))
    assert_equal(waited.total_at(3_000), UInt64(6_000))
    assert_equal(waited.total_at(4_000), UInt64(1_000))
    assert_true(waited.peak() == Peak(total=89_000, at_ms=2_000))
    assert_equal(waited.cores, CORES)
    assert_equal(waited.leases(), UInt64(1_000))
    assert_equal(host.total_at(0), UInt64(1_000))
    assert_equal(host.total_at(2_000), UInt64(1_000))
    assert_equal(host.total_at(3_000), UInt64(1_000))
    assert_true(host.peak() == Peak(total=1_000, at_ms=0))


# Asserts a waiter that starts now and a waiter on a host with jobs add to what is there: a host
# whose job holds 80 000 m for 2 s and is leased 500 m, with a waiter of 4000 m for 1 s starting
# at 1000 ms, totals 80 500 m at 0 and 84 500 m at 1000 ms, and one starting at 0 totals 84 500 m
# at 0. Catches a waiter that replaces the jobs of the table and a start of 0 that is not now.
def test_a_waiting_job_adds_to_the_jobs_already_in_the_table() raises:
    var terms = List[JobTerm]()
    terms.append(JobTerm(_curve(80_000, 80_000)))
    var host = _table(terms^, 500, 0)
    var later = host.with_waiter(_curve(4_000), 1_000)
    assert_equal(later.total_at(0), UInt64(80_500))
    assert_equal(later.total_at(1_000), UInt64(84_500))
    assert_equal(later.total_at(2_000), UInt64(500))
    var now = host.with_waiter(_curve(4_000), 0)
    assert_equal(now.total_at(0), UInt64(84_500))
    assert_equal(now.total_at(1_000), UInt64(80_500))
    assert_equal(host.total_at(1_000), UInt64(80_500))


# Asserts the copy keeps the live-job totals of the table it came from: a table given totals of
# [3, 4] for the class source still holds them after a waiter is added, and the original is not
# touched by it. Catches a waiter that drops the table's totals.
def test_a_waiting_job_keeps_the_terms_of_the_table() raises:
    var totals = TermTotals()
    totals.insert(TermSource.Class, _pair(3, 4))
    var host = _table(List[JobTerm](), 0, 0).with_terms(totals^)
    var waited = host.with_waiter(_curve(1_000), 0)
    assert_equal(len(waited.terms), 1)
    assert_true(waited.terms.get(TermSource.Class).value() == _pair(3, 4))
    assert_equal(len(host.terms), 1)


# Asserts the totals given are the table's, and the sum, the cores and the limit are not
# touched: a table with no totals given the class totals [10, 20] and the flat totals [1, 2]
# holds those two entries, a second call replaces both with the target totals [5, 6], and the
# sum (1000 m of leases) and the cores stay. Catches totals merged with the earlier ones, totals
# dropped, and a sum or cores changed by them.
def test_the_terms_given_are_the_tables_and_replace_the_earlier_ones() raises:
    var host = _table(List[JobTerm](), 1_000, 0)
    assert_equal(len(host.terms), 0)
    var first = TermTotals()
    first.insert(TermSource.Class, _pair(10, 20))
    first.insert(TermSource.Flat, _pair(1, 2))
    var with_first = host^.with_terms(first^)
    assert_equal(len(with_first.terms), 2)
    assert_true(with_first.terms.get(TermSource.Class).value() == _pair(10, 20))
    assert_true(with_first.terms.get(TermSource.Flat).value() == _pair(1, 2))
    assert_false(Bool(with_first.terms.get(TermSource.Kind)))
    var second = TermTotals()
    second.insert(TermSource.Target, _pair(5, 6))
    var with_second = with_first^.with_terms(second^)
    assert_equal(len(with_second.terms), 1)
    assert_true(with_second.terms.get(TermSource.Target).value() == _pair(5, 6))
    assert_false(Bool(with_second.terms.get(TermSource.Class)))
    assert_equal(with_second.cores, CORES)
    assert_equal(with_second.limit(), CORES)
    assert_equal(with_second.total_at(0), UInt64(1_000))


def _assert_view(view: SumView, now: UInt64, max: UInt64, offset: UInt64) raises:
    assert_equal(view.now, now)
    assert_equal(view.max, max)
    assert_equal(view.max_offset_ms, offset)


# Asserts the view is the total now, the largest total and the offset it is first reached at: a
# host leased 2000 m whose job holds 80 000 m for seconds 1 and 2 views as 2000 m now, 82 000 m
# at most, first at 1000 ms; a host with nothing on it views as 0, 0 and 0; and a host whose
# reading is 1000 m below a job reporting 16 000 m against a curve of 10 000 m views its total now
# as the 15 000 m the sum has at 0, its largest total the 16 000 m the report is held at once the
# host term has faded (62 000 ms). Catches a view whose now is the largest total, whose offset
# is the last one at which the largest total holds, and one that leaves the correction out.
def test_the_view_is_the_total_now_the_largest_total_and_where_it_first_is() raises:
    var terms = List[JobTerm]()
    terms.append(JobTerm(_curve(0, 80_000, 80_000)))
    var busy = _table(terms^, 2_000, 0)
    _assert_view(busy.view(), 2_000, 82_000, 1_000)
    var empty = _table(List[JobTerm](), 0, 0)
    _assert_view(empty.view(), 0, 0, 0)
    var reporting = List[JobTerm]()
    reporting.append(JobTerm.reported(JobCurve.held(10_000, 100_000), 16_000))
    var corrected = _table(reporting^, 0, -1_000)
    var view = corrected.view()
    assert_equal(view.now, UInt64(15_000))
    assert_equal(view.now, corrected.total_at(0))
    assert_equal(view.max, UInt64(16_000))
    assert_equal(view.max_offset_ms, UInt64(62_000))
    assert_equal(view.max, corrected.peak().total)
    assert_equal(view.max_offset_ms, corrected.peak().at_ms)


def main() raises:
    test_a_waiting_job_is_in_the_copy_from_its_start_held_to_the_cores()
    test_a_waiting_job_adds_to_the_jobs_already_in_the_table()
    test_a_waiting_job_keeps_the_terms_of_the_table()
    test_the_terms_given_are_the_tables_and_replace_the_earlier_ones()
    test_the_view_is_the_total_now_the_largest_total_and_where_it_first_is()
    print("test_curve_table_more: PASS")
