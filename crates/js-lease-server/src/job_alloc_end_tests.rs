//! How the usage history row of a freed allocation says its attempt ended ([`outcome`]), in
//! the cases the store's own paths do not reach: a job whose row is gone, a free with no
//! reason, a job about to be ended in the commit that frees, and an end with no result.

use js_jobs::{AttemptRecord, EndReason, JobEnd, JobState, Output, ResultReason, StartFailure};
use js_types::HostId;
use js_usage::{JobOutcome, OutcomeReason, OutcomeState};

use super::{Freed, free_allocation, outcome, outcome_reason, recorded_end};
use crate::agent_api::job_rig::{BOOKED, placed, spec, tables};

/// The outcome of `state` and `reason`.
fn run(state: OutcomeState, reason: Option<OutcomeReason>) -> Option<JobOutcome> {
    Some(JobOutcome { state, reason })
}

/// Asserts the outcome of an allocation whose job's row is gone is what the free's reason
/// alone says: a failed start, a wall limit, a memory stop, a cancel and an absent host each
/// tell theirs, and an exit (which only the result tells apart) and a free with no reason tell
/// none. Catches an exit of a job with no row recorded as succeeded or failed, and a reason
/// recorded as another.
#[test]
fn without_the_jobs_row_the_free_reason_alone_tells_the_end() {
    let cases = [
        (None, None),
        (Some(EndReason::Exited), None),
        (
            Some(EndReason::WallLimit),
            run(OutcomeState::Failed, Some(OutcomeReason::WallLimit)),
        ),
        (
            Some(EndReason::Memory),
            run(OutcomeState::Failed, Some(OutcomeReason::Memory)),
        ),
        (
            Some(EndReason::Cancelled),
            run(OutcomeState::Cancelled, Some(OutcomeReason::Cancelled)),
        ),
        (Some(EndReason::HostAbsent), run(OutcomeState::Lost, None)),
        (
            Some(EndReason::FailedPrepare),
            run(OutcomeState::FailedToStart, None),
        ),
        (
            Some(EndReason::StartTimeout),
            run(OutcomeState::FailedToStart, None),
        ),
        (
            Some(EndReason::Refused),
            run(OutcomeState::FailedToStart, None),
        ),
    ];
    for (reason, end) in cases {
        assert_eq!(outcome(None, reason), end, "{reason:?}");
    }
}

/// Asserts which end wins when the job's record and the free's reason both say one: a free
/// for a failed start (a whole-host prepare that failed, whatever the job does next) failed to
/// start even beside a job that ended; a job that ended is told by its own end even when its
/// host was then read absent; and a job not yet ended (lost or cancelled in the commit that
/// frees) is told by the free's reason, or by none for an exit. Catches a failed prepare told
/// as the job's later end, a job that succeeded before its host left told as lost, and a live
/// job's state taken for an end.
#[test]
fn a_failed_start_then_the_jobs_end_then_the_free_reason_tell_the_end() {
    let (_store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let succeeded = js_jobs::JobRecord {
        state: JobState::Succeeded,
        ..job.clone()
    };
    let succeeded = Some(&succeeded);
    let placed = Some(&job);
    let cases = [
        (
            succeeded,
            Some(EndReason::FailedPrepare),
            run(OutcomeState::FailedToStart, None),
        ),
        (
            succeeded,
            Some(EndReason::HostAbsent),
            run(OutcomeState::Succeeded, None),
        ),
        (succeeded, None, run(OutcomeState::Succeeded, None)),
        (
            placed,
            Some(EndReason::FailedPrepare),
            run(OutcomeState::FailedToStart, None),
        ),
        (
            placed,
            Some(EndReason::HostAbsent),
            run(OutcomeState::Lost, None),
        ),
        (
            placed,
            Some(EndReason::Cancelled),
            run(OutcomeState::Cancelled, Some(OutcomeReason::Cancelled)),
        ),
        (placed, Some(EndReason::Exited), None),
        (placed, None, None),
    ];
    for (job, reason, end) in cases {
        let state = job.map(|job| job.state);
        assert_eq!(outcome(job, reason), end, "{state:?} {reason:?}");
    }
}

/// Asserts the end a job's record gives when its history holds no entry for the attempt: each
/// ended state is told as its outcome state, with the reason of its result when it has one and
/// none when it has none, and a job in a live state (queued, placed, starting, running) has
/// none; and that every reason a result gives is recorded as its own. Catches a live state told
/// as an end, a start failure's cause lost from the failed-to-start state, a result's reason
/// left out, and a result reason recorded as another.
#[test]
fn a_jobs_own_state_and_result_reason_are_recorded_as_they_are() {
    let (_store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    assert!(job.attempt.history().is_empty());
    let cases = [
        (JobState::Succeeded, run(OutcomeState::Succeeded, None)),
        (JobState::Failed, run(OutcomeState::Failed, None)),
        (JobState::Cancelled, run(OutcomeState::Cancelled, None)),
        (JobState::Lost, run(OutcomeState::Lost, None)),
        (
            JobState::FailedToStart(StartFailure::NoCapacity),
            run(OutcomeState::FailedToStart, None),
        ),
        (JobState::Queued, None),
        (JobState::Placed, None),
        (JobState::Starting, None),
        (JobState::Running, None),
    ];
    for (state, end) in cases {
        let record = js_jobs::JobRecord {
            state,
            result: None,
            ..job.clone()
        };
        assert_eq!(recorded_end(&record), end, "{state:?}");
    }
    jobs.transition(&job.id, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(&job.id, JobState::Starting, JobState::Running)
        .unwrap();
    let wall = JobEnd::WallLimit {
        exit_code: None,
        output: Output::default(),
    };
    let ended = jobs.end_job(&job.id, wall).unwrap();
    // The ended job's result with no history entry for its attempt.
    let with_result = js_jobs::JobRecord {
        attempt: job.attempt.clone(),
        ..ended
    };
    assert!(with_result.attempt.history().is_empty());
    assert_eq!(
        recorded_end(&with_result),
        run(OutcomeState::Failed, Some(OutcomeReason::WallLimit)),
        "a result's reason"
    );
    let reasons = [
        (ResultReason::Exit, OutcomeReason::Exit),
        (ResultReason::WallLimit, OutcomeReason::WallLimit),
        (ResultReason::Memory, OutcomeReason::Memory),
        (ResultReason::Cancelled, OutcomeReason::Cancelled),
        (ResultReason::InputFailed, OutcomeReason::InputFailed),
        (ResultReason::HostMemory, OutcomeReason::HostMemory),
    ];
    for (reason, recorded) in reasons {
        assert_eq!(outcome_reason(reason), recorded, "{reason:?}");
    }
}

/// Asserts the end of an earlier attempt is not taken for the current one's: a job whose first
/// attempt the kernel ended at its memory limit, retried, freed and placed again, is told by the
/// free's reason when its second attempt's allocation is freed for its host's absence or a
/// cancel, never as the first attempt's failure. Catches the history's last entry read without
/// its attempt number.
#[test]
fn an_earlier_attempts_end_is_not_told_for_the_next_attempt() {
    let (_store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    jobs.transition(&job.id, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(&job.id, JobState::Starting, JobState::Running)
        .unwrap();
    let killed = AttemptRecord::of_end(&JobEnd::Memory {
        exit_code: Some(137),
        output: Output::default(),
    });
    let queued = jobs
        .retry_for_memory(&job.id, killed, 1 << 30, 2 << 30)
        .unwrap();
    assert_eq!(
        recorded_end(&queued),
        run(OutcomeState::Failed, Some(OutcomeReason::Memory)),
        "the first attempt"
    );
    free_allocation(&jobs, &job.id, Freed::HostConfirmed).unwrap();
    jobs.place(&job.id, HostId::new("host-b").unwrap(), BOOKED)
        .unwrap();
    let second = jobs.get_job(&job.id).unwrap().unwrap();
    assert_eq!(second.attempt.number(), 2);
    assert_eq!(second.attempt.history().last().map(|a| a.number), Some(1));
    assert_eq!(recorded_end(&second), None, "the second attempt");
    let cases = [
        (EndReason::HostAbsent, run(OutcomeState::Lost, None)),
        (
            EndReason::Cancelled,
            run(OutcomeState::Cancelled, Some(OutcomeReason::Cancelled)),
        ),
    ];
    for (reason, end) in cases {
        assert_eq!(outcome(Some(&second), Some(reason)), end, "{reason:?}");
    }
}
