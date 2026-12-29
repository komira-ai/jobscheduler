# =============================================================================
# test_sizes_retried.mojo: the memory of a job the job service ran again after a kill
# at its own memory limit: the job books at least what the kill asked for, held at
# the host; the kill teaches its class from the attempt history once, while the
# attempt is the job's current one; a kill that ends the job raises its class by what
# it held.
#
# Ported from crates/js-sched-placer/src/sizes_retried_tests.rs.
#
# A Rust `Duration` is a `UInt64` of nanoseconds (`SEC` is one second).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AttemptRecord,
    Booked,
    EndReason,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    Needs,
    Output,
    StartFailure,
)
from js_state import StoreTime
from js_sizing import Bounds, Day, GIB
from js_types import RetryPolicy
from js_types.sched import Resources
from js_placer import ColdSize, JobSizes, bounds_of, observe, sized, set_bounds
from js_placer.testing import Tables, host
from js_placer.testing_sizes import (
    booked,
    capacity,
    needs,
    of_class,
    output,
    ran,
    size,
)

comptime SEC: UInt64 = 1_000_000_000


def _cold() -> ColdSize:
    """The cold size of these tests: two cores and 4 GiB."""
    return ColdSize(2000, 4 * GIB)


def _sizes() -> JobSizes:
    """Sizes with the cold size on one host of 32 cores and 16 GiB."""
    var sizes = JobSizes.with_cold(_cold())
    var hosts = List[Resources]()
    hosts.append(capacity(32_000, 16 * GIB))
    set_bounds(sizes, bounds_of(hosts))
    return sizes^


def _killed() -> AttemptRecord:
    """The end of an attempt the kernel killed at its own memory limit."""
    return AttemptRecord.of_end(JobEnd.memory(Optional[Int32](Int32(137)), Output()))


def _placed(
    mut tables: Tables, id: String, class_: String, booking: Booked, run: Bool
) raises -> JobRecord:
    """The job `id` of the class `class_`, which leaves its memory and CPU to the history,
    placed on host `a` booked as `booking`, running when `run`; the record as it is then."""
    _ = tables.submit_with(id, of_class(class_, needs(0, 0)))
    var job_id = JobId.parse(id)
    var placed = tables.jobs.place(job_id, host("a"), booking)
    if not run:
        return placed[0].copy()
    _ = tables.jobs.transition(job_id, JobState.Placed, JobState.Starting)
    return tables.jobs.transition(job_id, JobState.Starting, JobState.Running)


def _floored(
    sizes: JobSizes, job: JobRecord, floor: Optional[UInt64], asked: Needs
) raises -> Tuple[UInt64, UInt64]:
    """What `sizes` books for a copy of `job` that asks `asked` and whose retry keeps the least
    memory `floor`."""
    var copy = job.copy()
    copy.retry_memory_bytes = floor
    copy.spec.needs = asked.copy()
    return size(sizes, copy)


def _is(got: Tuple[UInt64, UInt64], cpu: UInt64, memory: UInt64) -> Bool:
    """Whether `got` is (`cpu`, `memory`)."""
    return got[0] == cpu and got[1] == memory


# Asserts that a job the service ran again for memory books at least what the kill asked for
# when the history would book less (the cold 4 GiB here), its class's booking when that is more,
# and all of the largest host when the kill asked for more than it has; a job that names its
# memory is booked as named, its CPU sized as before. Catches a retry booked by the class alone
# (killed again at the same size), one booked past the largest host (placed nowhere), and a
# named memory changed.
def test_a_job_run_again_for_memory_books_at_least_what_its_kill_asked_for_held_at_the_host() raises:
    var sizes = _sizes()
    var tables = Tables()
    var job = _placed(tables, "job", "c", booked(1000, GIB), False)
    var sized_needs = needs(0, 0)
    assert_true(_is(_floored(sizes, job, Optional[UInt64](), sized_needs), 2000, 4 * GIB))
    assert_true(
        _is(_floored(sizes, job, Optional[UInt64](6 * GIB), sized_needs), 2000, 6 * GIB)
    )
    assert_true(
        _is(_floored(sizes, job, Optional[UInt64](2 * GIB), sized_needs), 2000, 4 * GIB)
    )
    assert_true(
        _is(_floored(sizes, job, Optional[UInt64](20 * GIB), sized_needs), 2000, 16 * GIB)
    )
    assert_true(
        _is(_floored(sizes, job, Optional[UInt64](6 * GIB), needs(1500, 0)), 1500, 6 * GIB)
    )
    assert_true(
        _is(
            _floored(sizes, job, Optional[UInt64](6 * GIB), needs(0, 2 * GIB)),
            2000,
            2 * GIB,
        )
    )


# Asserts that the freed allocation of an attempt the service ran again for memory teaches its
# class a kill at its booking raised to what the kill asked for: the next job of the class books
# that (6 GiB), where it booked the cold 4 GiB before. Catches a kill that teaches nothing because
# the retry cleared the job's result, so the class books the size that killed it again.
def test_a_kill_run_again_for_memory_raises_the_next_job_of_its_class() raises:
    var tables = Tables()
    var booking = booked(1000, 2 * GIB)
    var job = _placed(tables, "killed", "c", booking, True)
    var queued = tables.jobs.retry_for_memory(job.id, _killed(), 2 * GIB, 6 * GIB)
    var next = _placed(tables, "next", "c", booking, False)
    var sizes = _sizes()
    var cold = size(sizes, next)
    assert_true(_is(cold, 2000, 4 * GIB), "cold before the kill")
    assert_true(observe(sizes, queued, booking), "the kill taught nothing")
    var raised = size(sizes, next)
    assert_true(_is(raised, 2000, 6 * GIB))


# Asserts that a job's record teaches no kill when it holds no attempt run again for memory as
# its current one: an attempt retried for a start that timed out, a kill for memory retried
# without the least memory a retry for memory keeps, a job run again for memory and
# placed again since (its current attempt is the next one; the kill's free was taught before the
# placement), an attempt that never ran, and an attempt that booked the whole host. Catches a
# kill taught twice, another retry taught as a kill, and a kill with no run time taught.
def test_only_the_current_attempt_run_again_for_memory_that_ran_teaches_a_kill() raises:
    var tables = Tables()
    var booking = booked(1000, 2 * GIB)
    var sizes = _sizes()
    var timed_out = _placed(tables, "timed-out", "c", booking, True)
    var spec = timed_out.spec.copy()
    spec.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=3,
            initial_backoff_ns=Optional[UInt64](),
            max_backoff_ns=Optional[UInt64](),
        )
    )
    _ = tables.submit_with("policy", spec^)
    var policy = JobId.parse("policy")
    _ = tables.jobs.place(policy, host("a"), booking)
    var start_failed = AttemptRecord.of_end(
        JobEnd.failed_to_start(StartFailure.StartTimeout)
    )
    var not_before = StoreTime(1 * SEC)
    var retried = tables.jobs.retry_txn(policy, start_failed^, not_before)
    assert_false(observe(sizes, retried, booking), "a start that timed out")
    # A kill for memory the policy retried (as no server does) carries no least memory to teach.
    _ = tables.jobs.free(policy, EndReason.StartTimeout)
    _ = tables.jobs.place(policy, host("a"), booking)
    _ = tables.jobs.transition(policy, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(policy, JobState.Starting, JobState.Running)
    var by_policy = tables.jobs.retry_txn(policy, _killed(), not_before)
    assert_false(Bool(by_policy.retry_memory_bytes))
    assert_false(observe(sizes, by_policy, booking), "a kill with no least memory")

    var moved = _placed(tables, "moved", "c", booking, True)
    _ = tables.jobs.retry_for_memory(moved.id, _killed(), 2 * GIB, 6 * GIB)
    _ = tables.jobs.free(moved.id, EndReason.Memory)
    var again = tables.jobs.place(moved.id, host("a"), booking)
    assert_false(observe(sizes, again[0], booking), "an attempt placed since")

    var unstarted = _placed(tables, "unstarted", "c", booking, False)
    var unstarted_retry = tables.jobs.retry_for_memory(
        unstarted.id, _killed(), 2 * GIB, 6 * GIB
    )
    assert_false(observe(sizes, unstarted_retry, booking), "an attempt that never ran")

    var whole = _placed(tables, "whole", "c", booking, True)
    var whole_retry = tables.jobs.retry_for_memory(
        whole.id, _killed(), 2 * GIB, 6 * GIB
    )
    assert_false(observe(sizes, whole_retry, Booked.whole_host()), "a whole host")
    var next = _placed(tables, "next", "c", booking, False)
    var got = size(sizes, next)
    assert_true(_is(got, 2000, 4 * GIB), "no kill was taught: a taught one books 6 GiB")


# Asserts that a kill that ends the job raises its class to twice the larger of its booking and
# the most it held: a 2 GiB booking killed holding 3 GiB books the next job of its class 6 GiB,
# not the 4 GiB its booking alone gives. Catches the peak at the kill read as the job's need.
def test_a_kill_that_ends_the_job_raises_its_class_by_the_most_it_held() raises:
    var tables = Tables()
    var killed = JobEnd.memory(Optional[Int32](Int32(137)), output(3 * GIB, 5 * SEC))
    var booking = booked(1000, 2 * GIB)
    var job = ran(tables, "killed", Optional[String](), of_class("c", needs(0, 0)), booking, killed^)
    var sizes = _sizes()
    assert_true(observe(sizes, job, booking))
    var next = _placed(tables, "next", "c", booking, False)
    var got = size(sizes, next)
    assert_true(_is(got, 2000, 6 * GIB))


def main() raises:
    test_a_job_run_again_for_memory_books_at_least_what_its_kill_asked_for_held_at_the_host()
    test_a_kill_run_again_for_memory_raises_the_next_job_of_its_class()
    test_only_the_current_attempt_run_again_for_memory_that_ran_teaches_a_kill()
    test_a_kill_that_ends_the_job_raises_its_class_by_the_most_it_held()
    print("test_sizes_retried: PASS")
