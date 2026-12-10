//! A job the kernel killed at its own memory limit, through the heartbeats and the placement
//! passes alone: the job service runs it again at once with a larger booking, outside any retry
//! policy, and it succeeds there; its class books higher next time; and a job that every booking
//! up to the largest host kills ends failed for memory after its bound, its events saying each
//! booking.

use std::collections::BTreeMap;
use std::time::Duration;

use js_agent_wire::{JobUsage, Outcome};
use js_jobs::{AllocationStep, ClientName, JobId, JobSpec, JobState, Needs, NewJob, ResultReason};
use js_types::{JobEventKind, Labels, Resources};

use crate::agent_api::job_rig::{FakeAgent, Rig, placing_rig, spec};

const GIB: u64 = 1 << 30;

/// The capabilities of a host whose agent tells two placements of one job apart
/// (`start-fence`), so a job's next attempt may run where its last did.
fn fenced() -> serde_json::Value {
    serde_json::json!({ "per-job": "true", "arch": "x86_64", "start-fence": "true" })
}

/// What the host of a run reported: `peak` bytes at most and 30 s of CPU time.
fn usage(peak: u64) -> JobUsage {
    JobUsage {
        peak_memory_bytes: peak,
        cpu_usage_usec: 30_000_000,
        cpu_throttle: None,
        cpu_pressure_some_usec: None,
        cpu_peak: None,
        peak_swap_bytes: None,
        peak_open_files: None,
    }
}

/// Submits the job `id` of the class `class` for the client of that name, its CPU and memory left
/// to the history and no retry policy.
fn submit(rig: &Rig, id: &str, class: &str) -> JobId {
    let labels = BTreeMap::from([("size-class".to_owned(), class.to_owned())]);
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec: JobSpec {
            needs: Needs::Shape(Resources::new(0, 0, 0, None).unwrap()),
            labels: Labels::from_caller(&labels).unwrap(),
            retry: None,
            ..spec()
        },
        priority: 0,
        client: Some(ClientName::parse(class).unwrap()),
    };
    rig.jobs.insert_queued(new).unwrap().record.id
}

/// The memory the current allocation of `id` books.
fn booked(rig: &Rig, id: &JobId) -> u64 {
    crate::job_alloc::booked_of(rig.allocation(id).booked).memory_bytes
}

/// The placed job `id`'s start reaches `agent`, which runs it; ten seconds later it ends as
/// `outcome` with `exit_code`, its host reporting a peak of `peak` bytes, and the server takes the
/// result and frees the allocation once the agent no longer lists the job; the pass after that
/// runs. Answers the memory the attempt booked.
async fn attempt(
    rig: &Rig,
    agent: &mut FakeAgent,
    id: &JobId,
    (outcome, exit_code): (Outcome, Option<i32>),
    peak: u64,
) -> u64 {
    assert_eq!(rig.job(id).state, JobState::Placed, "{id}");
    let memory = booked(rig, id);
    agent.take(&rig.beat(agent).await.unwrap());
    agent.run(id.as_str());
    rig.beat(agent).await.unwrap();
    rig.advance(Duration::from_secs(10));
    agent.end(id.as_str(), outcome, exit_code);
    agent.report(id.as_str(), usage(peak));
    agent.take(&rig.beat(agent).await.unwrap());
    rig.beat(agent).await.unwrap();
    memory
}

/// A job of a class with no history books the cold 4 GiB and is killed at its own limit holding
/// its booking: the server takes the result, frees the allocation and places the job again at
/// once, booking 8 GiB (twice what it was killed at), with no retry policy; there it succeeds
/// holding 6 GiB, its history the one kill, retried, and its attempt the second. The next job of
/// its class books 8 GiB, not the cold 4 GiB. Catches a kill for memory that ends the job, a retry
/// at the booking that killed it, a retry that waits out a backoff or for a policy, and a kill
/// that teaches its class nothing.
#[tokio::test]
async fn a_job_killed_at_its_limit_runs_again_with_twice_the_memory_and_its_class_books_more() {
    let mut rig = placing_rig("memory_retry_succeeds");
    rig.register_with("host-a", fenced());
    let mut agent = FakeAgent::new("host-a");
    let id = submit(&rig, "big-0", "big");
    rig.beat(&agent).await.unwrap();
    let killed = (Outcome::OutOfMemory, Some(137));
    let first = attempt(&rig, &mut agent, &id, killed, 4 * GIB).await;
    assert_eq!(first, 4 * GIB, "the cold size");
    let again = rig.job(&id);
    assert_eq!(again.state, JobState::Placed, "placed again at once");
    assert_eq!(again.attempt.number(), 2);
    assert_eq!(again.retry_memory_bytes, Some(8 * GIB));
    let second = attempt(
        &rig,
        &mut agent,
        &id,
        (Outcome::Succeeded, Some(0)),
        6 * GIB,
    )
    .await;
    assert_eq!(second, 8 * GIB, "twice what the first was killed at");
    let done = rig.job(&id);
    assert_eq!(done.state, JobState::Succeeded);
    assert_eq!(rig.allocation(&id).step, AllocationStep::Freed);
    let kills: Vec<(u32, Option<ResultReason>, bool)> = done
        .attempt
        .history()
        .iter()
        .map(|attempt| (attempt.number, attempt.end.reason, attempt.retried))
        .collect();
    assert_eq!(
        kills,
        [
            (1, Some(ResultReason::Memory), true),
            (2, Some(ResultReason::Exit), false),
        ]
    );
    let next = submit(&rig, "big-1", "big");
    rig.beat(&agent).await.unwrap();
    assert_eq!(rig.job(&next).state, JobState::Placed);
    assert_eq!(
        booked(&rig, &next),
        8 * GIB,
        "the class learned nothing from the kill"
    );
}

/// A job every attempt of which is killed at its own limit holding its booking, on a host of
/// 16 GiB, books 4, 8 and 16 GiB, then 16 GiB again (all the host has, less than the 32 GiB its
/// third kill asked for), and its fourth kill ends it failed for memory: three retries, each a
/// `RETRY_SCHEDULED` event naming what the attempt booked and what the next books. Catches a job
/// no host fits retried forever, one that stops before its booking reached the host, and a
/// final end that hides why.
#[tokio::test]
async fn a_job_no_host_fits_ends_failed_for_memory_after_its_booking_reached_the_host() {
    let mut rig = placing_rig("memory_retry_bound");
    rig.register_with("host-a", fenced());
    let mut agent = FakeAgent::new("host-a");
    let id = submit(&rig, "huge-0", "huge");
    rig.beat(&agent).await.unwrap();
    let killed = (Outcome::OutOfMemory, Some(137));
    let mut bookings = Vec::new();
    while rig.job(&id).state == JobState::Placed {
        let memory = booked(&rig, &id);
        bookings.push(attempt(&rig, &mut agent, &id, killed, memory).await / GIB);
        assert!(bookings.len() <= 4, "retried past its bound: {bookings:?}");
    }
    assert_eq!(bookings, [4, 8, 16, 16]);
    let ended = rig.job(&id);
    assert_eq!(ended.state, JobState::Failed);
    let reason = ended.result.as_ref().map(|result| result.reason);
    assert_eq!(reason, Some(ResultReason::Memory));
    let retries: Vec<&str> = ended
        .queue
        .events()
        .iter()
        .filter(|event| event.kind == JobEventKind::RetryScheduled)
        .map(|event| event.detail.as_str())
        .collect();
    let said = |number: u32, booked: u64, next: u64| {
        format!(
            "attempt {number} on host host-a ended: the kernel killed it at its own memory limit, \
             booked {booked} MiB; attempt {} books at least {next} MiB and may be placed now",
            number + 1
        )
    };
    assert_eq!(
        retries,
        [
            said(1, 4096, 8192),
            said(2, 8192, 16384),
            said(3, 16384, 32768),
        ]
    );
}
