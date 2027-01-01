# =============================================================================
# test_retry_host_memory.mojo: the retry for host memory of `end_or_retry`: a
# kill for its host's memory runs a job whose memory the history sizes again at
# once on another host, whatever its policy, booking at least twice the larger
# of what it booked and held; a victim (an attempt that held less than its
# booking) runs again even once its booking can grow no more; the one end, an
# attempt that held all of a booking that cannot grow, ends the job failed for
# memory, not for its host's memory; and a cancel ends the job as before.
#
# The port of crates/js-lease-server/src/job_retry_host_memory_tests.rs.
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


def _ended_for_host(held: Optional[UInt64]) -> JobEnd:
    """The end of an attempt the kernel ended for its host's memory while its
    group held `held` bytes (nothing: its host reported no usage)."""
    var output = Output()
    if held:
        output.usage = Optional[ResourceUsage](
            ResourceUsage(
                cpu_time_ns=1_000_000_000,
                peak_memory_bytes=held.value(),
                cpu_throttle=None,
                cpu_pressure_some_ns=None,
                cpu_peak=None,
                peak_swap_bytes=None,
                peak_open_files=None,
            )
        )
    return JobEnd.host_memory(Optional[Int32](137), output^)


def _running_at(
    r: _Rig, name: String, spec: JobSpec, memory: UInt64
) raises -> JobRecord:
    """The job `name` with `spec`, placed on `h1` booking `memory` bytes and
    running."""
    var job = _placed(r, name, "h1", spec, _booked(memory))
    return _run(r, job.id)


def _again_at(
    r: _Rig, id: JobId, on: String, memory: UInt64
) raises -> JobRecord:
    """The queued job `id` run again: its last allocation freed, placed on `on`
    booking `memory` bytes and running."""
    _ = r.jobs.free(id, EndReason.Memory)
    _ = r.jobs.place(id, host(on), _booked(memory))
    return _run(r, id)


def test_a_host_memory_kill_of_a_history_sized_job_runs_it_again_elsewhere_with_more_memory() raises:
    """A kill for its host's memory of a history-sized job queues its next
    attempt at once with no policy, a policy of one attempt and one of three
    alike: the next attempt books at least twice the most the attempt held, the
    attempt is kept as a retried kill for host memory, its host is barred, and
    the queue note names both bookings. Catches a host-memory kill run again
    at its old booking, one that keeps its host, and one that waits."""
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
        var now = r.jobs.now()
        var settled = end_or_retry(
            r.jobs, job, _ended_for_host(Optional[UInt64](3 * _GIB)), metrics
        )
        assert_true(settled.is_retried(), "the job ended")
        ref queued = settled.record
        assert_true(_reread(r, job.id) == queued)
        assert_equal(queued.state, JobState.Queued)
        assert_equal(queued.retry_memory_bytes.value(), 6 * _GIB)
        assert_true(queued.attempt.retry_not_before().value() == now)
        var bar = queued.prepare_bars.get(host("h1"))
        assert_true(bar is not None)
        assert_true(bar.value().is_until())
        var history = queued.attempt.history()
        ref attempt = history[len(history) - 1]
        assert_true(attempt.end.reason.value() == ResultReason.HostMemory)
        assert_equal(attempt.end.exit_code.value(), 137)
        assert_true(attempt.retried)
        assert_equal(
            queued.queue.detail(),
            String("attempt 1 on host h1 ended: the kernel ended it for its host's")
            + " memory, booked 2048 MiB; attempt 2 books at least 6144 MiB and"
            + " may be placed now",
        )
    assert_true(metrics.retried() == outcomes(RetryOutcome.HostMemory, 3))
    assert_equal(metrics.exhausted(), 0)


def test_a_victim_of_host_memory_runs_again_however_often_and_its_job_then_succeeds() raises:
    """A history-sized job whose attempts the kernel ends for their host's
    memory, every one a victim (each held less than it booked, or its host
    reported nothing held), runs again each time on another host, its booking
    stepped up and then held where the largest host stops it, and the attempt
    after the last of them runs to its end and the job succeeds. Catches a
    host-memory end that ends the job after a count of them, one that ends a
    victim whose booking can no longer grow, and one that lowers what an
    earlier retry asked for."""
    var r = _new()
    var metrics = PassMetrics()
    var largest = 4 * _GIB
    var job = _running_at(r, "victim", _sized(Optional[RetryPolicy]()), _GIB)
    # What each attempt held, and the least the attempts after it book.
    var helds = List[Optional[UInt64]]()
    var asks = List[UInt64]()
    helds.append(Optional[UInt64](_GIB / 2))
    asks.append(2 * _GIB)
    helds.append(Optional[UInt64]())
    asks.append(4 * _GIB)
    helds.append(Optional[UInt64](_GIB))
    asks.append(8 * _GIB)
    helds.append(Optional[UInt64](3 * _GIB))
    asks.append(8 * _GIB)
    helds.append(Optional[UInt64]())
    asks.append(8 * _GIB)
    helds.append(Optional[UInt64](largest - 1))
    asks.append(8 * _GIB)
    for round in range(len(helds)):
        var settled = end_or_retry(
            r.jobs, job, _ended_for_host(helds[round]), metrics
        )
        assert_true(settled.is_retried(), "round " + String(round))
        assert_equal(settled.record.retry_memory_bytes.value(), asks[round])
        # The placement books the least asked for, held at the largest host's
        # memory.
        var booking = asks[round]
        if booking > largest:
            booking = largest
        job = _again_at(r, job.id, "h" + String(round + 2), booking)
    assert_equal(Int(job.attempt.host_memory()), 6)
    var settled = end_or_retry(r.jobs, job, _exited(0), metrics)
    assert_true(settled.is_ended())
    assert_equal(settled.record.state, JobState.Succeeded)
    assert_equal(Int(settled.record.attempt.number()), 7)
    assert_true(metrics.retried() == outcomes(RetryOutcome.HostMemory, 6))
    assert_equal(metrics.exhausted(), 0)


def test_a_host_memory_kill_that_held_all_a_booking_that_cannot_grow_ends_the_job_for_memory() raises:
    """The one host-memory kill that ends the job is an attempt that held at
    least all it was booked when its booking could not grow, and it ends the
    job failed for memory (the job's own), with its exit status: a history-sized
    job booked less than an earlier retry asked for (the largest host's memory
    held it back), and a job that names its memory and held all of it. Catches
    a job that fills the largest host and loops for ever, and one that ends for
    its host's memory."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running_at(r, "held-back", _sized(Optional[RetryPolicy]()), 4 * _GIB)
    var first = end_or_retry(
        r.jobs, job, _ended_for_host(Optional[UInt64]()), metrics
    )
    assert_true(first.is_retried())
    var held_back = _again_at(r, job.id, "h2", 4 * _GIB)
    assert_equal(held_back.retry_memory_bytes.value(), 8 * _GIB)
    var named = _running_at(r, "named", _spec(Optional[RetryPolicy]()), _GIB)
    var jobs = List[JobRecord]()
    var helds = List[UInt64]()
    jobs.append(held_back^)
    helds.append(5 * _GIB)
    jobs.append(named^)
    helds.append(_GIB)
    for i in range(len(jobs)):
        var settled = end_or_retry(
            r.jobs,
            jobs[i],
            _ended_for_host(Optional[UInt64](helds[i])),
            metrics,
        )
        assert_true(settled.is_ended(), String(jobs[i].id.as_str()) + ": retried")
        ref ended = settled.record
        assert_true(_reread(r, jobs[i].id) == ended)
        assert_equal(ended.state, JobState.Failed)
        ref result = ended.result.value()
        assert_true(result.reason == ResultReason.Memory)
        assert_equal(result.exit_code.value(), 137)
    assert_true(metrics.retried() == outcomes(RetryOutcome.HostMemory, 1))
    assert_equal(metrics.exhausted(), 0)


def test_a_cancel_wins_over_a_host_memory_retry() raises:
    """A kill for its host's memory of a job whose cancel was asked for ends the
    job as before, for its host's memory. Catches a host-memory retry that wins
    over a cancel."""
    var r = _new()
    var metrics = PassMetrics()
    var job = _running_at(r, "asked", _sized(Optional[RetryPolicy]()), 2 * _GIB)
    var asked = r.jobs.request_cancel(job.id)
    var settled = end_or_retry(
        r.jobs, asked, _ended_for_host(Optional[UInt64](_GIB)), metrics
    )
    assert_true(settled.is_ended(), "retried")
    assert_true(
        settled.record.result.value().reason == ResultReason.HostMemory
    )
    assert_equal(len(metrics.retried()), 0)


def main() raises:
    test_a_host_memory_kill_of_a_history_sized_job_runs_it_again_elsewhere_with_more_memory()
    test_a_victim_of_host_memory_runs_again_however_often_and_its_job_then_succeeds()
    test_a_host_memory_kill_that_held_all_a_booking_that_cannot_grow_ends_the_job_for_memory()
    test_a_cancel_wins_over_a_host_memory_retry()
    print("test_retry_host_memory: PASS")
