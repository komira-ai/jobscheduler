//! The retry for host memory of [`end_or_retry`]: a kill for its host's memory runs a job whose
//! memory the history sizes again at once on another host, whatever its policy, booking at least
//! twice the larger of what it booked and held; a victim (an attempt that held less than its
//! booking) runs again even once its booking can grow no more; the one end, an attempt that held
//! all of a booking that cannot grow, ends the job failed for memory, not for its host's memory;
//! and a cancel ends the job as before.

use js_jobs::{Booked, EndReason, Needs, ResourceUsage, ResultReason};
use js_types::Resources;

use super::*;

const GIB: u64 = 1 << 30;

/// The rig's spec, its memory and CPU left to the history, under `retry`.
fn sized(retry: Option<RetryPolicy>) -> js_jobs::JobSpec {
    js_jobs::JobSpec {
        needs: Needs::Shape(Resources::new(0, 0, 0, None).unwrap()),
        ..spec_with(retry)
    }
}

/// A share of the host that books `memory` bytes.
fn share(memory: u64) -> Booked {
    Booked::Shape {
        cpu_millis: 1500,
        memory_bytes: memory,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    }
}

/// The end of an attempt the kernel ended for its host's memory while its group held `held`
/// bytes (`None`: its host reported no usage).
fn ended_for_host(held: Option<u64>) -> JobEnd {
    let usage = held.map(|held| ResourceUsage {
        cpu_time: Duration::from_secs(1),
        peak_memory_bytes: held,
        cpu_throttle: None,
        cpu_pressure_some: None,
        cpu_peak: None,
        peak_swap_bytes: None,
        peak_open_files: None,
    });
    JobEnd::HostMemory {
        exit_code: Some(137),
        output: Output {
            usage,
            ..Output::default()
        },
    }
}

/// Moves the placed job `id` to running.
fn run(jobs: &ServerJobs, id: &JobId) -> JobRecord {
    jobs.transition(id, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(id, JobState::Starting, JobState::Running)
        .unwrap()
}

/// The job `id` with `spec`, placed on `h1` booking `memory` bytes and running.
fn running_at(jobs: &ServerJobs, id: &str, spec: js_jobs::JobSpec, memory: u64) -> JobRecord {
    let job = placed(jobs, id, "h1", spec, share(memory)).0;
    run(jobs, &job.id)
}

/// The queued job `id` run again: its last allocation freed, placed on `host_id` booking `memory`
/// bytes and running.
fn again_at(jobs: &ServerJobs, id: &JobId, host_id: &str, memory: u64) -> JobRecord {
    jobs.free(id, EndReason::Memory).unwrap();
    jobs.place(id, host(host_id), share(memory)).unwrap();
    run(jobs, id)
}

/// Asserts that a kill for its host's memory of a history-sized job queues its next attempt at
/// once with no policy, a policy of one attempt and one of three alike: the next attempt books at
/// least twice the most the attempt held (above its booking), the attempt is kept as a retried
/// kill for host memory, its host is barred, the queue note names both bookings, the retry is
/// counted as `host-memory` and no attempt as exhausted. Catches a host-memory kill run again at
/// its old booking, one that keeps its host, one that waits, and one counted as another retry.
#[test]
fn a_host_memory_kill_of_a_history_sized_job_runs_it_again_elsewhere_with_more_memory() {
    let (_store, jobs) = tables();
    let metrics = Counts::default();
    let policies = [None, Some(policy(1)), Some(policy(3))];
    for (index, retry) in policies.into_iter().enumerate() {
        let job = running_at(&jobs, &format!("job-{index}"), sized(retry), 2 * GIB);
        let now = jobs.now().unwrap();
        let settled = end_or_retry(&jobs, &job, ended_for_host(Some(3 * GIB)), &metrics).unwrap();
        let Settled::Retried(queued) = settled else {
            panic!("{retry:?}: the job ended: {settled:?}");
        };
        assert_eq!(reread(&jobs, &job.id), queued, "{retry:?}");
        assert_eq!(queued.state, JobState::Queued, "{retry:?}");
        assert_eq!(queued.retry_memory_bytes, Some(6 * GIB), "{retry:?}");
        assert_eq!(queued.attempt.retry_not_before(), Some(now), "{retry:?}");
        assert!(
            matches!(
                queued.prepare_bars.get(&host("h1")),
                Some(Exclusion::Until(_))
            ),
            "{retry:?}: {:?}",
            queued.prepare_bars
        );
        let attempt = queued.attempt.history().last().unwrap();
        assert_eq!(
            (attempt.end.reason, attempt.end.exit_code, attempt.retried),
            (Some(ResultReason::HostMemory), Some(137), true),
            "{retry:?}"
        );
        assert_eq!(
            queued.queue.detail(),
            "attempt 1 on host h1 ended: the kernel ended it for its host's memory, booked 2048 \
             MiB; attempt 2 books at least 6144 MiB and may be placed now",
            "{retry:?}"
        );
    }
    assert_eq!(metrics.retried(), vec![RetryOutcome::HostMemory; 3]);
    assert_eq!(metrics.exhausted(), 0);
}

/// Asserts that a history-sized job whose attempts the kernel ends for their host's memory, every
/// one a victim (each held less than it booked, or its host reported nothing held), runs again
/// each time on another host, its booking stepped up and then held where the largest host stops
/// it (each later attempt booked less than an earlier retry asked for), and that the attempt after
/// the last of them runs to its end and the job succeeds. Catches a host-memory end that ends the
/// job after a count of them, one that ends a victim whose booking can no longer grow, and one
/// that lowers what an earlier retry asked for.
#[test]
fn a_victim_of_host_memory_runs_again_however_often_and_its_job_then_succeeds() {
    let (_store, jobs) = tables();
    let metrics = Counts::default();
    let largest = 4 * GIB;
    let mut job = running_at(&jobs, "victim", sized(None), GIB);
    // What each attempt held, and the least the attempts after it book.
    let rounds = [
        (Some(GIB / 2), 2 * GIB),
        (None, 4 * GIB),
        (Some(GIB), 8 * GIB),
        (Some(3 * GIB), 8 * GIB),
        (None, 8 * GIB),
        (Some(largest - 1), 8 * GIB),
    ];
    for (round, (held, asked)) in rounds.into_iter().enumerate() {
        let settled = end_or_retry(&jobs, &job, ended_for_host(held), &metrics).unwrap();
        let Settled::Retried(queued) = settled else {
            panic!("round {round}: the job ended: {settled:?}");
        };
        assert_eq!(queued.retry_memory_bytes, Some(asked), "round {round}");
        // The placement books the least asked for, held at the largest host's memory.
        job = again_at(
            &jobs,
            &job.id,
            &format!("h{}", round + 2),
            asked.min(largest),
        );
    }
    assert_eq!(job.attempt.host_memory(), 6);
    let settled = end_or_retry(&jobs, &job, exited(0), &metrics).unwrap();
    let Settled::Ended(done) = settled else {
        panic!("the last attempt's end: {settled:?}");
    };
    assert_eq!(done.state, JobState::Succeeded);
    assert_eq!(done.attempt.number(), 7);
    assert_eq!(metrics.retried(), vec![RetryOutcome::HostMemory; 6]);
    assert_eq!(metrics.exhausted(), 0);
}

/// Asserts that the one host-memory kill that ends the job is an attempt that held at least all it
/// was booked when its booking could not grow, and that it ends the job failed for memory (the
/// job's own), with its exit status, counted neither as a retry nor as exhaustion: a history-sized
/// job booked less than an earlier retry asked for (the largest host's memory held it back), and
/// a job that names its memory and held all of it. Catches a job that fills the largest host and
/// loops for ever, and one that ends for its host's memory.
#[test]
fn a_host_memory_kill_that_held_all_a_booking_that_cannot_grow_ends_the_job_for_memory() {
    let (_store, jobs) = tables();
    let metrics = Counts::default();
    let job = running_at(&jobs, "held-back", sized(None), 4 * GIB);
    let settled = end_or_retry(&jobs, &job, ended_for_host(None), &metrics).unwrap();
    assert!(matches!(settled, Settled::Retried(_)), "{settled:?}");
    let held_back = again_at(&jobs, &job.id, "h2", 4 * GIB);
    assert_eq!(held_back.retry_memory_bytes, Some(8 * GIB));
    let named = running_at(&jobs, "named", spec_with(None), GIB);
    for (job, held) in [(held_back, 5 * GIB), (named, GIB)] {
        let settled = end_or_retry(&jobs, &job, ended_for_host(Some(held)), &metrics).unwrap();
        let Settled::Ended(ended) = settled else {
            panic!("{}: retried: {settled:?}", job.id);
        };
        assert_eq!(reread(&jobs, &job.id), ended, "{}", job.id);
        assert_eq!(ended.state, JobState::Failed, "{}", job.id);
        let result = ended.result.unwrap();
        assert_eq!(
            (result.reason, result.exit_code),
            (ResultReason::Memory, Some(137)),
            "{}",
            job.id
        );
    }
    assert_eq!(metrics.retried(), vec![RetryOutcome::HostMemory]);
    assert_eq!(metrics.exhausted(), 0);
}

/// Asserts that a kill for its host's memory of a job whose cancel was asked for ends the job as
/// before, for its host's memory, and is not counted as a retry. Catches a host-memory retry that
/// wins over a cancel.
#[test]
fn a_cancel_wins_over_a_host_memory_retry() {
    let (_store, jobs) = tables();
    let metrics = Counts::default();
    let job = running_at(&jobs, "asked", sized(None), 2 * GIB);
    let asked = jobs.request_cancel(&job.id).unwrap();
    let settled = end_or_retry(&jobs, &asked, ended_for_host(Some(GIB)), &metrics).unwrap();
    let Settled::Ended(ended) = settled else {
        panic!("retried: {settled:?}");
    };
    let reason = ended.result.as_ref().map(|result| result.reason);
    assert_eq!(reason, Some(ResultReason::HostMemory));
    assert!(metrics.retried().is_empty());
}
