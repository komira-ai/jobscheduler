# =============================================================================
# test_alloc_end.mojo: how the usage history row of a freed allocation says its
# attempt ended (`alloc_history.outcome`), in the cases the store's own paths
# do not reach: a job whose row is gone, a free with no reason, a job about to
# be ended in the commit that frees, and an end with no result.
#
# The port of crates/js-lease-server/src/job_alloc_end_tests.rs: the tests
# `without_the_jobs_row_the_free_reason_alone_tells_the_end`, `a_failed_start_
# then_the_jobs_end_then_the_free_reason_tell_the_end`, `a_jobs_own_state_and_
# result_reason_are_recorded_as_they_are` and `an_earlier_attempts_end_is_not_
# told_for_the_next_attempt`.
#
# Catches an exit of a job with no row recorded as succeeded or failed, a
# failed prepare told as the job's later end, a job that succeeded before its
# host left told as lost, a live job's state taken for an end, a start
# failure's cause lost from the failed-to-start state, a result's reason left
# out or recorded as another, and the history's last entry read without its
# attempt number.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AttemptRecord,
    EndReason,
    JobEnd,
    JobRecord,
    JobState,
    Output,
    ResultReason,
    StartFailure,
)
from js_types import HostId
from js_usage import JobOutcome, OutcomeReason, OutcomeState

from js_server_passes.alloc import Freed, free_allocation
from js_server_passes.alloc_history import (
    outcome,
    outcome_reason,
    recorded_end,
)
from js_server_passes.testing import booked_share, placed, run, spec, tables


def _run(state: OutcomeState, reason: Optional[OutcomeReason]) -> Optional[JobOutcome]:
    """The outcome of `state` and `reason`."""
    return Optional[JobOutcome](JobOutcome(state=state, reason=reason))


def _said(
    found: Optional[JobOutcome], expected: Optional[JobOutcome], what: String
) raises:
    """`found` is `expected`: both none, or both the same outcome."""
    if not expected:
        assert_true(found is None, what + ": an outcome was told")
        return
    assert_true(Bool(found), what + ": no outcome was told")
    assert_true(found.value() == expected.value(), what)


def _reason(why: EndReason) -> Optional[EndReason]:
    """`why` as a reason a free gives."""
    return Optional[EndReason](why)


def test_without_the_jobs_row_the_free_reason_alone_tells_the_end() raises:
    """The outcome of an allocation whose job's row is gone is what the free's
    reason alone says: a failed start, a wall limit, a memory stop, a cancel
    and an absent host each tell theirs, and an exit (which only the result
    tells apart) and a free with no reason tell none."""
    var gone = Optional[JobRecord]()
    var none = Optional[OutcomeReason]()
    _said(outcome(gone, Optional[EndReason]()), Optional[JobOutcome](), "no reason")
    _said(outcome(gone, _reason(EndReason.Exited)), Optional[JobOutcome](), "exited")
    _said(
        outcome(gone, _reason(EndReason.WallLimit)),
        _run(OutcomeState.Failed, Optional[OutcomeReason](OutcomeReason.WallLimit)),
        "wall limit",
    )
    _said(
        outcome(gone, _reason(EndReason.Memory)),
        _run(OutcomeState.Failed, Optional[OutcomeReason](OutcomeReason.Memory)),
        "memory",
    )
    _said(
        outcome(gone, _reason(EndReason.Cancelled)),
        _run(OutcomeState.Cancelled, Optional[OutcomeReason](OutcomeReason.Cancelled)),
        "cancelled",
    )
    _said(
        outcome(gone, _reason(EndReason.HostAbsent)),
        _run(OutcomeState.Lost, none),
        "host absent",
    )
    _said(
        outcome(gone, _reason(EndReason.FailedPrepare)),
        _run(OutcomeState.FailedToStart, none),
        "failed prepare",
    )
    _said(
        outcome(gone, _reason(EndReason.StartTimeout)),
        _run(OutcomeState.FailedToStart, none),
        "start timeout",
    )
    _said(
        outcome(gone, _reason(EndReason.Refused)),
        _run(OutcomeState.FailedToStart, none),
        "refused",
    )


def test_a_failed_start_then_the_jobs_end_then_the_free_reason_tell_the_end() raises:
    """Which end wins when the job's record and the free's reason both say one:
    a free for a failed start (a whole-host prepare that failed, whatever the
    job does next) failed to start even beside a job that ended; a job that
    ended is told by its own end even when its host was then read absent; and a
    job not yet ended (lost or cancelled in the commit that frees) is told by
    the free's reason, or by none for an exit."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var ended = job.copy()
    ended.state = JobState.Succeeded
    var succeeded = Optional[JobRecord](ended^)
    var live = Optional[JobRecord](job^)
    var none = Optional[OutcomeReason]()
    _said(
        outcome(succeeded, _reason(EndReason.FailedPrepare)),
        _run(OutcomeState.FailedToStart, none),
        "succeeded, failed prepare",
    )
    _said(
        outcome(succeeded, _reason(EndReason.HostAbsent)),
        _run(OutcomeState.Succeeded, none),
        "succeeded, host absent",
    )
    _said(
        outcome(succeeded, Optional[EndReason]()),
        _run(OutcomeState.Succeeded, none),
        "succeeded, no reason",
    )
    _said(
        outcome(live, _reason(EndReason.FailedPrepare)),
        _run(OutcomeState.FailedToStart, none),
        "placed, failed prepare",
    )
    _said(
        outcome(live, _reason(EndReason.HostAbsent)),
        _run(OutcomeState.Lost, none),
        "placed, host absent",
    )
    _said(
        outcome(live, _reason(EndReason.Cancelled)),
        _run(OutcomeState.Cancelled, Optional[OutcomeReason](OutcomeReason.Cancelled)),
        "placed, cancelled",
    )
    _said(outcome(live, _reason(EndReason.Exited)), Optional[JobOutcome](), "placed, exited")
    _said(outcome(live, Optional[EndReason]()), Optional[JobOutcome](), "placed, no reason")


def test_a_jobs_own_state_and_result_reason_are_recorded_as_they_are() raises:
    """The end a job's record gives when its history holds no entry for the
    attempt: each ended state is told as its outcome state, with the reason of
    its result when it has one and none when it has none, and a job in a live
    state (queued, placed, starting, running) has none; and every reason a
    result gives is recorded as its own."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    assert_equal(len(job.attempt.history()), 0)
    var none = Optional[OutcomeReason]()
    var states = List[JobState]()
    states.append(JobState.Succeeded)
    states.append(JobState.Failed)
    states.append(JobState.Cancelled)
    states.append(JobState.Lost)
    states.append(JobState.failed_to_start(StartFailure.NoCapacity))
    states.append(JobState.Queued)
    states.append(JobState.Placed)
    states.append(JobState.Starting)
    states.append(JobState.Running)
    var ends = List[Optional[JobOutcome]]()
    ends.append(_run(OutcomeState.Succeeded, none))
    ends.append(_run(OutcomeState.Failed, none))
    ends.append(_run(OutcomeState.Cancelled, none))
    ends.append(_run(OutcomeState.Lost, none))
    ends.append(_run(OutcomeState.FailedToStart, none))
    for _ in range(4):
        ends.append(Optional[JobOutcome]())
    for i in range(len(states)):
        var record = job.copy()
        record.state = states[i]
        record.result = None
        _said(recorded_end(record), ends[i], String(states[i].code()))
    _ = run(r.jobs, job.id)
    var ended = r.jobs.end_job(
        job.id, JobEnd.wall_limit(Optional[Int32](), Output())
    )
    # The ended job's result with no history entry for its attempt.
    var with_result = ended.copy()
    with_result.attempt = job.attempt.copy()
    assert_equal(len(with_result.attempt.history()), 0)
    _said(
        recorded_end(with_result),
        _run(OutcomeState.Failed, Optional[OutcomeReason](OutcomeReason.WallLimit)),
        "a result's reason",
    )
    assert_true(outcome_reason(ResultReason.Exit) == OutcomeReason.Exit)
    assert_true(outcome_reason(ResultReason.WallLimit) == OutcomeReason.WallLimit)
    assert_true(outcome_reason(ResultReason.Memory) == OutcomeReason.Memory)
    assert_true(outcome_reason(ResultReason.Cancelled) == OutcomeReason.Cancelled)
    assert_true(outcome_reason(ResultReason.InputFailed) == OutcomeReason.InputFailed)
    assert_true(outcome_reason(ResultReason.HostMemory) == OutcomeReason.HostMemory)


def test_an_earlier_attempts_end_is_not_told_for_the_next_attempt() raises:
    """The end of an earlier attempt is not taken for the current one's: a job
    whose first attempt the kernel ended at its memory limit, retried, freed
    and placed again, is told by the free's reason when its second attempt's
    allocation is freed for its host's absence or a cancel, never as the first
    attempt's failure."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    _ = run(r.jobs, job.id)
    var killed = AttemptRecord.of_end(JobEnd.memory(Optional[Int32](137), Output()))
    var queued = r.jobs.retry_for_memory(
        job.id, killed^, UInt64(1) << 30, UInt64(2) << 30
    )
    _said(
        recorded_end(queued),
        _run(OutcomeState.Failed, Optional[OutcomeReason](OutcomeReason.Memory)),
        "the first attempt",
    )
    _ = free_allocation(r.jobs, job.id, Freed.HostConfirmed)
    _ = r.jobs.place(job.id, HostId.new("host-b"), booked_share())
    var second = r.jobs.get_job(job.id).value().copy()
    assert_equal(second.attempt.number(), UInt32(2))
    var history = second.attempt.history()
    assert_equal(history[len(history) - 1].number, UInt32(1))
    _said(recorded_end(second), Optional[JobOutcome](), "the second attempt")
    var current = Optional[JobRecord](second^)
    _said(
        outcome(current, _reason(EndReason.HostAbsent)),
        _run(OutcomeState.Lost, Optional[OutcomeReason]()),
        "host absent",
    )
    _said(
        outcome(current, _reason(EndReason.Cancelled)),
        _run(OutcomeState.Cancelled, Optional[OutcomeReason](OutcomeReason.Cancelled)),
        "cancelled",
    )


def main() raises:
    test_without_the_jobs_row_the_free_reason_alone_tells_the_end()
    test_a_failed_start_then_the_jobs_end_then_the_free_reason_tell_the_end()
    test_a_jobs_own_state_and_result_reason_are_recorded_as_they_are()
    test_an_earlier_attempts_end_is_not_told_for_the_next_attempt()
    print("test_alloc_end: PASS")
