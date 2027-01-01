# =============================================================================
# test_retry_memory.mojo: the retry for memory of `end_or_retry`: a kill at the
# job's own memory limit runs a job whose memory the history sizes again at
# once, whatever its policy, booking at least twice what it was killed at; the
# ends of the rule (a named memory, a kill below the booking, a cancel) end the
# job as before; the retries stop once the booking stops growing; a late
# report of the kill, and a store that fails, change nothing.
#
# The port of crates/js-lease-server/src/job_retry_memory_tests.rs.
#
# Differences from the Rust tests: the sink is a `PassMetrics`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    Booked,
    EndReason,
    JobEnd,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    Needs,
    Output,
    ResourceUsage,
    ResultReason,
)
from js_jobs_suite.fixtures import full_spec, host
from js_jobs_suite.harness import Rig, rig
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import Resources, RetryPolicy

from js_server_passes.metrics import PassMetrics, RetryOutcome
from js_server_passes.retry import end_or_retry
from js_server_passes.testing import outcomes

comptime _GIB: UInt64 = UInt64(1) << 30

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


def _killed(held: UInt64) -> JobEnd:
    """The end of an attempt the kernel killed at its own memory limit while
    its group held `held` bytes."""
    var output = Output()
    output.usage = Optional[ResourceUsage](
        ResourceUsage(
            cpu_time_ns=1_000_000_000,
            peak_memory_bytes=held,
            cpu_throttle=None,
            cpu_pressure_some_ns=None,
            cpu_peak=None,
            peak_swap_bytes=None,
            peak_open_files=None,
        )
    )
    return JobEnd.memory(Optional[Int32](137), output^)


def _running_at(
    r: _Rig, name: String, spec: JobSpec, memory: UInt64
) raises -> JobRecord:
    """The job `name` with `spec`, placed on `h1` booking `memory` bytes and
    running."""
    var job = _placed(r, name, "h1", spec, _booked(memory))
    return _run(r, job.id)


def _again(r: _Rig, id: JobId, memory: UInt64) raises -> JobRecord:
    """The queued job `id` run again: its last allocation freed, placed on `h1`
    booking `memory` bytes and running."""
    _ = r.jobs.free(id, EndReason.Memory)
    _ = r.jobs.place(id, host("h1"), _booked(memory))
    return _run(r, id)


def _booked_memory(r: _Rig, id: JobId) raises -> UInt64:
    """The memory the allocation of the job `id` books."""
    return r.jobs.get_allocation(id).value().booked.memory_bytes


def test_a_kill_of_a_history_sized_job_runs_it_again_at_once_with_more_memory_whatever_its_policy() raises:
    """A kill of a history-sized job at or above its booking queues its next
    attempt at once with no policy, a policy of one attempt and one of three
    alike: the next attempt books at least twice the most the attempt held, the
    attempt is kept as a retried kill for memory. Catches a kill for memory
    that still ends the job, one run again only under a policy, a wait before
    it, and a next booking of the booking alone."""
    var r = _new()
    var metrics = PassMetrics()
    var policies = List[Optional[RetryPolicy]]()
    policies.append(Optional[RetryPolicy]())
    policies.append(Optional[RetryPolicy](_policy(1)))
    policies.append(Optional[RetryPolicy](_policy(3)))
    for index in range(len(policies)):
        var job = _running_at(
            r, "job-" + String(index), _sized(policies[index].copy()), 2 * _GIB
        )
        var settled = end_or_retry(r.jobs, job, _killed(3 * _GIB), metrics)
        assert_true(settled.is_retried(), "the job ended")
        ref queued = settled.record
        assert_true(_reread(r, job.id) == queued)
        assert_equal(queued.state, JobState.Queued)
        assert_equal(queued.retry_memory_bytes.value(), 6 * _GIB)
        var history = queued.attempt.history()
        ref attempt = history[len(history) - 1]
        assert_true(
            queued.attempt.retry_not_before().value() == attempt.ended_at,
            "a wait before the next attempt",
        )
        assert_true(attempt.end.reason.value() == ResultReason.Memory)
        assert_true(attempt.retried)
    assert_true(metrics.retried() == outcomes(RetryOutcome.Memory, 3))
    assert_equal(metrics.exhausted(), 0)


def test_a_kill_the_rule_does_not_run_again_ends_the_job_failed_for_memory() raises:
    """A kill the rule does not run again ends the job failed for memory, as
    before: a job that names its memory (with and without a policy), a kill
    below the booking (a limit of the job's own), and a job whose cancel was
    asked for. Catches the service changing a booking a client gave, a
    job-set limit doubled up to the largest host, and a retry that outlives a
    cancel."""
    var r = _new()
    var metrics = PassMetrics()
    var named = _running_at(r, "job-named", _spec(Optional[RetryPolicy]()), _GIB)
    var named_policy = _running_at(
        r, "job-named-policy", _spec(Optional[RetryPolicy](_policy(3))), _GIB
    )
    var below = _running_at(r, "job-below", _sized(Optional[RetryPolicy]()), 4 * _GIB)
    var asked = _running_at(
        r, "job-asked", _sized(Optional[RetryPolicy](_policy(3))), _GIB
    )
    _ = r.jobs.request_cancel(asked.id)
    asked = _reread(r, asked.id)
    var jobs = List[JobRecord]()
    var helds = List[UInt64]()
    jobs.append(named^)
    helds.append(_GIB)
    jobs.append(named_policy^)
    helds.append(_GIB)
    jobs.append(below^)
    helds.append(3 * _GIB)
    jobs.append(asked^)
    helds.append(_GIB)
    for i in range(len(jobs)):
        var settled = end_or_retry(r.jobs, jobs[i], _killed(helds[i]), metrics)
        assert_true(settled.is_ended(), String(jobs[i].id.as_str()) + ": run again")
        ref ended = settled.record
        assert_equal(ended.state, JobState.Failed)
        assert_true(ended.result.value().reason == ResultReason.Memory)
        assert_true(ended.retry_memory_bytes is None)
    assert_equal(len(metrics.retried()), 0)
    assert_equal(metrics.exhausted(), 0)


def test_a_job_killed_at_every_booking_ends_once_its_booking_stops_growing() raises:
    """A job every attempt of which is killed at its booking, on hosts whose
    most memory is 8 GiB, runs at 1, 2, 4 and 8 GiB and ends failed for memory
    at its fifth kill, which came at 8 GiB again (less than the 16 GiB the
    fourth asked for), with its whole policy of two attempts left: four retries
    for memory, and its history the four retried kills. Catches a job no host
    fits retried forever, one stopped before its booking reached the largest
    host, and the retries charged to its policy."""
    var r = _new()
    var metrics = PassMetrics()
    var host_memory = 8 * _GIB
    var job = _running_at(
        r, "job-grows", _sized(Optional[RetryPolicy](_policy(2))), _GIB
    )
    var bookings = List[UInt64]()
    var ended = Optional[JobRecord]()
    while not ended:
        var booked = _booked_memory(r, job.id)
        bookings.append(booked // _GIB)
        var settled = end_or_retry(r.jobs, job, _killed(booked), metrics)
        if settled.is_retried():
            var next_booking = settled.record.retry_memory_bytes.value()
            if next_booking > host_memory:
                next_booking = host_memory
            job = _again(r, job.id, next_booking)
        else:
            ended = Optional[JobRecord](settled.record.copy())
    var want = List[UInt64]()
    want.append(1)
    want.append(2)
    want.append(4)
    want.append(8)
    want.append(8)
    assert_equal(len(bookings), len(want))
    for i in range(len(want)):
        assert_equal(bookings[i], want[i])
    ref done = ended.value()
    assert_equal(done.state, JobState.Failed)
    assert_true(done.result.value().reason == ResultReason.Memory)
    assert_equal(done.retry_memory_bytes.value(), 16 * _GIB)
    var kills = done.attempt.history()
    assert_equal(len(kills), 5)
    for i in range(5):
        assert_equal(Int(kills[i].number), i + 1)
        assert_true(kills[i].end.reason.value() == ResultReason.Memory)
        assert_equal(kills[i].retried, i < 4)
    assert_equal(Int(done.attempt.policy_number()), 1)
    assert_true(metrics.retried() == outcomes(RetryOutcome.Memory, 4))
    assert_equal(metrics.exhausted(), 0)


def test_a_late_report_and_a_failing_store_change_and_count_nothing() raises:
    """A kill reported again after the job was run again (its record now
    queued), and a kill of a record that holds no allocation, are refused as
    the job's state taking no end, changing nothing, and a read of the
    allocation and a commit that fail are the caller's errors, the job left
    running; nothing is counted but the first kill's retry. Catches a late
    report that queues a second attempt or ends the queued job."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running_at(r, "job-late", _sized(Optional[RetryPolicy]()), _GIB)
    var first = end_or_retry(r.jobs, job, _killed(_GIB), metrics)
    assert_true(first.is_retried(), "the first kill was not run again")
    var queued = first.record.copy()
    var refused = False
    try:
        _ = end_or_retry(r.jobs, queued, _killed(_GIB), metrics)
    except e:
        refused = e.is_illegal_transition()
    assert_true(refused)
    assert_true(_reread(r, job.id) == queued)

    # A record read as running whose job never held an allocation (no row):
    # nothing is run again, and the end is the store's to refuse.
    var id = r.queue_spec("job-unplaced", _sized(Optional[RetryPolicy]()))
    var unplaced = _reread(r, id)
    unplaced.state = JobState.Running
    refused = False
    try:
        _ = end_or_retry(r.jobs, unplaced, _killed(_GIB), metrics)
    except e:
        refused = e.is_illegal_transition()
    assert_true(refused)
    assert_equal(_reread(r, id).state, JobState.Queued)

    for index in range(2):
        var live = _running_at(
            r, "job-fail-" + String(index), _sized(Optional[RetryPolicy]()), _GIB
        )
        if index == 0:
            r.store[].fail_read_after(0)
        else:
            r.store[].fail_next()
        var failed = False
        try:
            _ = end_or_retry(r.jobs, live, _killed(_GIB), metrics)
        except e:
            failed = e.is_store()
        assert_true(failed, String(index))
        assert_equal(_reread(r, live.id).state, JobState.Running)
    assert_true(metrics.retried() == outcomes(RetryOutcome.Memory, 1))


def main() raises:
    test_a_kill_of_a_history_sized_job_runs_it_again_at_once_with_more_memory_whatever_its_policy()
    test_a_kill_the_rule_does_not_run_again_ends_the_job_failed_for_memory()
    test_a_job_killed_at_every_booking_ends_once_its_booking_stops_growing()
    test_a_late_report_and_a_failing_store_change_and_count_nothing()
    print("test_retry_memory: PASS")
