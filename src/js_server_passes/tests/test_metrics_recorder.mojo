# =============================================================================
# test_metrics_recorder.mojo: the sink the passes count into forwards every
# event to its `Recorder` (js_server_metrics), and the labels of an end.
#
# Ported from the `ends_tests.rs` cases of crates/js-lease-server/src/metrics/
# that read what the job store's ends count
# (`every_end_is_counted_once_under_its_state_and_reason` and
# `a_memory_kill_is_counted_at_its_jobs_end_by_kind_and_outcome`), over the
# job store the passes' tests use, and new tests for the forwarding.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AttemptRecord,
    JobEnd,
    JobRecord,
    JobResult,
    JobState,
    LostCause,
    Output,
    ResultReason,
    StartFailure,
)
from js_server_metrics import MemoryEnd, Recorder
from js_types import HostId, Os

from js_server_passes.alloc import Freed, free_allocation
from js_server_passes.metrics import PassMetrics, RetryOutcome, StreakChange, end_labels, memory_end
from js_server_passes.testing import Tables, booked_share, exited, placed, run, spec, tables


def _text(recorder: Recorder) -> String:
    var out = String()
    recorder.write(out)
    return out^


def _ended(r: Tables, id: String, var end: JobEnd) raises -> JobRecord:
    var job = placed(r.jobs, id, "host-a", spec(None), booked_share())[0].copy()
    _ = run(r.jobs, job.id)
    return r.jobs.end_job(job.id, end^)


def test_every_end_is_counted_once_under_its_state_and_reason() raises:
    """A job that succeeded, one that failed by its exit, one killed at its
    memory limit, a lost one of each cause and one that failed to start are
    each counted once under the state and reason the metric spells."""
    var r = tables()
    var metrics = PassMetrics()
    metrics.job_ended(_ended(r, "job-ok", exited(0)))
    metrics.job_ended(_ended(r, "job-bad", exited(3)))
    metrics.job_ended(_ended(r, "job-mem", JobEnd.memory(Optional[Int32](137), Output())))
    var lost = _ended(r, "job-lost", exited(0))
    lost.state = JobState.Lost
    lost.result = Optional[JobResult]()
    lost.lost_cause = Optional[LostCause](LostCause.HostSilent)
    metrics.job_ended(lost)
    lost.lost_cause = Optional[LostCause]()
    metrics.job_ended(lost)
    var refused = lost.copy()
    refused.state = JobState.failed_to_start(StartFailure.AgentRefused)
    metrics.job_ended(refused)
    var text = _text(metrics.recorder())
    assert_true('js_jobs_ended_total{state="succeeded",reason="exit"} 1\n' in text)
    assert_true('js_jobs_ended_total{state="failed",reason="exit"} 1\n' in text)
    assert_true('js_jobs_ended_total{state="failed",reason="memory"} 1\n' in text)
    assert_true('js_jobs_ended_total{state="lost",reason="host-silent"} 1\n' in text)
    assert_true('js_jobs_ended_total{state="lost",reason="host-lost"} 1\n' in text)
    assert_true('js_jobs_ended_total{state="failed-to-start",reason="agent-refused"} 1\n' in text)
    assert_true('js_jobs_ended_total{state="cancelled",reason="cancelled"} 0\n' in text)
    assert_true('js_job_memory_ends_total{kind="own-limit",outcome="final"} 1\n' in text)
    assert_true('js_job_memory_ends_total{kind="host-memory",outcome="final"} 0\n' in text)
    var labels = end_labels(refused)
    assert_equal(labels[0], "failed-to-start")
    assert_equal(labels[1], "agent-refused")


def test_a_memory_kill_is_counted_at_its_jobs_end_by_kind_and_outcome() raises:
    """A job whose first attempt the kernel killed at its memory limit and was
    run again is counted as `retried-succeeded` when it then succeeds and
    `retried-failed` when it ends any other way; a job that never met the kill
    is in neither."""
    var r = tables()
    var metrics = PassMetrics()
    for round in range(2):
        var id = String("job-") + String(round)
        var job = placed(r.jobs, id, "host-a", spec(None), booked_share())[0].copy()
        _ = run(r.jobs, job.id)
        var killed = AttemptRecord.of_end(JobEnd.memory(Optional[Int32](137), Output()))
        _ = r.jobs.retry_for_memory(job.id, killed^, UInt64(1) << 30, UInt64(2) << 30)
        _ = free_allocation(r.jobs, job.id, Freed.HostConfirmed)
        _ = r.jobs.place(job.id, HostId.new("host-b"), booked_share())
        _ = run(r.jobs, job.id)
        var code = Int32(0) if round == 0 else Int32(1)
        var done = r.jobs.end_job(job.id, exited(code))
        assert_true(memory_end(done, ResultReason.HostMemory) == MemoryEnd.Never)
        var want = MemoryEnd.RetriedSucceeded if round == 0 else MemoryEnd.RetriedFailed
        assert_true(memory_end(done, ResultReason.Memory) == want)
        metrics.job_ended(done)
    var plain = _ended(r, "job-plain", exited(0))
    assert_true(memory_end(plain, ResultReason.Memory) == MemoryEnd.Never)
    metrics.job_ended(plain)
    var text = _text(metrics.recorder())
    assert_true('js_job_memory_ends_total{kind="own-limit",outcome="retried-succeeded"} 1\n' in text)
    assert_true('js_job_memory_ends_total{kind="own-limit",outcome="retried-failed"} 1\n' in text)
    assert_true('js_job_memory_ends_total{kind="own-limit",outcome="final"} 0\n' in text)
    assert_true('js_jobs_ended_total{state="succeeded",reason="exit"} 2\n' in text)


def test_each_event_is_forwarded_to_the_recorder() raises:
    """Every event told to the sink is counted in the recorder it forwards
    to: a loss, an exhausted attempt, a retry, a start failure, a refused
    start, a start, the brake, a failed write, a job pass, a streak change and
    the unknown jobs."""
    var metrics = PassMetrics()
    metrics.job_lost()
    metrics.attempts_exhausted()
    metrics.job_retried(RetryOutcome.HostLost)
    metrics.start_failed(StartFailure.NoCapacity)
    metrics.start_refused(HostId.new("host-a"), "cpu")
    metrics.job_started(Optional[Os](Os.Linux), 2_000_000_000)
    metrics.absent_brake(2)
    metrics.store_write_failed()
    metrics.job_pass_took(5_000_000)
    metrics.host_start_streak(HostId.new("host-a"), StreakChange.HeldBack)
    metrics.unknown_jobs_found(HostId.new("host-a"), 3)
    metrics.unknown_listing_guarded(HostId.new("host-b"))
    var text = _text(metrics.recorder())
    assert_true("\njs_jobs_lost_total 1\n" in text)
    assert_true('\njs_job_retries_total{outcome="host-lost"} 1\n' in text)
    assert_true("\njs_absent_brake_passes_total 1\n" in text)
    assert_true("\njs_absent_brake_hosts 2\n" in text)
    assert_true("\njs_store_write_failures_total 1\n" in text)
    assert_true('\njs_host_start_streak_total{host="host-a",change="held-back"} 1\n' in text)
    assert_equal(metrics.lost(), 1)


def test_a_serving_sink_counts_into_its_recorder_and_keeps_no_list() raises:
    """A sink made to serve counts into the recorder it was given, which a
    copy of that recorder shares, and keeps none of the lists the tests read,
    so what it holds does not grow with the events."""
    var recorder = Recorder()
    var metrics = PassMetrics.serving(recorder)
    metrics.job_lost()
    metrics.job_retried(RetryOutcome.Memory)
    metrics.start_failed(StartFailure.StartTimeout)
    metrics.start_refused(HostId.new("host-a"), "cpu")
    metrics.job_started(Optional[Os](), 1)
    metrics.job_pass_took(1)
    metrics.host_start_streak(HostId.new("host-a"), StreakChange.Recovered)
    metrics.unknown_jobs_found(HostId.new("host-a"), 1)
    metrics.unknown_listing_guarded(HostId.new("host-a"))
    var r = tables()
    metrics.job_ended(_ended(r, "job-a", exited(0)))
    assert_true("\njs_jobs_lost_total 1\n" in _text(recorder))
    assert_equal(len(metrics.retried()), 0)
    assert_equal(len(metrics.failures()), 0)
    assert_equal(len(metrics.refused()), 0)
    assert_equal(len(metrics.started()), 0)
    assert_equal(len(metrics.pass_times()), 0)
    assert_equal(len(metrics.ended()), 0)
    assert_equal(len(metrics.streaks()), 0)
    assert_equal(len(metrics.orphans()), 0)
    assert_equal(metrics.lost(), 1)


def main() raises:
    test_every_end_is_counted_once_under_its_state_and_reason()
    test_a_memory_kill_is_counted_at_its_jobs_end_by_kind_and_outcome()
    test_each_event_is_forwarded_to_the_recorder()
    test_a_serving_sink_counts_into_its_recorder_and_keeps_no_list()
    print("test_metrics_recorder: PASS")
