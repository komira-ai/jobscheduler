# =============================================================================
# test_retry_settle.mojo: the commit of a retry (`retry`) and the two
# settlements of `end_or_retry`, on the job tables alone.
#
# The port of the `end_or_retry_*`, `retry_*` and host-memory tests of
# crates/js-lease-server/src/job_retry_tests.rs.
#
# Differences from the Rust tests: the sink is a `PassMetrics`; the job tables
# are a `js_jobs_suite` rig, jobs are placed on `h1` booking 1 GiB, and a
# `Duration` is nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationStep,
    AttemptRecord,
    Booked,
    EndReason,
    Exclusion,
    FARM_REQUEUES,
    JobEnd,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    Needs,
    Output,
    ResultReason,
    StartFailure,
)
from js_jobs_suite.fixtures import full_spec, host
from js_jobs_suite.harness import Rig, rig
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import AttemptEnd, Resources, RetryPolicy, decide

from js_server_passes.metrics import PassMetrics, RetryOutcome
from js_server_passes.retry import (
    Next,
    Settled,
    end_or_retry,
    next,
    retry,
)

from js_server_passes.testing import outcomes

comptime _Rig = Rig[FakeBackend]


def _new() raises -> _Rig:
    """A job store over a fresh fake on a manual clock, with a store wrapper
    that can fail a commit or a read."""
    return rig(FakeBackend(Flaw.NONE))


def _policy(max_attempts: UInt32) -> RetryPolicy:
    """A policy of `max_attempts` attempts with the default waits."""
    return RetryPolicy(
        max_attempts=max_attempts,
        initial_backoff_ns=Optional[UInt64](),
        max_backoff_ns=Optional[UInt64](),
    )


def _spec(retry: Optional[RetryPolicy]) -> JobSpec:
    """A job that runs `run --fast` under `retry`, declaring no port, so any
    number of them share a host."""
    var spec = full_spec()
    spec.ports.clear()
    spec.host_ports.clear()
    spec.retry = retry.copy()
    return spec^


def _sized(retry: Optional[RetryPolicy]) raises -> JobSpec:
    """`_spec` with its memory and CPU left to the history."""
    var spec = _spec(retry)
    spec.needs = Needs.shape(Resources.new(0, 0, 0, Optional[String]()))
    return spec^


def _booked(memory: UInt64) -> Booked:
    """A share of the host that books `memory` bytes."""
    return Booked.shape(1500, memory, UInt64(2) << 30, 0, 0)


def _placed(
    r: _Rig, name: String, on: String, spec: JobSpec, booked: Booked
) raises -> JobRecord:
    """Records the job `name` with `spec` and places it on `on` with `booked`;
    its record."""
    var id = r.queue_spec(name, spec)
    _ = r.jobs.place(id, host(on), booked)
    return r.jobs.get_job(id).value().copy()


def _run(r: _Rig, id: JobId) raises -> JobRecord:
    """Moves the placed job `id` to running."""
    _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    return r.jobs.transition(id, JobState.Starting, JobState.Running)


def _on_h1(
    r: _Rig, name: String, retry: Optional[RetryPolicy]
) raises -> JobRecord:
    """The job `name` placed on `h1` under `retry`."""
    return _placed(r, name, "h1", _spec(retry), _booked(UInt64(1) << 30))


def _running(
    r: _Rig, name: String, retry: Optional[RetryPolicy]
) raises -> JobRecord:
    """The job `name` placed on `h1` under `retry` and running."""
    var job = _on_h1(r, name, retry)
    return _run(r, job.id)


def _reread(r: _Rig, id: JobId) raises -> JobRecord:
    """The record of the job `id`."""
    return r.jobs.get_job(id).value().copy()


def _exited(code: Int32) -> JobEnd:
    """An exit with `code`."""
    return JobEnd.exited(code, Output())


def _host_memory_end() -> JobEnd:
    """The kernel's end of an attempt for its host's memory, exit status 137."""
    return JobEnd.host_memory(Optional[Int32](137), Output())


def _again(r: _Rig, id: JobId, on: String) raises -> JobRecord:
    """The queued job `id`, whose last attempt a retry ended, placed again on
    `on` once that attempt's allocation is freed, and running."""
    _ = r.jobs.free(id, EndReason.Exited)
    _ = r.jobs.place(id, host(on), _booked(UInt64(1) << 30))
    return _run(r, id)


def test_end_or_retry_retries_a_lost_host() raises:
    """A retry queues the job, puts the ended attempt into its history with its
    host, makes the next attempt placeable the wait after the store's now,
    moves the allocation to releasing. Catches a retry that does not queue."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "job-lost", Optional[RetryPolicy](_policy(3)))
    var now = r.jobs.now()
    var decision = decide(_policy(3), AttemptEnd.HostLost(), 1, job.id)
    assert_true(decision.is_retry())
    var settled = end_or_retry(r.jobs, job, JobEnd.lost(), metrics)
    assert_true(settled.is_retried())
    ref queued = settled.record
    assert_equal(queued.state, JobState.Queued)
    assert_true(queued.host is None)
    assert_equal(queued.attempt.number(), 1)
    assert_true(
        queued.attempt.retry_not_before().value()
        == now.saturating_add(decision.wait_ns)
    )
    var history = queued.attempt.history()
    assert_equal(len(history), 1)
    assert_true(history[0].host == host("h1"))
    assert_true(history[0].retried)
    assert_true(history[0].end == AttemptRecord.of_end(JobEnd.lost()))
    assert_true(queued.attempt.hosts().contains(host("h1")))
    assert_equal(_reread(r, job.id).state, JobState.Queued)
    var allocation = r.jobs.get_allocation(job.id).value().copy()
    assert_equal(allocation.step, AllocationStep.Releasing)
    assert_true(metrics.retried() == outcomes(RetryOutcome.HostLost, 1))
    assert_equal(metrics.exhausted(), 0)


def test_end_or_retry_retries_a_start_failure() raises:
    """A start that failed for a cause of the host retries, for a start timeout
    of a placed job and a refusal of a running one, each attempt kept in the
    history as it ended."""
    var r = _new()
    var metrics = PassMetrics()
    var timed_out = _on_h1(r, "job-timeout", Optional[RetryPolicy](_policy(2)))
    var end = JobEnd.failed_to_start(StartFailure.StartTimeout)
    var settled = end_or_retry(r.jobs, timed_out, end, metrics)
    assert_true(settled.is_retried())
    assert_true(
        _reread(r, timed_out.id).attempt.history()[0].end
        == AttemptRecord.of_end(end)
    )

    var held = _running(r, "job-refused", Optional[RetryPolicy](_policy(2)))
    var refusal = JobEnd.refused(
        StartFailure.AgentRefused, String("host-held: h1, h2")
    )
    settled = end_or_retry(r.jobs, held, refusal, metrics)
    assert_true(settled.is_retried())
    assert_equal(
        _reread(r, held.id)
        .attempt.history()[0]
        .end.start_failure_detail.value(),
        "host-held: h1, h2",
    )
    assert_true(metrics.retried() == outcomes(RetryOutcome.StartFailed, 2))
    assert_equal(metrics.exhausted(), 0)


def test_end_or_retry_ends_and_counts_an_exhausted_job() raises:
    """A retrying end on the last attempt ends the job as the end says, counts
    the exhausted attempts once and no retry. Catches an exhausted job left
    uncounted, or counted twice."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "job-spent", Optional[RetryPolicy](_policy(1)))
    var settled = end_or_retry(r.jobs, job, JobEnd.lost(), metrics)
    assert_true(settled.is_ended())
    assert_equal(settled.record.state, JobState.Lost)
    assert_equal(_reread(r, job.id).state, JobState.Lost)
    assert_equal(metrics.exhausted(), 1)
    assert_equal(len(metrics.retried()), 0)


def test_end_or_retry_requeues_a_job_with_no_policy_until_its_fourth_attempt_then_ends_it_lost() raises:
    """A job with no policy that a lost host ends is queued again at once, as
    the same job, `FARM_REQUEUES` times, each ended attempt in its history; the
    fourth attempt's loss ends the job lost; and a retry of that fourth
    attempt is refused and writes nothing. Catches a job with no policy ended
    by its first loss, requeued without bound, or requeued after its bound."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "job-bare-lost", Optional[RetryPolicy]())
    for round in range(1, Int(FARM_REQUEUES) + 1):
        var now = r.jobs.now()
        var settled = end_or_retry(r.jobs, job, JobEnd.lost(), metrics)
        assert_true(settled.is_retried(), "round " + String(round))
        ref queued = settled.record
        assert_true(queued.id == job.id)
        assert_equal(queued.state, JobState.Queued)
        assert_true(queued.attempt.retry_not_before().value() == now)
        assert_equal(len(queued.attempt.history()), round)
        job = _again(r, job.id, "h" + String(round + 1))
        assert_equal(Int(job.attempt.number()), round + 1)
    var refused = False
    try:
        _ = retry(r.jobs, job, JobEnd.lost(), 0, metrics)
    except e:
        refused = e.is_illegal_transition()
    assert_true(refused)
    assert_equal(_reread(r, job.id).state, JobState.Running)
    var settled = end_or_retry(r.jobs, job, JobEnd.lost(), metrics)
    assert_true(settled.is_ended())
    assert_equal(settled.record.state, JobState.Lost)
    assert_true(
        metrics.retried() == outcomes(RetryOutcome.HostLost, Int(FARM_REQUEUES))
    )
    assert_equal(metrics.exhausted(), 1)


def test_end_or_retry_counts_nothing_for_an_end_that_is_not_exhaustion() raises:
    """An end that never retries ends the job with nothing counted, and so
    does a job's own failure under no policy. Catches an exit counted as
    exhaustion."""
    var r = _new()
    var metrics = PassMetrics()
    var exits = _running(r, "job-exit", Optional[RetryPolicy](_policy(3)))
    var settled = end_or_retry(r.jobs, exits, _exited(1), metrics)
    assert_true(settled.is_ended())
    assert_equal(settled.record.state, JobState.Failed)

    var bare = _running(r, "job-bare", Optional[RetryPolicy]())
    settled = end_or_retry(r.jobs, bare, _exited(1), metrics)
    assert_true(settled.is_ended())
    assert_equal(settled.record.state, JobState.Failed)
    assert_equal(metrics.exhausted(), 0)
    assert_equal(len(metrics.retried()), 0)


def test_end_or_retry_does_not_count_an_end_another_writer_made() raises:
    """An end another writer made first is kept, and is not counted as
    exhaustion by this one. Catches a double count of one job's end."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "job-raced", Optional[RetryPolicy](_policy(1)))
    _ = r.jobs.end_job(job.id, _exited(1))
    var settled = end_or_retry(r.jobs, job, JobEnd.lost(), metrics)
    assert_true(settled.is_ended())
    assert_equal(settled.record.state, JobState.Failed)
    assert_equal(metrics.exhausted(), 0)
    assert_equal(len(metrics.retried()), 0)


def test_retry_of_a_job_that_cannot_retry_is_refused() raises:
    """A retry of a job that is not live, or has no attempt left, is refused as
    an illegal move to queued, writes nothing and counts nothing. Catches a
    retry of a job that ended, which would resurrect it."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "job-done", Optional[RetryPolicy](_policy(3)))
    var over = r.jobs.end_job(job.id, _exited(1))
    var refused = False
    try:
        _ = retry(r.jobs, over, JobEnd.lost(), 10_000_000_000, metrics)
    except e:
        refused = e.is_illegal_transition()
    assert_true(refused)
    assert_equal(_reread(r, job.id).state, JobState.Failed)

    var spent = _running(r, "job-spent", Optional[RetryPolicy](_policy(1)))
    refused = False
    try:
        _ = retry(r.jobs, spent, JobEnd.lost(), 10_000_000_000, metrics)
    except e:
        refused = e.is_illegal_transition()
    assert_true(refused)
    assert_equal(_reread(r, spent.id).state, JobState.Running)
    assert_equal(len(metrics.retried()), 0)


def test_end_or_retry_passes_on_a_store_failure_uncounted() raises:
    """A commit that fails is the caller's error and counts nothing, for a
    retry and for an end that would be counted exhausted. Catches a count made
    before the commit."""
    var r = _new()
    var metrics = PassMetrics()
    var retrying = _running(r, "job-fail-retry", Optional[RetryPolicy](_policy(3)))
    r.store[].fail_next()
    var failed = False
    try:
        _ = end_or_retry(r.jobs, retrying, JobEnd.lost(), metrics)
    except e:
        failed = e.is_store()
    assert_true(failed)
    assert_equal(_reread(r, retrying.id).state, JobState.Running)

    var spent = _running(r, "job-fail-end", Optional[RetryPolicy](_policy(1)))
    r.store[].fail_next()
    failed = False
    try:
        _ = end_or_retry(r.jobs, spent, JobEnd.lost(), metrics)
    except e:
        failed = e.is_store()
    assert_true(failed)
    assert_equal(_reread(r, spent.id).state, JobState.Running)
    assert_equal(len(metrics.retried()), 0)
    assert_equal(metrics.exhausted(), 0)


def test_retry_passes_on_a_clock_that_cannot_be_read() raises:
    """A store whose clock cannot be read fails a retry with the store's error
    before anything is written. Catches a retry made with a made-up time."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "job-clock", Optional[RetryPolicy](_policy(3)))
    r.store[].fail_clock(True)
    var failed = False
    try:
        _ = end_or_retry(r.jobs, job, JobEnd.lost(), metrics)
    except e:
        failed = e.is_store()
    r.store[].fail_clock(False)
    assert_true(failed)
    assert_equal(_reread(r, job.id).state, JobState.Running)
    assert_equal(len(metrics.retried()), 0)


def test_end_or_retry_retries_a_host_memory_end_however_often_and_never_fails_the_job() raises:
    """A job with no policy that names its memory, whose attempts the kernel
    ends for their host's memory, is queued again at once each time, however
    often, each attempt in its history with the host-memory reason and its exit
    status, its host barred, its booking left as its client gave it; and the
    attempt after them runs to its end and the job succeeds. Catches a
    host-memory end that fails the job at once or after a count of them, one
    that runs again on the host that ran short, and one that raises a booking
    its client gave."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "hm-unbounded", Optional[RetryPolicy]())
    var rounds = 6
    for round in range(1, rounds + 1):
        var now = r.jobs.now()
        var held_by = job.host.value().copy()
        var settled = end_or_retry(r.jobs, job, _host_memory_end(), metrics)
        assert_true(settled.is_retried(), "round " + String(round))
        ref queued = settled.record
        assert_true(queued.attempt.retry_not_before().value() == now)
        assert_equal(Int(queued.attempt.host_memory()), round)
        assert_true(queued.retry_memory_bytes is None)
        var history = queued.attempt.history()
        ref ended = history[len(history) - 1]
        assert_true(ended.end.reason.value() == ResultReason.HostMemory)
        assert_equal(ended.end.exit_code.value(), 137)
        assert_true(ended.retried)
        var bar = queued.prepare_bars.get(held_by)
        assert_true(bar is not None)
        assert_true(bar.value().is_until())
        job = _again(r, job.id, "h" + String(round + 1))
    var settled = end_or_retry(r.jobs, job, _exited(0), metrics)
    assert_true(settled.is_ended())
    assert_equal(settled.record.state, JobState.Succeeded)
    assert_equal(Int(settled.record.attempt.number()), rounds + 1)
    assert_true(metrics.retried() == outcomes(RetryOutcome.HostMemory, rounds))
    assert_equal(metrics.exhausted(), 0)


def test_a_host_memory_attempt_leaves_the_policy_its_whole_budget() raises:
    """A host-memory attempt does not count against the job's `max_attempts`:
    under a policy of two, after a host-memory retry, a lost host on attempt 2
    retries with the wait `decide` gives the policy's first attempt, and a lost
    host on attempt 3 ends the job as its attempts run out. Catches a
    host-memory attempt that eats the policy's budget, and a backoff computed
    from the attempt's own number."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running(r, "hm-budget", Optional[RetryPolicy](_policy(2)))
    var settled = end_or_retry(r.jobs, job, _host_memory_end(), metrics)
    assert_true(settled.is_retried())
    var second = _again(r, job.id, "h2")
    assert_equal(Int(second.attempt.number()), 2)
    var decision = decide(_policy(2), AttemptEnd.HostLost(), 1, job.id)
    assert_true(decision.is_retry())
    assert_equal(next(second, JobEnd.lost()), Next.retry(decision.wait_ns))
    settled = end_or_retry(r.jobs, second, JobEnd.lost(), metrics)
    assert_true(settled.is_retried())
    var third = _again(r, job.id, "h3")
    assert_equal(next(third, JobEnd.lost()), Next.end(True))
    var want = List[RetryOutcome]()
    want.append(RetryOutcome.HostMemory)
    want.append(RetryOutcome.HostLost)
    assert_true(metrics.retried() == want)


def main() raises:
    test_end_or_retry_retries_a_lost_host()
    test_end_or_retry_retries_a_start_failure()
    test_end_or_retry_ends_and_counts_an_exhausted_job()
    test_end_or_retry_requeues_a_job_with_no_policy_until_its_fourth_attempt_then_ends_it_lost()
    test_end_or_retry_counts_nothing_for_an_end_that_is_not_exhaustion()
    test_end_or_retry_does_not_count_an_end_another_writer_made()
    test_retry_of_a_job_that_cannot_retry_is_refused()
    test_end_or_retry_passes_on_a_store_failure_uncounted()
    test_retry_passes_on_a_clock_that_cannot_be_read()
    test_end_or_retry_retries_a_host_memory_end_however_often_and_never_fails_the_job()
    test_a_host_memory_attempt_leaves_the_policy_its_whole_budget()
    print("test_retry_settle: PASS")
