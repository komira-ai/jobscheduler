//! How `GetUsage` tells the end of a job's booking, from the job's end through the free of its
//! allocation and the usage history row that free writes.

use std::num::NonZeroUsize;

use js_jobs::{AttemptRecord, JobEnd, JobState, Output, StartFailure};
use js_usage::{EndedHistory, JobOutcome};

use super::*;
use crate::agent_api::job_rig::{BOOKED, placed, spec, tables};
use crate::job_alloc::{Freed, cancel_and_free, free_allocation, lose_on_absent};

/// How a case brings its placed job to its end and frees its allocation.
#[derive(Debug)]
enum Ending {
    /// The job runs, ends as the end says, and its host confirms the container gone.
    Ran(JobEnd),
    /// The job ends as the end says without running, and its host confirms it gone.
    NeverRan(JobEnd),
    /// The job runs and the provider reads its host absent.
    HostAbsent,
    /// The job, placed, is cancelled with its allocation in one commit.
    CancelledPlaced,
    /// The job runs, the kernel kills it at its own memory limit, a retry queues it again, and
    /// its host confirms the attempt's container gone.
    MemoryRetry,
}

/// An exit with `code`.
fn exited(exit_code: i32) -> JobEnd {
    JobEnd::Exited {
        exit_code,
        output: Output::default(),
    }
}

/// The ended reason of the one usage history row `ending` writes, and the end state and result
/// reason `GetUsage` tells for it.
fn told(ending: &Ending) -> (EndedReason, i32, i32) {
    let (store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let id = job.id.clone();
    let run = || {
        jobs.transition(&id, JobState::Placed, JobState::Starting)
            .unwrap();
        jobs.transition(&id, JobState::Starting, JobState::Running)
            .unwrap();
    };
    let confirm = || {
        free_allocation(&jobs, &id, Freed::HostConfirmed).unwrap();
    };
    match ending {
        Ending::Ran(end) => {
            run();
            jobs.end_job(&id, end.clone()).unwrap();
            confirm();
        }
        Ending::NeverRan(end) => {
            jobs.end_job(&id, end.clone()).unwrap();
            confirm();
        }
        Ending::HostAbsent => {
            run();
            lose_on_absent(&jobs, &id).unwrap();
        }
        Ending::CancelledPlaced => cancel_and_free(&jobs, &job).unwrap(),
        Ending::MemoryRetry => {
            run();
            let killed = AttemptRecord::of_end(&JobEnd::Memory {
                exit_code: Some(137),
                output: Output::default(),
            });
            jobs.retry_for_memory(&id, killed, 1 << 30, 2 << 30)
                .unwrap();
            confirm();
        }
    }
    let limit = NonZeroUsize::new(10).unwrap();
    let mut rows = EndedHistory::new(&*store)
        .range(0, u64::MAX, limit)
        .unwrap()
        .rows;
    assert_eq!(rows.len(), 1, "{ending:?}: {rows:?}");
    let row = rows.remove(0);
    let reason = row.ended_reason;
    let record = record(row);
    (reason, record.end_state, record.ended_reason)
}

/// Asserts the end state and result reason `GetUsage` tells for a job's booking, for every way
/// a job's allocation is freed and every end a job's result gives: an exit 0 is succeeded and
/// an exit 1 failed (both freed as released), a memory stop, a host's memory, an input that
/// failed and a wall limit are failed with their reason, a cancel (of a running job, of a placed
/// one) is cancelled, an absent host and a job ended lost are lost, a start that timed out or
/// was refused failed to start, and an attempt a retry followed is told by its own end; and
/// that no case is told unspecified or queued. Catches a released booking told unspecified (success and failure
/// alike) and a failed start told queued.
#[test]
fn every_end_of_a_jobs_booking_is_told_as_a_terminal_state() {
    use wire::JobState as S;
    use wire::ResultReason as R;
    let output = Output::default;
    let cases = [
        (
            Ending::Ran(exited(0)),
            EndedReason::Released,
            S::Succeeded,
            R::Exit,
        ),
        (
            Ending::Ran(exited(1)),
            EndedReason::Released,
            S::Failed,
            R::Exit,
        ),
        (
            Ending::Ran(JobEnd::Memory {
                exit_code: Some(137),
                output: output(),
            }),
            EndedReason::Released,
            S::Failed,
            R::Memory,
        ),
        (
            Ending::Ran(JobEnd::HostMemory {
                exit_code: Some(137),
                output: output(),
            }),
            EndedReason::Released,
            S::Failed,
            R::HostMemory,
        ),
        (
            Ending::Ran(JobEnd::InputFailed {
                exit_code: Some(1),
                input_failure: "mount-gone".to_owned(),
                output: output(),
            }),
            EndedReason::Released,
            S::Failed,
            R::InputFailed,
        ),
        (
            Ending::Ran(JobEnd::Cancelled {
                exit_code: None,
                output: output(),
            }),
            EndedReason::Released,
            S::Cancelled,
            R::Cancelled,
        ),
        (
            Ending::CancelledPlaced,
            EndedReason::Released,
            S::Cancelled,
            R::Cancelled,
        ),
        (
            Ending::Ran(JobEnd::WallLimit {
                exit_code: None,
                output: output(),
            }),
            EndedReason::StoppedAtWallLimit,
            S::Failed,
            R::WallLimit,
        ),
        (
            Ending::HostAbsent,
            EndedReason::Lost,
            S::Lost,
            R::Unspecified,
        ),
        (
            Ending::Ran(JobEnd::Lost),
            EndedReason::Lost,
            S::Lost,
            R::Unspecified,
        ),
        (
            Ending::NeverRan(JobEnd::FailedToStart(StartFailure::StartTimeout)),
            EndedReason::FailedToStart,
            S::FailedToStart,
            R::Unspecified,
        ),
        (
            Ending::NeverRan(JobEnd::FailedToStart(StartFailure::AgentRefused)),
            EndedReason::FailedToStart,
            S::FailedToStart,
            R::Unspecified,
        ),
        (
            Ending::MemoryRetry,
            EndedReason::Released,
            S::Failed,
            R::Memory,
        ),
    ];
    for (ending, reason, state, result) in cases {
        let (stored, end_state, ended_reason) = told(&ending);
        assert_eq!(
            (stored, end_state, ended_reason),
            (reason, i32::from(state), i32::from(result)),
            "{ending:?}"
        );
        let unended = [S::Unspecified, S::Queued].map(i32::from);
        assert!(!unended.contains(&end_state), "{ending:?}: {end_state}");
    }
}

/// Asserts a row that says how its attempt ended is told by that end, whatever its ended reason
/// says alone: a released row as succeeded or failed with its reason, a lost row whose job had
/// exited 0 before its host was read absent as succeeded; and that an outcome with no reason is
/// told with an unspecified reason. Catches the ended reason's table read before the row's own
/// end, and a reason made up for an end that has none.
#[test]
fn a_rows_outcome_decides_how_it_is_told() {
    use wire::JobState as S;
    use wire::ResultReason as R;
    let told = |ended_reason, end| {
        let record = record(EndedRow {
            ended_reason,
            end: Some(end),
            ..ended("a", 10)
        });
        (record.end_state, record.ended_reason)
    };
    let run = |state, reason| JobOutcome { state, reason };
    let cases = [
        (
            EndedReason::Released,
            run(OutcomeState::Succeeded, Some(OutcomeReason::Exit)),
            S::Succeeded,
            R::Exit,
        ),
        (
            EndedReason::Released,
            run(OutcomeState::Failed, Some(OutcomeReason::Exit)),
            S::Failed,
            R::Exit,
        ),
        (
            EndedReason::Lost,
            run(OutcomeState::Succeeded, Some(OutcomeReason::Exit)),
            S::Succeeded,
            R::Exit,
        ),
        (
            EndedReason::Released,
            run(OutcomeState::Cancelled, Some(OutcomeReason::Cancelled)),
            S::Cancelled,
            R::Cancelled,
        ),
        (
            EndedReason::StoppedAtWallLimit,
            run(OutcomeState::Failed, Some(OutcomeReason::WallLimit)),
            S::Failed,
            R::WallLimit,
        ),
        (
            EndedReason::Released,
            run(OutcomeState::Failed, Some(OutcomeReason::InputFailed)),
            S::Failed,
            R::InputFailed,
        ),
        (
            EndedReason::Released,
            run(OutcomeState::Failed, Some(OutcomeReason::HostMemory)),
            S::Failed,
            R::HostMemory,
        ),
        (
            EndedReason::Released,
            run(OutcomeState::Failed, Some(OutcomeReason::Memory)),
            S::Failed,
            R::Memory,
        ),
        (
            EndedReason::Released,
            run(OutcomeState::Failed, None),
            S::Failed,
            R::Unspecified,
        ),
        (
            EndedReason::Lost,
            run(OutcomeState::Lost, None),
            S::Lost,
            R::Unspecified,
        ),
        (
            EndedReason::FailedToStart,
            run(OutcomeState::FailedToStart, None),
            S::FailedToStart,
            R::Unspecified,
        ),
    ];
    for (reason, end, state, result) in cases {
        assert_eq!(
            told(reason, end),
            (i32::from(state), i32::from(result)),
            "{reason:?} {end:?}"
        );
    }
}
