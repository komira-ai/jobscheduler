# =============================================================================
# test_sizes_teach_more.mojo: the second half of the tests of a teaching of the
# ended jobs read after the passes began (`begin_teaching`, `read_page`,
# `teach`, `learn_ended`): reads that fail, the newest runs a begin reads, and
# what a teaching holds of the pages it read. The job tables on the in-memory
# fake, every clock the test's; the reads are counted at the store, never timed.
#
# Ported from crates/js-sched-placer/src/sizes_teach_tests.rs (five of the last
# seven of its thirteen tests; the two that build the largest stores are in
# test_sizes_teach_bridge.mojo and test_sizes_teach_pages.mojo, and the first
# six are in test_sizes_teach.mojo and test_sizes_teach_farm.mojo; none is left
# out).
#
# Differences from the Rust code:
#   - The Rust tests drive a `SchedPlacer`; here each server is a `JobSizes`.
#     `_placer()` is Rust's `placer()` (the cold size of the module's tests, no
#     bounds known until a pass); `_pass` is Rust's `pass`: the bounds of the host
#     `a` are set, as the walk of a pass sets them, and then `sizes_pass` runs
#     (learn the freed runs, size and place the queued jobs, write the sizes).
#     The placer's own clock stands at 0 in every test, as in Rust.
#   - `history`, `cancelled`, `read_through`, `held_history`, `summaries` and
#     `teaching_text` are helpers of `testing_stored` (the Rust helpers of this
#     file; `teaching_text` is the Rust `format!("{teaching:?}")`).
#   - `runs` takes the end every run has as a value, where Rust took a closure
#     that made one.
#   - The Rust `assert!(.. .is_err())` is a `try` that records that the call
#     raised.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked
from js_sizing import Bounds
from js_types import JobId

from js_placer import (
    BRIDGE_PAGES,
    JobSizes,
    begin_teaching,
    freed,
    learn_ended,
    observe,
    set_bounds,
    teach,
)
from js_placer.sizes_teach_on import read_page
from js_placer.testing import Tables, at
from js_placer.testing_sizes import (
    GIB,
    MIB,
    MODULE_COLD,
    allocation,
    bounds,
    booked,
    exited,
    runs,
    sizes_pass,
    submit,
)
from js_placer.testing_stored import (
    cancelled,
    held_history,
    history,
    read_through,
    summaries,
    teaching_text,
)

comptime SECOND_NS: UInt64 = 1_000_000_000


def _placer() -> JobSizes:
    """Sizes of the cold size of this module's tests, with no host known: the
    bounds come with a pass."""
    return JobSizes.with_cold(MODULE_COLD)


def _pass(mut tables: Tables, mut sizes: JobSizes) raises -> List[JobId]:
    """One pass of `sizes` over `tables` with the host `a` open: its bounds are
    set as the walk sets them, and the jobs it placed are answered."""
    set_bounds(sizes, Optional[Bounds](bounds()))
    return sizes_pass(tables, sizes, at(0))


# Asserts that a teaching whose read fails after it kept a page teaches none of the ended jobs
# that page held (the four `build` runs among the first thousand jobs): its history is that of
# a placer that was taught nothing, and a job of `build` books its cold size. Catches a failed
# read that teaches the part of the history it read, which a later start could not repeat.
def test_a_read_that_fails_after_a_page_teaches_none_of_that_page() raises:
    var tables = Tables()
    _ = history(tables, 1000)
    var teacher = _placer()
    var teaching = begin_teaching(tables.jobs, teacher, at(0), 0)
    assert_true(read_page(teaching, tables.jobs, teacher))
    tables.store[].fail_read_after(0)
    var failed = False
    try:
        _ = read_page(teaching, tables.jobs, teacher)
    except:
        failed = True
    assert_true(failed, "the read fails")
    assert_equal(teaching.pages(), 1)
    assert_equal(teach(teacher, teaching^, at(0)), 0)
    var untaught = _placer()
    _ = freed(untaught, List[AllocationRecord]())
    assert_equal(held_history(teacher), held_history(untaught))
    submit(tables, "next", "build")
    _ = _pass(tables, teacher)
    assert_true(allocation(tables, "next") == booked(2000, 4 * GIB), "cold")


# Asserts that `learn_ended` answers the error of a read of the ended jobs that
# fails after the live allocations were read (the first scan of the jobs), and teaches none of
# them. Catches a failed read answered as a history taught.
def test_learning_the_ended_jobs_answers_a_failed_read_of_them() raises:
    var tables = Tables()
    _ = history(tables, 0)
    _ = tables.store[].take_reads()
    var probe = _placer()
    var _probe_teaching = begin_teaching(tables.jobs, probe, at(0), 0)
    var begun = len(tables.store[].take_reads())
    tables.store[].fail_read_after(begun)
    var learner = _placer()
    var failed = False
    try:
        _ = learn_ended(tables.jobs, learner, at(0))
    except:
        failed = True
    assert_true(failed, "the read fails")
    var untaught = _placer()
    _ = freed(untaught, List[AllocationRecord]())
    assert_equal(held_history(learner), held_history(untaught))


# Asserts that a pass placed before the read of the ended jobs has read a page books a class
# from the runs the store holds for it: the begin read the four 2 GiB runs of `build` among
# the newest freed allocations, so the first pass books a job of `build` from them (three cores
# and 2.75 GiB) and a job of `test`, a class with no run, from them as its client's typical
# run, though no host was known at the begin; and that the history once taught is the one a
# placer taught those four runs holds (the interim history is not kept). Catches a start
# whose jobs book the cold size until its read of every ended job ends, minutes on a farm.
def test_a_pass_before_the_ended_jobs_are_read_books_a_class_from_its_newest_runs() raises:
    var tables = Tables()
    var build = exited(0, 2 * GIB, 30 * SECOND_NS)
    var built = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), build)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), BRIDGE_PAGES)
    assert_equal(teaching.bridged(), 4)
    assert_equal(teaching.pages(), 0)
    submit(tables, "next", "build")
    submit(tables, "other", "test")
    assert_equal(len(_pass(tables, sizes)), 2)
    var learned = booked(3000, 11 * 256 * MIB)
    assert_true(allocation(tables, "next") == learned, "its class's runs")
    assert_true(allocation(tables, "other") == learned, "its client's runs")
    _ = read_through(teaching, tables.jobs, sizes)
    assert_equal(teach(sizes, teaching^, at(0)), 4)
    var reference = _placer()
    set_bounds(reference, sizes.bounds.copy())
    for i in range(len(built)):
        _ = observe(reference, built[i], booked(2000, 4 * GIB))
    assert_equal(summaries(sizes), summaries(reference))


# Asserts that a begin whose read of the newest runs fails still begins, with none of them
# taught: the next job of `build` books its cold size, as a start did before it read them.
# Catches a start refused, or a teaching not begun, for a read that only warms the sizes.
def test_a_begin_whose_read_of_the_newest_runs_fails_begins_with_none_of_them() raises:
    var tables = Tables()
    var build = exited(0, 2 * GIB, 30 * SECOND_NS)
    _ = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), build)
    # The begin reads the newest runs first: its first read is the scan of them.
    tables.store[].fail_read_after(0)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), BRIDGE_PAGES)
    assert_equal(teaching.bridged(), 0)
    submit(tables, "next", "build")
    _ = _pass(tables, sizes)
    assert_true(allocation(tables, "next") == booked(2000, 4 * GIB), "cold")


# Asserts that the ended jobs a page taught size no job until the teaching is taught: after the
# first of two pages, which holds the four 2 GiB runs of `build`, a job of `build` still books
# its cold size (the begin taught the interim history nothing), and once the teaching is read
# through and taught the next books from those runs (three cores and 2.75 GiB). Catches a page
# taught to the history the passes size from, which a read that stops or fails half way would
# leave taught in part.
def test_the_pages_read_size_no_job_until_the_teaching_is_taught() raises:
    var tables = Tables()
    var build = exited(0, 2 * GIB, 30 * SECOND_NS)
    _ = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), build)
    cancelled(tables, 1000)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    assert_true(read_page(teaching, tables.jobs, sizes))
    submit(tables, "during", "build")
    assert_equal(len(_pass(tables, sizes)), 1)
    assert_true(allocation(tables, "during") == booked(2000, 4 * GIB), "cold")
    assert_equal(read_through(teaching, tables.jobs, sizes), 2)
    assert_equal(teach(sizes, teaching^, at(0)), 4)
    submit(tables, "after", "build")
    assert_equal(len(_pass(tables, sizes)), 1)
    assert_true(allocation(tables, "after") == booked(3000, 11 * 256 * MIB))


def main() raises:
    test_a_read_that_fails_after_a_page_teaches_none_of_that_page()
    test_learning_the_ended_jobs_answers_a_failed_read_of_them()
    test_a_pass_before_the_ended_jobs_are_read_books_a_class_from_its_newest_runs()
    test_a_begin_whose_read_of_the_newest_runs_fails_begins_with_none_of_them()
    test_the_pages_read_size_no_job_until_the_teaching_is_taught()
    print("test_sizes_teach_more: PASS")
