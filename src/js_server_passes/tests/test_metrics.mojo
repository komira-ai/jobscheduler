# =============================================================================
# test_metrics.mojo: the sink the passes count into (`PassMetrics`): each event
# a pass tells is kept, in the order told, for the readers; a copy of a sink is
# a handle on the same record; the brake keeps the pass count and the gauge of
# Rust's `Recorder`.
#
# New tests: Rust's recording sinks (`Counts`, `Failures`, `Told`) and
# `Recorder` are tested through the passes that call them; this file holds the
# sink to what those tests read from it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import StartFailure
from js_types import HostId, Os

from js_server_passes.metrics import (
    OrphanTold,
    PassMetrics,
    RefusedStart,
    RetryOutcome,
    StartedJob,
    StreakChange,
    StreakTold,
)
from js_server_passes.testing import (
    booked_share,
    outcomes,
    placed,
    spec,
    tables,
)


def test_a_new_sink_has_told_nothing() raises:
    """A sink nobody told anything answers zero counts and empty lists."""
    var metrics = PassMetrics()
    assert_equal(metrics.lost(), 0)
    assert_equal(metrics.exhausted(), 0)
    assert_equal(len(metrics.retried()), 0)
    assert_equal(len(metrics.failures()), 0)
    assert_equal(len(metrics.refused()), 0)
    assert_equal(len(metrics.started()), 0)
    assert_equal(metrics.brake_passes(), 0)
    assert_equal(metrics.brake_hosts(), 0)
    assert_equal(metrics.store_write_failures(), 0)
    assert_equal(len(metrics.pass_times()), 0)
    assert_equal(len(metrics.ended()), 0)
    assert_equal(len(metrics.streaks()), 0)
    assert_equal(len(metrics.orphans()), 0)
    assert_equal(len(metrics.take_orphans()), 0)


def test_losses_and_exhausted_attempts_are_counted() raises:
    """Each loss and each exhausted attempt told is one more in its count, and
    neither moves the other."""
    var metrics = PassMetrics()
    metrics.job_lost()
    metrics.job_lost()
    metrics.attempts_exhausted()
    assert_equal(metrics.lost(), 2)
    assert_equal(metrics.exhausted(), 1)


def test_retries_are_kept_in_the_order_told_and_counted_by_outcome() raises:
    """The retries told come back oldest first, and `retried_count` counts one
    outcome."""
    var metrics = PassMetrics()
    metrics.job_retried(RetryOutcome.HostLost)
    metrics.job_retried(RetryOutcome.Memory)
    metrics.job_retried(RetryOutcome.HostLost)
    var want = List[RetryOutcome]()
    want.append(RetryOutcome.HostLost)
    want.append(RetryOutcome.Memory)
    want.append(RetryOutcome.HostLost)
    assert_true(metrics.retried() == want)
    assert_equal(metrics.retried_count(RetryOutcome.HostLost), 2)
    assert_equal(metrics.retried_count(RetryOutcome.Memory), 1)
    assert_equal(metrics.retried_count(RetryOutcome.StartFailed), 0)
    assert_equal(metrics.retried_count(RetryOutcome.HostMemory), 0)
    var twice = List[RetryOutcome]()
    twice.append(RetryOutcome.HostMemory)
    twice.append(RetryOutcome.HostMemory)
    assert_true(outcomes(RetryOutcome.HostMemory, 2) == twice)
    assert_equal(len(outcomes(RetryOutcome.Memory, 0)), 0)


def test_a_copy_of_a_sink_is_a_handle_on_the_same_record() raises:
    """What a copy is told, the original reads, and the other way round."""
    var metrics = PassMetrics()
    var copy = metrics.copy()
    copy.job_lost()
    metrics.job_retried(RetryOutcome.StartFailed)
    assert_equal(metrics.lost(), 1)
    assert_equal(copy.retried_count(RetryOutcome.StartFailed), 1)
    var other = PassMetrics()
    assert_equal(other.lost(), 0)


def test_start_failures_and_refused_starts_are_kept() raises:
    """The failures and the refused starts told come back oldest first, each
    refusal with its host and code."""
    var metrics = PassMetrics()
    metrics.start_failed(StartFailure.StartTimeout)
    metrics.start_failed(StartFailure.NoCapacity)
    var failures = metrics.failures()
    assert_equal(len(failures), 2)
    assert_true(failures[0] == StartFailure.StartTimeout)
    assert_true(failures[1] == StartFailure.NoCapacity)
    metrics.start_refused(HostId.new("host-a"), String("host-held"))
    metrics.start_refused(HostId.new("host-b"), String("none"))
    var refused = metrics.refused()
    assert_equal(len(refused), 2)
    assert_true(refused[0] == RefusedStart(HostId.new("host-a"), "host-held"))
    assert_true(refused[1] == RefusedStart(HostId.new("host-b"), "none"))
    assert_false(refused[0] == refused[1])
    assert_false(
        refused[0] == RefusedStart(HostId.new("host-a"), String("other"))
    )


def test_started_jobs_keep_their_os_and_time() raises:
    """A job told as started keeps the operating system its host reported, or
    none, and the time it took."""
    var metrics = PassMetrics()
    metrics.job_started(Optional[Os](Os.Linux), 1_500)
    metrics.job_started(Optional[Os](), 2_500)
    var started = metrics.started()
    assert_equal(len(started), 2)
    assert_true(started[0] == StartedJob(Optional[Os](Os.Linux), 1_500))
    assert_true(started[1] == StartedJob(Optional[Os](), 2_500))
    assert_false(started[0] == started[1])
    assert_false(started[0] == StartedJob(Optional[Os](Os.Macos), 1_500))
    assert_false(started[0] == StartedJob(Optional[Os](Os.Linux), 1))
    assert_false(started[1] == StartedJob(Optional[Os](Os.Linux), 2_500))


def test_the_brake_counts_a_held_pass_and_sets_the_gauge_either_way() raises:
    """A pass that held hosts is counted and sets the gauge to how many; a pass
    that held none is not counted and sets the gauge back to zero."""
    var metrics = PassMetrics()
    metrics.absent_brake(0)
    assert_equal(metrics.brake_passes(), 0)
    assert_equal(metrics.brake_hosts(), 0)
    metrics.absent_brake(10)
    assert_equal(metrics.brake_passes(), 1)
    assert_equal(metrics.brake_hosts(), 10)
    metrics.absent_brake(6)
    assert_equal(metrics.brake_passes(), 2)
    assert_equal(metrics.brake_hosts(), 6)
    metrics.absent_brake(0)
    assert_equal(metrics.brake_passes(), 2)
    assert_equal(metrics.brake_hosts(), 0)


def test_store_write_failures_and_pass_times_are_kept() raises:
    """Each failed write is counted, and the time of each pass is kept in the
    order told."""
    var metrics = PassMetrics()
    metrics.store_write_failed()
    metrics.store_write_failed()
    metrics.job_pass_took(7)
    metrics.job_pass_took(3)
    assert_equal(metrics.store_write_failures(), 2)
    var times = metrics.pass_times()
    assert_equal(len(times), 2)
    assert_equal(times[0], UInt64(7))
    assert_equal(times[1], UInt64(3))


def test_an_ended_job_is_kept_as_the_record_told() raises:
    """The job told as ended comes back as the record it was told with."""
    var r = tables()
    var made = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())
    var job = made[0].copy()
    var metrics = PassMetrics()
    metrics.job_ended(job)
    var ended = metrics.ended()
    assert_equal(len(ended), 1)
    assert_true(ended[0] == job)


def test_streak_changes_and_orphans_are_kept_and_the_orphans_taken() raises:
    """Each change of a host's start streak is kept with its host; what was
    told of unknown jobs comes back in the order told, and `take_orphans`
    empties it."""
    var metrics = PassMetrics()
    metrics.host_start_streak(HostId.new("host-a"), StreakChange.HeldBack)
    metrics.host_start_streak(HostId.new("host-a"), StreakChange.Recovered)
    var streaks = metrics.streaks()
    assert_equal(len(streaks), 2)
    var held = StreakTold(HostId.new("host-a"), StreakChange.HeldBack)
    assert_true(streaks[0] == held)
    var back = StreakTold(HostId.new("host-a"), StreakChange.Recovered)
    assert_true(streaks[1] == back)
    assert_false(streaks[0] == streaks[1])
    assert_false(
        streaks[0] == StreakTold(HostId.new("host-b"), StreakChange.HeldBack)
    )

    metrics.unknown_jobs_found(HostId.new("host-a"), 3)
    metrics.unknown_listing_guarded(HostId.new("host-b"))
    var told = metrics.orphans()
    assert_equal(len(told), 2)
    assert_true(told[0] == OrphanTold(HostId.new("host-a"), False, 3))
    assert_true(told[1] == OrphanTold(HostId.new("host-b"), True, 0))
    assert_false(told[0] == told[1])
    assert_false(told[0] == OrphanTold(HostId.new("host-a"), False, 4))
    assert_false(told[0] == OrphanTold(HostId.new("host-a"), True, 3))
    assert_equal(len(metrics.take_orphans()), 2)
    assert_equal(len(metrics.orphans()), 0)
    metrics.unknown_jobs_found(HostId.new("host-c"), 1)
    var next = metrics.take_orphans()
    assert_equal(len(next), 1)
    assert_true(next[0] == OrphanTold(HostId.new("host-c"), False, 1))


def test_outcomes_and_changes_are_spelled_as_the_metric_spells_them() raises:
    """Each retry outcome and streak change has its label and its name."""
    assert_equal(RetryOutcome.StartFailed.label(), "start-failed")
    assert_equal(RetryOutcome.HostLost.label(), "host-lost")
    assert_equal(RetryOutcome.Memory.label(), "memory")
    assert_equal(RetryOutcome.HostMemory.label(), "host-memory")
    assert_equal(String(RetryOutcome.StartFailed), "StartFailed")
    assert_equal(String(RetryOutcome.HostLost), "HostLost")
    assert_equal(String(RetryOutcome.Memory), "Memory")
    assert_equal(String(RetryOutcome.HostMemory), "HostMemory")
    assert_equal(StreakChange.HeldBack.label(), "held-back")
    assert_equal(StreakChange.ProbeRefused.label(), "probe-refused")
    assert_equal(StreakChange.Recovered.label(), "recovered")
    assert_equal(String(StreakChange.HeldBack), "HeldBack")
    assert_equal(String(StreakChange.ProbeRefused), "ProbeRefused")
    assert_equal(String(StreakChange.Recovered), "Recovered")
    assert_false(RetryOutcome.Memory == RetryOutcome.HostMemory)
    assert_false(StreakChange.HeldBack == StreakChange.Recovered)


def main() raises:
    test_a_new_sink_has_told_nothing()
    test_losses_and_exhausted_attempts_are_counted()
    test_retries_are_kept_in_the_order_told_and_counted_by_outcome()
    test_a_copy_of_a_sink_is_a_handle_on_the_same_record()
    test_start_failures_and_refused_starts_are_kept()
    test_started_jobs_keep_their_os_and_time()
    test_the_brake_counts_a_held_pass_and_sets_the_gauge_either_way()
    test_store_write_failures_and_pass_times_are_kept()
    test_an_ended_job_is_kept_as_the_record_told()
    test_streak_changes_and_orphans_are_kept_and_the_orphans_taken()
    test_outcomes_and_changes_are_spelled_as_the_metric_spells_them()
    print("test_metrics: PASS")
