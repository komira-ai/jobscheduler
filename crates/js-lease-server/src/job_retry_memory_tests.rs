//! The retry for memory of [`end_or_retry`]: a kill at the job's own memory limit runs a job
//! whose memory the history sizes again at once, whatever its policy, booking at least twice what
//! it was killed at; the ends of the rule (a named memory, a kill below the booking, a cancel)
//! end the job as before; the retries stop once the booking stops growing; a late report of the
//! kill, and a store that fails, change and count nothing.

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

/// The end of an attempt the kernel killed at its own memory limit while its group held `held`
/// bytes.
fn killed(held: u64) -> JobEnd {
    let usage = ResourceUsage {
        cpu_time: Duration::from_secs(1),
        peak_memory_bytes: held,
        cpu_throttle: None,
        cpu_pressure_some: None,
        cpu_peak: None,
        peak_swap_bytes: None,
        peak_open_files: None,
    };
    JobEnd::Memory {
        exit_code: Some(137),
        output: Output {
            usage: Some(usage),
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

/// The queued job `id` run again: its last allocation freed, placed on `h1` booking `memory`
/// bytes and running.
fn again(jobs: &ServerJobs, id: &JobId, memory: u64) -> JobRecord {
    jobs.free(id, EndReason::Memory).unwrap();
    jobs.place(id, host("h1"), share(memory)).unwrap();
    run(jobs, id)
}

/// The memory the allocation of the job `id` books.
fn booked_memory(jobs: &ServerJobs, id: &JobId) -> u64 {
    let allocation = jobs.get_allocation(id).unwrap().unwrap();
    let Booked::Shape { memory_bytes, .. } = allocation.booked else {
        panic!("{id} books the whole host");
    };
    memory_bytes
}

/// Asserts that a kill of a history-sized job at or above its booking queues its next attempt at
/// once with no policy, a policy of one attempt and one of three alike: the next attempt books at
/// least twice the most the attempt held (above its booking), the attempt is kept as a retried
/// kill for memory, the retry is counted as `memory` and no attempt as exhausted. Catches a kill
/// for memory that still ends the job, one run again only under a policy, a wait before it, and
/// a next booking of the booking alone.
#[test]
fn a_kill_of_a_history_sized_job_runs_it_again_at_once_with_more_memory_whatever_its_policy() {
    let (_store, jobs) = tables();
    let metrics = Counts::default();
    let policies = [None, Some(policy(1)), Some(policy(3))];
    for (index, retry) in policies.into_iter().enumerate() {
        let job = running_at(&jobs, &format!("job-{index}"), sized(retry), 2 * GIB);
        let settled = end_or_retry(&jobs, &job, killed(3 * GIB), &metrics).unwrap();
        let Settled::Retried(queued) = settled else {
            panic!("{retry:?}: the job ended: {settled:?}");
        };
        assert_eq!(reread(&jobs, &job.id), queued, "{retry:?}");
        assert_eq!(queued.state, JobState::Queued, "{retry:?}");
        assert_eq!(queued.retry_memory_bytes, Some(6 * GIB), "{retry:?}");
        let attempt = queued.attempt.history().last().unwrap();
        assert_eq!(
            queued.attempt.retry_not_before(),
            Some(attempt.ended_at),
            "{retry:?}: a wait before the next attempt"
        );
        assert_eq!(
            (attempt.end.reason, attempt.retried),
            (Some(ResultReason::Memory), true),
            "{retry:?}"
        );
    }
    assert_eq!(metrics.retried(), vec![RetryOutcome::Memory; 3]);
    assert_eq!(metrics.exhausted(), 0);
}

/// Asserts that a kill the rule does not run again ends the job failed for memory, as before, and
/// counts no retry and no exhausted attempt: a job that names its memory (with and without a
/// policy), a kill below the booking (a limit of the job's own), and a job whose cancel was asked
/// for. Catches the service changing a booking a client gave, a job-set limit doubled up to the
/// largest host, and a retry that outlives a cancel.
#[test]
fn a_kill_the_rule_does_not_run_again_ends_the_job_failed_for_memory() {
    let (_store, jobs) = tables();
    let metrics = Counts::default();
    let named = running_at(&jobs, "job-named", spec_with(None), GIB);
    let named_policy = running_at(&jobs, "job-named-policy", spec_with(Some(policy(3))), GIB);
    let below = running_at(&jobs, "job-below", sized(None), 4 * GIB);
    let asked = running_at(&jobs, "job-asked", sized(Some(policy(3))), GIB);
    jobs.request_cancel(&asked.id).unwrap();
    let asked = reread(&jobs, &asked.id);
    let cases = [
        (named, GIB),
        (named_policy, GIB),
        (below, 3 * GIB),
        (asked, GIB),
    ];
    for (job, held) in cases {
        let settled = end_or_retry(&jobs, &job, killed(held), &metrics).unwrap();
        let Settled::Ended(ended) = settled else {
            panic!("{}: run again: {settled:?}", job.id);
        };
        assert_eq!(ended.state, JobState::Failed, "{}", job.id);
        let reason = ended.result.as_ref().map(|result| result.reason);
        assert_eq!(reason, Some(ResultReason::Memory), "{}", job.id);
        assert_eq!(ended.retry_memory_bytes, None, "{}", job.id);
    }
    assert_eq!(metrics.retried(), Vec::<RetryOutcome>::new());
    assert_eq!(metrics.exhausted(), 0);
}

/// Asserts that a job every attempt of which is killed at its booking, on hosts whose most memory
/// is 8 GiB, runs at 1, 2, 4 and 8 GiB and ends failed for memory at its fifth kill, which came at
/// 8 GiB again (less than the 16 GiB the fourth asked for), with its whole policy of two attempts
/// left: four retries for memory, counted, and its history the four retried kills. Catches a job
/// no host fits retried forever, one stopped before its booking reached the largest host, and
/// the retries charged to its policy.
#[test]
fn a_job_killed_at_every_booking_ends_once_its_booking_stops_growing() {
    let (_store, jobs) = tables();
    let metrics = Counts::default();
    let host_memory = 8 * GIB;
    let mut job = running_at(&jobs, "job-grows", sized(Some(policy(2))), GIB);
    let mut bookings = Vec::new();
    let ended = loop {
        let booked = booked_memory(&jobs, &job.id);
        bookings.push(booked / GIB);
        match end_or_retry(&jobs, &job, killed(booked), &metrics).unwrap() {
            Settled::Retried(queued) => {
                let next = queued.retry_memory_bytes.unwrap().min(host_memory);
                job = again(&jobs, &job.id, next);
            }
            Settled::Ended(ended) => break ended,
        }
    };
    assert_eq!(bookings, [1, 2, 4, 8, 8]);
    assert_eq!(ended.state, JobState::Failed);
    let reason = ended.result.as_ref().map(|result| result.reason);
    assert_eq!(reason, Some(ResultReason::Memory));
    assert_eq!(ended.retry_memory_bytes, Some(16 * GIB));
    let kills: Vec<(u32, Option<ResultReason>, bool)> = ended
        .attempt
        .history()
        .iter()
        .map(|attempt| (attempt.number, attempt.end.reason, attempt.retried))
        .collect();
    let memory = Some(ResultReason::Memory);
    assert_eq!(
        kills,
        [
            (1, memory, true),
            (2, memory, true),
            (3, memory, true),
            (4, memory, true),
            (5, memory, false),
        ]
    );
    assert_eq!(ended.attempt.policy_number(), 1, "the policy was charged");
    assert_eq!(metrics.retried(), vec![RetryOutcome::Memory; 4]);
    assert_eq!(metrics.exhausted(), 0);
}

/// Asserts that a kill reported again after the job was run again (its record now queued), and a
/// kill of a record that holds no allocation, are refused as the job's state taking no end,
/// changing nothing and counting nothing, and that a
/// read of the allocation and a commit that fail are the caller's errors, the job left running and
/// nothing counted. Catches a late report that queues a second attempt or ends the queued job,
/// and a retry counted before its commit.
#[test]
fn a_late_report_and_a_failing_store_change_and_count_nothing() {
    let (store, jobs) = tables();
    let metrics = Counts::default();
    let job = running_at(&jobs, "job-late", sized(None), GIB);
    let Settled::Retried(queued) = end_or_retry(&jobs, &job, killed(GIB), &metrics).unwrap() else {
        panic!("the first kill was not run again");
    };
    let err = end_or_retry(&jobs, &queued, killed(GIB), &metrics).unwrap_err();
    assert!(
        matches!(err, JobStoreError::IllegalTransition { .. }),
        "{err:?}"
    );
    assert_eq!(reread(&jobs, &job.id), queued);

    // A record read as running whose job never held an allocation (no row): nothing is run again,
    // and the end is the store's to refuse.
    let id = JobId::parse("job-unplaced").unwrap();
    let new = js_jobs::NewJob {
        id: Some(id.clone()),
        spec: sized(None),
        priority: 0,
        client: None,
    };
    let mut unplaced = jobs.insert_queued(new).unwrap().record;
    unplaced.state = JobState::Running;
    let err = end_or_retry(&jobs, &unplaced, killed(GIB), &metrics).unwrap_err();
    assert!(
        matches!(err, JobStoreError::IllegalTransition { .. }),
        "{err:?}"
    );
    assert_eq!(reread(&jobs, &id).state, JobState::Queued);

    for (index, fail) in [0, 1].into_iter().enumerate() {
        let job = running_at(&jobs, &format!("job-fail-{index}"), sized(None), GIB);
        match fail {
            0 => store.fail_read_after(0),
            _ => store.fail_next(),
        }
        let err = end_or_retry(&jobs, &job, killed(GIB), &metrics).unwrap_err();
        assert!(matches!(err, JobStoreError::Store(_)), "{index}: {err:?}");
        assert_eq!(reread(&jobs, &job.id).state, JobState::Running, "{index}");
    }
    assert_eq!(metrics.retried(), vec![RetryOutcome::Memory]);
}
