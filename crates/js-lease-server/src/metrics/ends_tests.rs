//! What the recorder counts of the ends of jobs ([`super::ends`]): `js_jobs_ended_total` by the
//! state a job ended in and why, and `js_job_memory_ends_total` by the kind of memory kill a job
//! met and how it came out. The ends are told by the job store's commits, so these tests end
//! jobs through the server's routes and through the job store alike, over a recorder set as the
//! server's meter, and read the text a scrape writes.

use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::Outcome;
use js_jobs::{
    AttemptRecord, Booked, EndReason, JobEnd, JobId, JobSpec, JobState, Output, StartFailure,
};
use js_types::HostId;

use super::*;
use crate::agent_api::job_rig::{BOOKED, FakeAgent, Rig, clocked_rig, placed, rig, spec};
use crate::job_expiry::JobLimits;

/// How long a round of beats steps the clock: below the registry's grace (15 s).
const STEP: Duration = Duration::from_secs(10);

/// The registry's grace: a host not heard for longer is silent.
const GRACE: Duration = Duration::from_millis(js_agent_wire::DEFAULT_GRACE_MS);

/// A booking of twice [`BOOKED`]'s memory, as the attempt after a kill at its own limit books.
const DOUBLED: Booked = Booked::Shape {
    cpu_millis: 1500,
    memory_bytes: 2 << 30,
    disk_bytes: 2 << 30,
    accelerators: 0,
};

/// A recorder the server of `rig` counts its events on, ends included.
fn metered(rig: &Rig) -> Arc<Recorder> {
    let recorder = Arc::new(Recorder::default());
    rig.agents
        .set_meter(Meter::new(recorder.clone(), Arc::new(NoMetrics)));
    recorder
}

/// The series of `family` that `recorder`'s text writes, each line as written.
fn series(recorder: &Recorder, family: &str) -> Vec<String> {
    let text = rendered(recorder);
    let opens = format!("{family}{{");
    let lines = text.lines().filter(|line| line.starts_with(&opens));
    lines.map(str::to_owned).collect()
}

/// The series of `family` that `recorder` counted above zero, each line as written.
fn counted(recorder: &Recorder, family: &str) -> Vec<String> {
    let mut lines = series(recorder, family);
    lines.retain(|line| !line.ends_with(" 0"));
    lines
}

/// A job with no retry policy.
fn once() -> JobSpec {
    JobSpec {
        retry: None,
        ..spec()
    }
}

/// One heartbeat of `agent`, and its reply taken.
async fn beat(rig: &Rig, agent: &mut FakeAgent) {
    let reply = rig.beat(agent).await.unwrap();
    agent.take(&reply);
}

/// The agent `agent` takes the job `id`'s start and runs it, and lists it running.
async fn run_on(rig: &Rig, agent: &mut FakeAgent, id: &JobId) {
    beat(rig, agent).await;
    agent.run(id.as_str());
    beat(rig, agent).await;
    assert_eq!(rig.job(id).state, JobState::Running);
}

/// Asserts that a job lost with its host, and a job the kernel ended for its host's memory that
/// the server ran again on another host where it then succeeded, are counted by how each ended:
/// one `lost`/`host-lost` end, one `succeeded`/`exit` end and one `host-memory` job that was
/// retried and succeeded, and nothing else in either family; the killed attempt itself is a
/// retry, not an end. The ends go through the server's own paths (the heartbeat that lists the
/// kill and the result, and the hello that does not list the lost job), which tell the job
/// store's commits to the meter. Catches a family that is missing, a loss that is not counted
/// as an end (so lost jobs cannot be told from the others), a kill that is retried counted as
/// a failed end, and a retried job's success not counted under the kill it met.
#[tokio::test]
async fn a_lost_job_and_a_host_memory_kill_retried_to_success_count_by_their_ends() {
    let mut rig = clocked_rig("metrics_ends_server", true, JobLimits::DEFAULT);
    rig.register("host-0", true);
    rig.register("host-1", true);
    let mut agents = [FakeAgent::new("host-0"), FakeAgent::new("host-1")];
    let recorder = metered(&rig);

    let killed = placed(&rig.jobs, "job-killed", "host-0", once(), BOOKED)
        .0
        .id;
    run_on(&rig, &mut agents[0], &killed).await;
    agents[0].end_for_host_memory(killed.as_str(), Outcome::Failed, Some(137));
    beat(&rig, &mut agents[0]).await;
    assert_eq!(rig.job(&killed).state, JobState::Queued);
    assert_eq!(
        counted(&recorder, "js_jobs_ended_total"),
        Vec::<String>::new()
    );
    // The host lists the job no more: the job is placed again, on the other host.
    beat(&rig, &mut agents[0]).await;
    rig.advance(STEP);
    rig.tick();
    for agent in &mut agents {
        beat(&rig, agent).await;
    }
    assert_eq!(rig.allocation(&killed).host.as_str(), "host-1");
    run_on(&rig, &mut agents[1], &killed).await;
    agents[1].end(killed.as_str(), Outcome::Succeeded, Some(0));
    beat(&rig, &mut agents[1]).await;
    assert_eq!(rig.job(&killed).state, JobState::Succeeded);

    let lost = placed(&rig.jobs, "job-lost", "host-0", once(), BOOKED).0.id;
    run_on(&rig, &mut agents[0], &lost).await;
    rig.advance(GRACE + Duration::from_secs(1));
    rig.register("host-0", true);
    beat(&rig, &mut FakeAgent::new("host-0")).await;
    assert_eq!(rig.job(&lost).state, JobState::Lost);

    assert_eq!(
        counted(&recorder, "js_jobs_ended_total"),
        [
            r#"js_jobs_ended_total{state="lost",reason="host-lost"} 1"#,
            r#"js_jobs_ended_total{state="succeeded",reason="exit"} 1"#,
        ]
    );
    assert_eq!(
        counted(&recorder, "js_job_memory_ends_total"),
        [r#"js_job_memory_ends_total{kind="host-memory",outcome="retried-succeeded"} 1"#]
    );
}

/// Records the job `id` and places it on `host-a`; it is placed, unless `running`, when it is
/// moved on to running.
fn on_host(rig: &Rig, id: &str, running: bool) -> JobId {
    let id = placed(&rig.jobs, id, "host-a", spec(), BOOKED).0.id;
    if running {
        to_running(rig, &id);
    }
    id
}

/// Moves the placed job `id` to running.
fn to_running(rig: &Rig, id: &JobId) {
    let jobs = &rig.jobs;
    jobs.transition(id, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(id, JobState::Starting, JobState::Running)
        .unwrap();
}

/// Records the job `id` as queued.
fn queued(rig: &Rig, id: &str) -> JobId {
    let new = js_jobs::NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec: spec(),
        priority: 0,
        client: None,
    };
    rig.jobs.insert_queued(new).unwrap().record.id
}

fn exited(exit_code: i32) -> JobEnd {
    JobEnd::Exited {
        exit_code,
        output: Output::default(),
    }
}

fn memory() -> JobEnd {
    JobEnd::Memory {
        exit_code: Some(137),
        output: Output::default(),
    }
}

fn host_memory() -> JobEnd {
    JobEnd::HostMemory {
        exit_code: Some(137),
        output: Output::default(),
    }
}

/// Asserts that every way a job ends is counted under its own state and reason, once: an exit
/// zero (`succeeded`/`exit`), an exit non-zero, a stop at the wall limit, a kill at the job's own
/// memory limit, a kill for its host's memory and a failed input (`failed`, by the result's
/// reason), a cancel of a queued job (`cancelled`), each start failure (`failed-to-start`, by
/// its code, a refusal with the agent's code as `agent-refused`), a loss with no cause recorded
/// (`host-lost`) and one for a silent host (`host-silent`); that an end told again (a result
/// resent) is not counted again; and that the two kills are each counted as the end of their
/// job in the memory family, under their kind. Catches a state or reason written under
/// another's label, an end that is not counted, an end counted twice, and a series missing
/// from the text before its first end.
#[test]
fn every_end_is_counted_once_under_its_state_and_reason() {
    let rig = rig("metrics_ends_every", true);
    let recorder = metered(&rig);
    let zero = series(&recorder, "js_jobs_ended_total");
    assert!(
        zero.iter().all(|line| line.ends_with("} 0")),
        "every series is written from the start, at zero: {zero:?}"
    );
    let ran = [
        exited(0),
        exited(2),
        JobEnd::WallLimit {
            exit_code: None,
            output: Output::default(),
        },
        memory(),
        host_memory(),
        JobEnd::InputFailed {
            exit_code: Some(1),
            input_failure: "mount-gone".to_owned(),
            output: Output::default(),
        },
        JobEnd::Lost,
        JobEnd::HostSilent,
    ];
    for (n, end) in ran.into_iter().enumerate() {
        let id = on_host(&rig, &format!("ran-{n}"), true);
        rig.jobs.end_job(&id, end).unwrap();
    }
    let unplaced = [
        StartFailure::StartTimeout,
        StartFailure::InputUnavailable,
        StartFailure::ExclusiveNotReady,
    ];
    for (n, failure) in unplaced.into_iter().enumerate() {
        let id = on_host(&rig, &format!("unplaced-{n}"), false);
        rig.jobs
            .end_job(&id, JobEnd::FailedToStart(failure))
            .unwrap();
    }
    let refused = on_host(&rig, "refused", false);
    let end = JobEnd::Refused {
        failure: StartFailure::AgentRefused,
        detail: "invalid-job".to_owned(),
    };
    rig.jobs.end_job(&refused, end).unwrap();
    let waits = queued(&rig, "waits");
    let no_capacity = JobEnd::FailedToStart(StartFailure::NoCapacity);
    rig.jobs.end_job(&waits, no_capacity).unwrap();
    let asked = queued(&rig, "asked");
    rig.jobs.request_cancel(&asked).unwrap();
    // An end told again of a job that ended ends nothing more.
    rig.jobs.end_job(&asked, exited(0)).unwrap();
    rig.jobs.end_job(&refused, JobEnd::Lost).unwrap();

    let ones: Vec<String> = zero.iter().map(|line| line.replace("} 0", "} 1")).collect();
    assert_eq!(series(&recorder, "js_jobs_ended_total"), ones);
    assert_eq!(
        counted(&recorder, "js_job_memory_ends_total"),
        [
            r#"js_job_memory_ends_total{kind="host-memory",outcome="final"} 1"#,
            r#"js_job_memory_ends_total{kind="own-limit",outcome="final"} 1"#,
        ]
    );
}

/// Ends the running job `id`'s attempt as `end` says and queues its next: for a kill at its own
/// limit as the memory retry does, booking [`DOUBLED`], else as a retry does, at once.
fn retried(rig: &Rig, id: &JobId, end: &JobEnd) {
    let record = AttemptRecord::of_end(end);
    let jobs = &rig.jobs;
    match end {
        JobEnd::Memory { .. } => jobs.retry_for_memory(id, record, 1 << 30, 2 << 30),
        _ => jobs.retry_txn(id, record, jobs.now().unwrap()),
    }
    .unwrap();
}

/// Frees the allocation of the queued job `id`'s attempt that ended, as its host's listing
/// does once the container is gone, places the job again on `host-b`, booking [`DOUBLED`], and
/// moves it to running.
fn again(rig: &Rig, id: &JobId) {
    rig.jobs.free(id, EndReason::Memory).unwrap();
    rig.jobs
        .place(id, HostId::new("host-b").unwrap(), DOUBLED)
        .unwrap();
    to_running(rig, id);
}

/// Asserts that a job an attempt of which the kernel killed for memory is counted at its end
/// by the kind of kill and how it came out: `final` for a job the kill ended (with no retry, or
/// after a retry for the other kind), `retried-succeeded` for a job run again that then
/// succeeded, and `retried-failed` for one run again that then ended any other way (an exit
/// non-zero, a kill of the other kind, a cancel while it waited for its next attempt); a job
/// that met both kinds is counted under each; a retry alone, and a job that met no kill, count
/// nothing. Catches a kill counted at its retry rather than at the job's end, a retried job
/// counted as final, a success counted as a failure, and a kind left out for a job that met two.
#[test]
fn a_memory_kill_is_counted_at_its_jobs_end_by_kind_and_outcome() {
    let rig = rig("metrics_ends_memory", true);
    let recorder = metered(&rig);

    let grown = on_host(&rig, "grown", true);
    retried(&rig, &grown, &memory());
    assert_eq!(
        counted(&recorder, "js_job_memory_ends_total"),
        Vec::<String>::new(),
        "a retry is no end"
    );
    again(&rig, &grown);
    rig.jobs.end_job(&grown, exited(0)).unwrap();

    let grown_failed = on_host(&rig, "grown-failed", true);
    retried(&rig, &grown_failed, &memory());
    again(&rig, &grown_failed);
    rig.jobs.end_job(&grown_failed, exited(1)).unwrap();

    let moved_failed = on_host(&rig, "moved-failed", true);
    retried(&rig, &moved_failed, &host_memory());
    again(&rig, &moved_failed);
    rig.jobs.end_job(&moved_failed, exited(1)).unwrap();

    let both = on_host(&rig, "both", true);
    retried(&rig, &both, &host_memory());
    again(&rig, &both);
    rig.jobs.end_job(&both, memory()).unwrap();

    let cancelled = on_host(&rig, "cancelled", true);
    retried(&rig, &cancelled, &host_memory());
    rig.jobs.request_cancel(&cancelled).unwrap();
    assert_eq!(rig.job(&cancelled).state, JobState::Cancelled);

    let plain = on_host(&rig, "plain", true);
    rig.jobs.end_job(&plain, exited(1)).unwrap();

    assert_eq!(
        counted(&recorder, "js_job_memory_ends_total"),
        [
            r#"js_job_memory_ends_total{kind="host-memory",outcome="retried-failed"} 3"#,
            r#"js_job_memory_ends_total{kind="own-limit",outcome="final"} 1"#,
            r#"js_job_memory_ends_total{kind="own-limit",outcome="retried-failed"} 1"#,
            r#"js_job_memory_ends_total{kind="own-limit",outcome="retried-succeeded"} 1"#,
        ]
    );
    assert_eq!(
        counted(&recorder, "js_jobs_ended_total"),
        [
            r#"js_jobs_ended_total{state="cancelled",reason="cancelled"} 1"#,
            r#"js_jobs_ended_total{state="failed",reason="exit"} 3"#,
            r#"js_jobs_ended_total{state="failed",reason="memory"} 1"#,
            r#"js_jobs_ended_total{state="succeeded",reason="exit"} 1"#,
        ]
    );
}

/// Asserts that the ends of a job store go to the meter its agent side holds when each end
/// commits: none is counted while no meter is set (the meter that counts nothing takes them),
/// and each after it is. Catches ends told to a meter fixed when the job store was opened,
/// before the server set the one it serves.
#[test]
fn ends_go_to_the_meter_set_when_they_commit() {
    let rig = rig("metrics_ends_late", true);
    let early = on_host(&rig, "early", true);
    rig.jobs.end_job(&early, exited(0)).unwrap();
    let recorder = metered(&rig);
    assert_eq!(
        counted(&recorder, "js_jobs_ended_total"),
        Vec::<String>::new()
    );
    let late = on_host(&rig, "late", true);
    rig.jobs.end_job(&late, exited(0)).unwrap();
    assert_eq!(
        counted(&recorder, "js_jobs_ended_total"),
        [r#"js_jobs_ended_total{state="succeeded",reason="exit"} 1"#]
    );
    // A second hook on the same job store is ignored: the ends still go to the agent side's.
    let other = Arc::default();
    counting_ends(Arc::clone(&rig.jobs), &other);
    let last = on_host(&rig, "last", true);
    rig.jobs.end_job(&last, exited(0)).unwrap();
    assert_eq!(
        counted(&recorder, "js_jobs_ended_total"),
        [r#"js_jobs_ended_total{state="succeeded",reason="exit"} 2"#]
    );
}
