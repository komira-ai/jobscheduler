//! What a heartbeat counts of a job's start (`js_job_start_seconds`, [`super::start`]): the
//! time from the commit of the job's placement to the commit of the heartbeat that first
//! listed it running, under the operating system its host reported. A real server over a fake
//! agent on one manual clock; the registry, the server and the store read it, so no figure
//! here is a real time. The test moves the clock, and so does each commit of the fake store,
//! by its own small cost: a start counts the steps the test made plus those of the commits
//! in between, so a test reads the figure it expects off the job's own stamps.

use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::Outcome;
use js_jobs::{JobId, JobState};
use serde_json::json;

use super::start::{JOB_START, os_slot};
use super::*;
use crate::agent_api::job_rig::{FakeAgent, Rig, clocked_rig};
use crate::job_expiry::JobLimits;

const SECOND: Duration = Duration::from_secs(1);

/// What one `os` series counted: each bucket's `le` with how many fell at or below it, the
/// count, and the sum in microseconds.
type Series = (Vec<(&'static str, u64)>, u64, u64);

/// A server, not placing, with `host-a` registered reporting the `os` capability `os` (none
/// when `None`), its agent, and the recorder the server counts its events on.
fn host(name: &str, os: Option<&str>) -> (Rig, FakeAgent, Arc<Recorder>) {
    let mut rig = clocked_rig(&format!("metrics_start_{name}"), false, JobLimits::DEFAULT);
    let mut capabilities = json!({ "per-job": "true", "arch": "x86_64" });
    if let Some(os) = os {
        capabilities["os"] = json!(os);
    }
    rig.register_with("host-a", capabilities);
    let recorder = Arc::new(Recorder::default());
    let meter = Meter::new(recorder.clone(), Arc::new(NoMetrics));
    rig.agents.set_meter(meter);
    (rig, FakeAgent::new("host-a"), recorder)
}

/// What `recorder` counted under the `os` of a host that reported `os`.
fn counted(recorder: &Recorder, os: Option<Os>) -> Series {
    recorder.job_start[os_slot(os)].read()
}

/// The series of one start that took `took`, which falls in the bucket `le` (`+Inf` for none).
fn one(took: Duration, le: &str) -> Series {
    let mut seen = 0;
    let below = JOB_START.iter().map(|bound| {
        seen |= u64::from(bound.le == le);
        (bound.le, seen)
    });
    let micros = u64::try_from(took.as_micros()).unwrap();
    (below.collect(), 1, micros)
}

/// The time from the placement of the job `id` to its start, as the store stamped them: what a
/// start of it counts. It is never less than `least`, the time the test moved the clock
/// between the two, and is less than a second more (the commits' own costs).
fn stamped(rig: &Rig, id: &JobId, least: Duration) -> Duration {
    let job = rig.job(id);
    let took = job.started_at.unwrap().since(job.placed_at.unwrap());
    assert!((least..least + SECOND).contains(&took), "{took:?}");
    took
}

/// The series that counted nothing.
fn none() -> Series {
    let below = JOB_START.iter().map(|bound| (bound.le, 0)).collect();
    (below, 0, 0)
}

/// Asserts that a job placed at t and first listed running by the heartbeat at t+3 s is one
/// start of 3 s, in the bucket `le="5"` and in none below it, under `linux`; that the beats
/// that list it running again count nothing more; and that no other `os` counts it. It catches
/// a start not counted, counted from the wrong instant, counted at every beat that lists the
/// job running, or counted under another `os`.
#[tokio::test]
async fn a_job_listed_running_three_seconds_after_its_placement_is_one_start_of_three_seconds() {
    let (rig, mut agent, recorder) = host("three_seconds", Some("linux"));
    let id = rig.place("job-a", "host-a");
    agent.take(&rig.beat(&agent).await.unwrap());
    assert_eq!(counted(&recorder, Some(Os::Linux)), none());
    rig.advance(3 * SECOND);
    agent.run("job-a");
    rig.beat(&agent).await.unwrap();
    assert_eq!(rig.job(&id).state, JobState::Running);
    let three = one(stamped(&rig, &id, 3 * SECOND), "5");
    assert_eq!(counted(&recorder, Some(Os::Linux)), three);
    for _ in 0..2 {
        rig.advance(SECOND);
        rig.beat(&agent).await.unwrap();
    }
    assert_eq!(counted(&recorder, Some(Os::Linux)), three);
    assert_eq!(counted(&recorder, Some(Os::Macos)), none());
    assert_eq!(counted(&recorder, None), none());
}

/// Asserts that a job listed starting by a beat at t+1 s and running by one at t+3 s is one
/// start of 3 s, counted from its placement and not from the beat that listed it starting, and
/// that the beat that listed it starting counted nothing. It catches a start counted when the
/// job is listed starting, or from that listing.
#[tokio::test]
async fn a_start_is_counted_from_the_placement_and_not_from_the_listing_that_said_starting() {
    let (rig, mut agent, recorder) = host("from_placement", Some("linux"));
    let id = rig.place("job-a", "host-a");
    agent.take(&rig.beat(&agent).await.unwrap());
    rig.advance(SECOND);
    rig.beat(&agent).await.unwrap();
    assert_eq!(rig.job(&id).state, JobState::Starting);
    assert_eq!(counted(&recorder, Some(Os::Linux)), none());
    rig.advance(2 * SECOND);
    agent.run("job-a");
    rig.beat(&agent).await.unwrap();
    let took = stamped(&rig, &id, 3 * SECOND);
    assert_eq!(counted(&recorder, Some(Os::Linux)), one(took, "5"));
}

/// Asserts that a start is counted under the operating system its host reported: `macos` for
/// a host that reported `macos`, and `unknown` for one that reported another word (`windows`,
/// `Linux` in another case) or none; and in that `os` alone. A start of 200 ms falls in
/// `le="0.25"`. It catches a label taken from the wrong place, and a word the server does not
/// know made a label value of its own.
#[tokio::test]
async fn a_start_is_counted_under_the_operating_system_its_host_reported() {
    let cases = [
        ("macos", Some("macos"), Some(Os::Macos)),
        ("windows", Some("windows"), None),
        ("cased", Some("Linux"), None),
        ("unreported", None, None),
    ];
    for (name, reported, os) in cases {
        let (rig, mut agent, recorder) = host(name, reported);
        let id = rig.place("job-a", "host-a");
        agent.take(&rig.beat(&agent).await.unwrap());
        rig.advance(Duration::from_millis(200));
        agent.run("job-a");
        rig.beat(&agent).await.unwrap();
        let took = stamped(&rig, &id, Duration::from_millis(200));
        assert!(took <= Duration::from_millis(250), "{took:?}");
        let fifth = one(took, "0.25");
        for each in [Some(Os::Linux), Some(Os::Macos), None] {
            let want = if each == os { fifth.clone() } else { none() };
            assert_eq!(counted(&recorder, each), want, "{name}: {each:?}");
        }
    }
}

/// Asserts that a job that ran and ended between two heartbeats, so that the first listing of
/// it is its result, counts no start: no beat listed it running, and the time to its result
/// holds its run. It catches a start counted at the commit of a result.
#[tokio::test]
async fn a_job_first_listed_with_its_result_counts_no_start() {
    let (rig, mut agent, recorder) = host("ended_between", Some("linux"));
    let id = rig.place("job-a", "host-a");
    agent.take(&rig.beat(&agent).await.unwrap());
    rig.advance(2 * SECOND);
    agent.run("job-a");
    agent.end("job-a", Outcome::Succeeded, Some(0));
    rig.beat(&agent).await.unwrap();
    assert_eq!(rig.job(&id).state, JobState::Succeeded);
    assert_eq!(counted(&recorder, Some(Os::Linux)), none());
}

/// Asserts that a listing whose move to running failed to commit counts no start, and that the
/// beat after it, which commits the move, counts the one start, from the placement to that
/// commit: placed at t, the failed beat at t+3 s, the beat that commits at t+4 s. It catches a
/// start counted before its commit landed, and a start counted twice.
#[tokio::test]
async fn a_start_is_counted_once_its_commit_lands() {
    let (rig, mut agent, recorder) = host("failed_commit", Some("linux"));
    let id = rig.place("job-a", "host-a");
    agent.take(&rig.beat(&agent).await.unwrap());
    rig.advance(3 * SECOND);
    agent.run("job-a");
    // The beat's row write and the listing's move to starting go through; its move to running
    // fails.
    rig.store.fail_after(2);
    assert!(rig.beat(&agent).await.is_err());
    assert_eq!(rig.job(&id).state, JobState::Starting);
    assert_eq!(counted(&recorder, Some(Os::Linux)), none());
    rig.advance(SECOND);
    rig.beat(&agent).await.unwrap();
    assert_eq!(rig.job(&id).state, JobState::Running);
    let took = stamped(&rig, &id, 4 * SECOND);
    assert_eq!(counted(&recorder, Some(Os::Linux)), one(took, "5"));
}
