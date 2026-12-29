# =============================================================================
# test_sizes_teach_cover.mojo: the order the ended jobs of a teaching are taught in, for the jobs
# that ended at once and for a job with no end time.
# Covers `end_order` and `_ended_order` of js_placer/sizes_teach.mojo.
#
# The tests are not in the Rust test files; each asserts a behaviour of the Rust code that its
# tests reach only for jobs that ended at different times.
# =============================================================================

from std.testing import assert_equal

from js_jobs.store.freed import FreedRun
from js_state import StoreTime

from js_placer.sizes_teach import end_order, sorted_by_end
from js_placer.testing import Tables
from js_placer.testing_sizes import GIB, booked, exited, runs

comptime SEC: UInt64 = 1_000_000_000


def _freed(mut tables: Tables) raises -> List[FreedRun]:
    """Three runs, the ids `t-0`, `t-1` and `t-2`, that ended at one time."""
    var ended = runs(tables, "t", 3, "build", booked(2000, 4 * GIB), exited(0, GIB, 10 * SEC))
    var out = List[FreedRun]()
    for i in range(len(ended)):
        var run = FreedRun(ended[i].copy(), booked(2000, 4 * GIB))
        run.job.ended_at = ended[0].ended_at.copy()
        out.append(run^)
    return out^


# Asserts that of two jobs that ended at the same time the one with the lower id is taught
# first, and that the same job is neither before nor after itself. Catches runs of one end time
# taught in the order the store returned them.
def test_jobs_that_ended_at_once_are_taught_in_the_order_of_their_ids() raises:
    var tables = Tables()
    var freed = _freed(tables)
    assert_equal(end_order(freed[0], freed[1]), -1)
    assert_equal(end_order(freed[1], freed[0]), 1)
    assert_equal(end_order(freed[1], freed[1]), 0)


# Asserts that a job with no end time is taught before any job with one, and before another with
# none only when its id is lower. Catches a job with no end time taught after the others.
def test_a_job_with_no_end_time_is_taught_before_the_jobs_that_have_one() raises:
    var tables = Tables()
    var freed = _freed(tables)
    freed[1].job.ended_at = Optional[StoreTime]()
    freed[2].job.ended_at = Optional[StoreTime]()
    assert_equal(end_order(freed[1], freed[0]), -1)
    assert_equal(end_order(freed[0], freed[1]), 1)
    assert_equal(end_order(freed[1], freed[2]), -1)
    assert_equal(end_order(freed[2], freed[1]), 1)
    var shuffled: List[FreedRun] = [freed[0].copy(), freed[2].copy(), freed[1].copy()]
    var order = sorted_by_end(shuffled)
    assert_equal(len(order), 3)
    assert_equal(order[0], 2)
    assert_equal(order[1], 1)
    assert_equal(order[2], 0)


def main() raises:
    test_jobs_that_ended_at_once_are_taught_in_the_order_of_their_ids()
    test_a_job_with_no_end_time_is_taught_before_the_jobs_that_have_one()
    print("test_sizes_teach_cover: PASS")
