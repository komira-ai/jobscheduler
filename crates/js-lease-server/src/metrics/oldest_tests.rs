//! The longest wait of the oldest queued job between two scrapes: what each pass over the
//! queued jobs found before it placed, kept by the recorder at its largest and set back by each
//! scrape, of every pass and of the passes that found an open host with room on the CPU for that
//! job (its CPU curve fits the host's sum, or the host's booked CPU leaves it). The registry, the server and the store read one manual clock, so nothing here sleeps.

use std::time::Duration;

use js_jobs::{JobId, JobState, Needs, NewJob};
use js_types::Resources;

use super::render::render;
use super::scrape::snapshot;
use super::tests::shared_over;
use super::*;
use crate::agent_api::job_rig::{FakeAgent, Rig, clocked_rig, spec};
use crate::job_expiry::JobLimits;

/// A recorder the agent side of `rig` counts its events on.
fn metered(rig: &Rig) -> Arc<Recorder> {
    let recorder = Arc::new(Recorder::default());
    rig.agents
        .set_meter(Meter::new(recorder.clone(), Arc::new(NoMetrics)));
    recorder
}

/// Records the queued job `id` asking for `cpu_millis` and 1 GiB.
fn queue(rig: &Rig, id: &str, cpu_millis: u64) -> JobId {
    let id = JobId::parse(id).unwrap();
    let mut spec = spec();
    spec.needs = Needs::Shape(Resources::new(cpu_millis, 1 << 30, 0, None).unwrap());
    let new = NewJob {
        id: Some(id.clone()),
        spec,
        priority: 0,
        client: None,
    };
    rig.jobs.insert_queued(new).unwrap();
    id
}

/// The values of a scrape of `rig` read with `recorder`: the oldest queued job's wait, the
/// longest since the last scrape, and the longest while an open host had CPU free for it.
async fn scrape(rig: &Rig, recorder: &Recorder) -> [String; 3] {
    let seen = snapshot(&shared_over(rig)).await.unwrap();
    let text = render(&seen, recorder);
    let value = |name: &str| {
        let line = text
            .lines()
            .find(|line| line.split(' ').next() == Some(name));
        let line = line.unwrap_or_else(|| panic!("no {name} in:\n{text}"));
        line[name.len() + 1..].to_owned()
    };
    [
        value("js_queue_oldest_age_seconds"),
        value("js_queue_oldest_age_seconds_max"),
        value("js_queue_oldest_age_seconds_while_free_cpu"),
    ]
}

/// Asserts that a job that waited 700 s and was placed before the scrape leaves the plain
/// gauge at 0 and the two longest-wait gauges at the wait the placing pass found, which is at
/// least the 700 s on the manual clock and no more than the wait from its submit to its
/// placement; that the host had CPU free for it, so the wait counts as one with room; and that
/// the next scrape, with no pass and no job queued since, reads both back at 0. Catches a
/// spike between two scrapes that only the scrape's own reading would show (it shows none), a
/// wait with room left out, and gauges that keep a spike past the scrape that read it.
#[tokio::test]
async fn a_wait_placed_between_two_scrapes_shows_in_the_longest_wait_once() {
    let mut rig = clocked_rig("metrics_oldest_placed", true, JobLimits::default());
    rig.register("host-a", true);
    let recorder = metered(&rig);
    let id = queue(&rig, "waits-long", 1500);
    rig.advance(Duration::from_secs(700));
    // The host is heard again first: it has been silent past its grace; its beat places the job.
    let mut agent = FakeAgent::new("host-a");
    agent.take(&rig.beat(&agent).await.unwrap());
    let job = rig.job(&id);
    assert_eq!(job.state, JobState::Placed);
    let [now, longest, with_room] = scrape(&rig, &recorder).await;
    assert_eq!(now, "0");
    assert_eq!(longest, with_room);
    let longest: f64 = longest.parse().unwrap();
    let placed = job.placed_at.unwrap().since(job.submitted_at).as_secs_f64();
    assert!((700.0..=placed).contains(&longest), "{longest} {placed}");
    let again = scrape(&rig, &recorder).await;
    assert_eq!(again, ["0", "0", "0"].map(str::to_owned));
}

/// Asserts that a job no host has CPU for (9 cores asked of a host of 8) is told with no room:
/// the longest wait follows it and the wait with room stays 0; and that a scrape after no pass
/// reads the longest wait as its own reading of the queue, which is longer than what the last
/// pass found. Catches a wait counted as one with room on a full pool, and a longest wait that
/// reads below the plain gauge.
#[tokio::test]
async fn a_job_no_host_has_cpu_for_waits_without_room_and_the_scrapes_own_reading_counts() {
    let mut rig = clocked_rig("metrics_oldest_full", true, JobLimits::default());
    rig.register("host-a", true);
    let recorder = metered(&rig);
    let id = queue(&rig, "too-big", 9000);
    rig.advance(Duration::from_secs(300));
    let mut agent = FakeAgent::new("host-a");
    agent.take(&rig.beat(&agent).await.unwrap());
    rig.agents.place_jobs();
    assert_eq!(rig.job(&id).state, JobState::Queued);
    let [now, longest, with_room] = scrape(&rig, &recorder).await;
    assert_eq!((longest.as_str(), with_room.as_str()), (now.as_str(), "0"));
    assert!(now.parse::<f64>().unwrap() >= 300.0, "{now}");
    rig.advance(Duration::from_secs(50));
    let [now, longest, with_room] = scrape(&rig, &recorder).await;
    assert_eq!((longest.as_str(), with_room.as_str()), (now.as_str(), "0"));
    assert!(now.parse::<f64>().unwrap() >= 350.0, "{now}");
}

/// Asserts what the recorder keeps of the oldest queued job between two takes: the longest of
/// the waits told, a shorter one later never lowering it, of every pass and, apart, of the
/// passes that found room; a take reads both and sets them back to zero. Catches a gauge that
/// keeps the last wait in place of the longest, one with no room counted as one with room, and
/// a take that does not set back.
#[test]
fn the_recorder_keeps_the_longest_wait_until_a_take_sets_it_back() {
    let recorder = Recorder::default();
    let told = |secs, cpu_room| OldestQueued {
        waited: Duration::from_secs(secs),
        cpu_room,
    };
    assert_eq!(recorder.take_oldest_queued(), [Duration::ZERO; 2]);
    recorder.oldest_queued(told(40, true));
    recorder.oldest_queued(told(90, false));
    recorder.oldest_queued(told(60, true));
    recorder.oldest_queued(told(10, false));
    let secs = Duration::from_secs;
    assert_eq!(recorder.take_oldest_queued(), [secs(90), secs(60)]);
    assert_eq!(recorder.take_oldest_queued(), [Duration::ZERO; 2]);
    let sink = PassSink::new(&recorder);
    js_sched_placer::engine::jobs::PassMetrics::oldest_queued(&sink, told(5, true));
    assert_eq!(recorder.take_oldest_queued(), [secs(5), secs(5)]);
}
