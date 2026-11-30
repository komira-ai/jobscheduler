//! How the usage history row of a freed allocation says its attempt ended ([`run_end`]), in
//! the cases the store's own paths do not reach: a job whose row is gone, a free with no
//! reason, a job about to be ended in the commit that frees, and an end with no result.

use js_jobs::{EndReason, JobState, ResultReason, StartFailure};
use js_usage::{RunEnd, RunReason, RunState};

use super::{recorded_end, run_end, run_reason};
use crate::agent_api::job_rig::{BOOKED, placed, spec, tables};

/// The run end of `state` and `reason`.
fn run(state: RunState, reason: Option<RunReason>) -> Option<RunEnd> {
    Some(RunEnd { state, reason })
}

/// Asserts the run end of an allocation whose job's row is gone is what the free's reason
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
            run(RunState::Failed, Some(RunReason::WallLimit)),
        ),
        (
            Some(EndReason::Memory),
            run(RunState::Failed, Some(RunReason::Memory)),
        ),
        (
            Some(EndReason::Cancelled),
            run(RunState::Cancelled, Some(RunReason::Cancelled)),
        ),
        (Some(EndReason::HostAbsent), run(RunState::Lost, None)),
        (
            Some(EndReason::FailedPrepare),
            run(RunState::FailedToStart, None),
        ),
        (
            Some(EndReason::StartTimeout),
            run(RunState::FailedToStart, None),
        ),
        (Some(EndReason::Refused), run(RunState::FailedToStart, None)),
    ];
    for (reason, end) in cases {
        assert_eq!(run_end(None, reason), end, "{reason:?}");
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
            run(RunState::FailedToStart, None),
        ),
        (
            succeeded,
            Some(EndReason::HostAbsent),
            run(RunState::Succeeded, None),
        ),
        (succeeded, None, run(RunState::Succeeded, None)),
        (
            placed,
            Some(EndReason::FailedPrepare),
            run(RunState::FailedToStart, None),
        ),
        (
            placed,
            Some(EndReason::HostAbsent),
            run(RunState::Lost, None),
        ),
        (
            placed,
            Some(EndReason::Cancelled),
            run(RunState::Cancelled, Some(RunReason::Cancelled)),
        ),
        (placed, Some(EndReason::Exited), None),
        (placed, None, None),
    ];
    for (job, reason, end) in cases {
        let state = job.map(|job| job.state);
        assert_eq!(run_end(job, reason), end, "{state:?} {reason:?}");
    }
}

/// Asserts the end a job's record gives when its history holds no entry for the attempt: each
/// ended state is told as its run state, with no reason when the job has no result, and a job
/// in a live state (queued, placed, starting, running) has none; and that every reason a result
/// gives is recorded as its own. Catches a live state told as an end, a start failure's cause
/// lost from the failed-to-start state, and a result reason recorded as another.
#[test]
fn a_jobs_own_state_and_result_reason_are_recorded_as_they_are() {
    let (_store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    assert!(job.attempt.history().is_empty());
    let cases = [
        (JobState::Succeeded, run(RunState::Succeeded, None)),
        (JobState::Failed, run(RunState::Failed, None)),
        (JobState::Cancelled, run(RunState::Cancelled, None)),
        (JobState::Lost, run(RunState::Lost, None)),
        (
            JobState::FailedToStart(StartFailure::NoCapacity),
            run(RunState::FailedToStart, None),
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
    let reasons = [
        (ResultReason::Exit, RunReason::Exit),
        (ResultReason::WallLimit, RunReason::WallLimit),
        (ResultReason::Memory, RunReason::Memory),
        (ResultReason::Cancelled, RunReason::Cancelled),
        (ResultReason::InputFailed, RunReason::InputFailed),
        (ResultReason::HostMemory, RunReason::HostMemory),
    ];
    for (reason, recorded) in reasons {
        assert_eq!(run_reason(reason), recorded, "{reason:?}");
    }
}
