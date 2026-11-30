//! The text a scrape answers, over a server whose state the test sets: jobs in every state,
//! hosts with job allocations and a whole-host mark, and events fed to the recorder.
//! The registry, the server and the store read one manual clock, and every duration the
//! recorder is told is given by the test, so nothing here sleeps or reads the wall clock.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, to_bytes};
use axum::extract::ConnectInfo;
use axum::http::{Request as HttpRequest, StatusCode};
use js_elastic::{Acquired, Reason, Refusal, RefusalCode};
use js_jobs::{Booked, JobEnd, JobId, JobState, NewJob, Output, StartFailure};
use js_sched_placer::curves::{CurveView, HostMemoryShadow, MemoryShadowView};
use js_testkit::dir::TestDir;
use js_types::HostId;
use tower::ServiceExt;

use super::render::{label, render};
use super::scrape::{TEXT_FORMAT, snapshot};
use super::*;
use crate::agent_api::job_rig::{BOOKED, Rig, clocked_rig, placed, spec};
use crate::api::Shared;
use crate::config::parse_token;
use crate::job_expiry::JobLimits;

/// The client token of the fixture's server.
const TOKEN: [u8; 40] = [b'q'; 40];

/// A server over the job rig `rig`'s agent side.
pub(super) fn shared_over(rig: &Rig) -> Arc<Shared> {
    let token = parse_token(&TOKEN).unwrap();
    Arc::new(Shared::new(token, Arc::clone(&rig.agents)))
}

/// What the fixture is made of, by the ids a leak would show.
struct Fixture {
    rig: Rig,
    shared: Arc<Shared>,
    recorder: Arc<Recorder>,
    /// Every job id.
    ids: Vec<String>,
    /// The procfs of the server's process ([`super::process_tests::procfs`]).
    procfs: TestDir,
}

fn job_id(text: &str) -> JobId {
    JobId::parse(text).unwrap()
}

fn queue(rig: &Rig, id: &str) -> JobId {
    let new = NewJob {
        id: Some(job_id(id)),
        spec: spec(),
        priority: 0,
        client: None,
    };
    rig.jobs.insert_queued(new).unwrap();
    job_id(id)
}

fn exited(code: i32) -> JobEnd {
    JobEnd::Exited {
        exit_code: code,
        output: Output::default(),
    }
}

/// The server of the golden: four hosts of 8 cores and 16 GiB; one job in each state, the six
/// that hold an allocation (live or releasing) booking 1.5 cores and 1 GiB each on `host-a`, so it is booked
/// past its shape; a placed job booking the whole of `host-c`; two queued jobs, the older
/// submitted 90 s before the scrape and 64 ms more of the store's own clock (2 ms for each of
/// the 32 commits after it), the younger 5 s before it; `host-d` draining; and the recorder told of two placements, a start failure of
/// each code, two losses, a failed write, two job passes, a submit's validation of 50 us and
/// its insert's transaction of 2 ms, three launches of the pool `gpu`,
/// one of them refused for capacity, and callback tries answered once delivered, twice
/// abandoned, three times failed and four times refused by the address rule, three requests of
/// two routes (two heartbeats of 3 ms and 40 ms that sent 31 and 27 statements with 4 and 3
/// hand-offs, and one `GetJob` of 2 ms that sent 1 with 1) and three placement passes (an
/// `always` of 20 ms and two `if-changed` of 1 ms and 3 ms).
async fn fixture(name: &str) -> Fixture {
    let rig = clocked_rig(name, true, JobLimits::default());
    let mut rig = rig;
    for host in ["host-a", "host-b", "host-c", "host-d"] {
        rig.register(host, true);
    }
    let shared = shared_over(&rig);
    let jobs = &rig.jobs;
    let queued = queue(&rig, "alpha-queued");
    let placed_job = placed(jobs, "bravo-placed", "host-a", spec(), BOOKED).0.id;
    let starting = placed(jobs, "charlie-starting", "host-a", spec(), BOOKED)
        .0
        .id;
    jobs.transition(&starting, JobState::Placed, JobState::Starting)
        .unwrap();
    let mut ran = Vec::new();
    for id in ["delta-running", "echo-ok", "foxtrot-bad", "golf-gone"] {
        let id = placed(jobs, id, "host-a", spec(), BOOKED).0.id;
        jobs.transition(&id, JobState::Placed, JobState::Starting)
            .unwrap();
        jobs.transition(&id, JobState::Starting, JobState::Running)
            .unwrap();
        ran.push(id);
    }
    jobs.end_job(&ran[1], exited(0)).unwrap();
    jobs.end_job(&ran[2], exited(1)).unwrap();
    jobs.end_job(&ran[3], JobEnd::Lost).unwrap();
    let cancelled = queue(&rig, "hotel-cancelled");
    jobs.request_cancel(&cancelled).unwrap();
    rig.advance(Duration::from_secs(85));
    let young = queue(&rig, "kilo-young");
    rig.advance(Duration::from_secs(5));
    let refused = queue(&rig, "india-refused");
    let failure = JobEnd::FailedToStart(StartFailure::NoCapacity);
    jobs.end_job(&refused, failure).unwrap();
    let whole = placed(jobs, "juliet-whole", "host-c", spec(), Booked::WholeHost)
        .0
        .id;
    rig.agents
        .registry
        .drain(&HostId::new("host-d").unwrap())
        .unwrap();
    let recorder = Arc::new(Recorder::default());
    recorder.job_placed(Duration::from_secs(1));
    recorder.job_placed(Duration::from_secs(45));
    recorder.job_started(Some(Os::Linux), Duration::from_millis(80));
    recorder.job_started(Some(Os::Linux), Duration::from_secs(3));
    recorder.job_started(Some(Os::Macos), Duration::from_secs(90));
    for failure in [
        StartFailure::NoCapacity,
        StartFailure::StartTimeout,
        StartFailure::ExclusiveNotReady,
        StartFailure::AgentRefused,
        StartFailure::InputUnavailable,
    ] {
        recorder.start_failed(failure);
    }
    recorder.job_lost();
    recorder.job_lost();
    (0..3).for_each(|_| recorder.job_retried(RetryOutcome::StartFailed));
    recorder.job_retried(RetryOutcome::HostLost);
    (0..2).for_each(|_| recorder.job_retried(RetryOutcome::Memory));
    (0..2).for_each(|_| recorder.job_retried(RetryOutcome::HostMemory));
    (0..2).for_each(|_| recorder.attempts_exhausted());
    recorder.store_write_failed();
    recorder.job_pass_took(Duration::from_millis(3));
    recorder.job_pass_took(Duration::from_millis(30));
    let sources = [
        TablesFrom::Store,
        TablesFrom::Kept,
        TablesFrom::Submitted,
        TablesFrom::Changed,
    ];
    for (from, times) in sources.into_iter().zip(1..) {
        (0..times).for_each(|_| recorder.job_tables(from));
    }
    recorder.submit_phase(SubmitPhase::Validation, Duration::from_micros(50));
    recorder.submit_phase(SubmitPhase::InsertTransaction, Duration::from_millis(2));
    let (host_a, host_b) = (
        HostId::new("host-a").unwrap(),
        HostId::new("host-b").unwrap(),
    );
    for (host, reason, times) in [
        (&host_a, "cpu", 3),
        (&host_a, "predicted-memory", 1),
        (&host_b, "booked-memory", 2),
    ] {
        (0..times).for_each(|_| recorder.placement_refused(host, reason));
    }
    (0..2).for_each(|_| recorder.start_refused(&host_a, "no-capacity"));
    recorder.start_refused(&host_b, "input-not-allowed");
    recorder.agent_body_too_large(AgentRoute::Hello);
    (0..2).for_each(|_| recorder.agent_body_too_large(AgentRoute::Heartbeat));
    recorder.unknown_jobs_found(&host_a, 3);
    recorder.unknown_jobs_found(&host_a, 2);
    (0..2).for_each(|_| recorder.unknown_listing_guarded(&host_b));
    let answers = [
        CallbackAnswer::Delivered,
        CallbackAnswer::Abandoned,
        CallbackAnswer::Failed(FailureClass::Failed),
        CallbackAnswer::Failed(FailureClass::RefusedAddress),
    ];
    for (answer, times) in answers.iter().zip(1..) {
        (0..times).for_each(|_| recorder.callback_answered(answer));
    }
    let capacity = Acquired::Refused(Refusal {
        code: RefusalCode::Capacity,
        reason: Reason::Api("no capacity in the zone".to_owned()),
    });
    recorder.acquire_answered("gpu", &capacity);
    recorder.acquire_answered("gpu", &Acquired::Unknown);
    recorder.acquire_answered("gpu", &Acquired::Unknown);
    let bill = |statements, hand_offs| Bill {
        statements,
        hand_offs,
    };
    let beat = "/v1/agent/heartbeat";
    recorder.request_served(beat, Duration::from_millis(3), bill(31, 4));
    recorder.request_served("GetJob", Duration::from_millis(2), bill(1, 1));
    recorder.request_served(beat, Duration::from_millis(40), bill(27, 3));
    let jobs = |examined, placed| PassJobs { examined, placed };
    let always = PlacementPass::Always;
    recorder.placement_pass_took(always, Duration::from_millis(20), jobs(5, 2));
    let if_changed = PlacementPass::IfChanged;
    recorder.placement_pass_took(if_changed, Duration::from_millis(1), jobs(0, 0));
    recorder.placement_pass_took(if_changed, Duration::from_millis(3), jobs(3, 1));
    let mut ids = Vec::new();
    let named = [
        queued, placed_job, starting, cancelled, refused, whole, young,
    ];
    ids.extend(named.iter().chain(&ran).map(ToString::to_string));
    Fixture {
        rig,
        shared,
        recorder,
        ids,
        procfs: super::process_tests::procfs(name),
    }
}

/// The text of a scrape of `fixture`.
async fn scraped(fixture: &Fixture) -> String {
    let mut seen = snapshot(&fixture.shared).await.unwrap();
    // The placer's own figures are asserted in `telemetry_tests`; here they are fixed, so the
    // text of the placement families is known whatever the rig's scheduler has heard.
    assert!(seen.telemetry.is_some());
    seen.telemetry = Some(super::telemetry_tests::known());
    let mut text = render(&seen, &fixture.recorder);
    super::process::write(&mut text, &Process::start(&fixture.procfs).read());
    text
}

/// The text a scrape of `fixture` renders with every figure as read, the placer's included,
/// followed by the figures of the process of its procfs: what the route serves before the
/// server's own work.
async fn scraped_as_served(fixture: &Fixture) -> String {
    let seen = snapshot(&fixture.shared).await.unwrap();
    let mut text = render(&seen, &fixture.recorder);
    super::process::write(&mut text, &Process::start(&fixture.procfs).read());
    text
}

/// Asserts the whole text of a scrape of a known state: the jobs that have not ended by state
/// (the ended ones, succeeded, failed, lost, cancelled and failed to start, are not read), the
/// older queued job's wait (not the
/// younger's, which is listed after it), each host's
/// CPU and memory booked and free (`host-a` with its six allocations, booked past its shape for
/// CPU, so none free; `host-c` booked whole by a job; `host-b` and `host-d` free), `host-d`'s `draining`
/// mark, and
/// every event the recorder was told, histograms cumulative, and the placement families of a
/// fixed telemetry (the hosts told no load, so no pressure, no OOM and no swap series; the four
/// hosts are silent past the grace by the scrape, so none is kept empty and none shows an agent
/// version), and the four process families of the fixture's procfs. It catches a family that is
/// missing, renamed or out of order, a count read from the wrong place, a booking left out,
/// and a free figure that is not the shape less what is booked.
#[tokio::test]
async fn the_text_of_a_known_state_is_the_golden() {
    let fixture = fixture("golden").await;
    let text = scraped(&fixture).await;
    assert_eq!(text, include_str!("golden.prom"), "the scrape now:\n{text}");
}

/// Asserts that a job that ended is counted under no state and leaves the oldest queued wait as
/// it was: a scrape writes no ended state, and an ended job handed to the count writes nothing.
/// It catches a count that puts an ended job in a slot of a state that has not ended.
#[test]
fn an_ended_job_is_counted_under_no_state() {
    let mut seen = super::render::JobsSeen::default();
    seen.count(JobState::Succeeded, Duration::from_secs(9));
    let failed = JobState::FailedToStart(StartFailure::NoCapacity);
    seen.count(failed, Duration::from_secs(9));
    assert_eq!(seen, super::render::JobsSeen::default());
}

/// Asserts that the text names none of the fixture's job ids, the client token or the agents'
/// join token: a scrape shows states, codes, hosts, pools and marks only.
#[tokio::test]
async fn the_text_holds_no_job_id_or_token() {
    let fixture = fixture("no_secrets").await;
    let text = scraped(&fixture).await;
    let tokens = [String::from_utf8(TOKEN.to_vec()).unwrap(), "j".repeat(40)];
    for secret in fixture.ids.iter().chain(&tokens) {
        assert!(!text.contains(secret.as_str()), "{secret} is in:\n{text}");
    }
}

/// Asserts that the scrape counts the completion callbacks pending in the store: none for the
/// fixture, whose jobs ask for none, one for a job that asks for one and ended, and none
/// again for a job that asks for one and has not ended (armed, not pending). Catches a gauge
/// read from somewhere else than the store, and one that counts armed callbacks.
#[tokio::test]
async fn the_scrape_counts_the_pending_callbacks() {
    let fixture = fixture("pending").await;
    assert!(
        scraped(&fixture)
            .await
            .contains("\njs_callback_pending 0\n")
    );
    let jobs = &fixture.rig.jobs;
    let callback = js_jobs::JobCallback {
        url: "https://hooks.example/x".to_owned(),
        key: js_jobs::CallbackKey::Key(js_types::SigningKey::new(vec![5; 32]).unwrap()),
        deadline_seconds: None,
    };
    for (id, ended) in [("pending-ended", true), ("pending-armed", false)] {
        let new = NewJob {
            id: Some(JobId::parse(id).unwrap()),
            spec: js_jobs::JobSpec {
                callback: Some(callback.clone()),
                ..spec()
            },
            priority: 0,
            client: None,
        };
        let id = jobs.insert_queued(new).unwrap().record.id;
        if ended {
            jobs.request_cancel(&id).unwrap();
        }
    }
    let text = scraped(&fixture).await;
    assert!(text.contains("\njs_callback_pending 1\n"), "{text}");
}

/// Asserts that a server without the job tables writes no job family, whatever its hosts,
/// and still writes the event families, at zero. It catches a scrape that fails, or writes
/// zero jobs, when the job service is off.
#[tokio::test]
async fn without_the_job_tables_no_job_family_is_written() {
    let seen = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let text = render(&seen, &Recorder::default());
    assert!(!text.contains("js_jobs{"), "{text}");
    assert!(!text.contains("js_queue_oldest_age_seconds"), "{text}");
    assert!(!text.contains("js_callback_pending"), "{text}");
    assert!(text.contains("\njs_job_placements_total 0\n"), "{text}");
    assert!(text.contains("\njs_jobs_lost_total 0\n"), "{text}");
}

/// Asserts what a scrape reads of a server whose agent side holds no job tables (the job
/// service off): its hosts, booked and free, and no job part. It catches a scrape that fails,
/// or reads zero jobs, when the job service is off.
#[tokio::test]
async fn a_scrape_without_the_job_tables_reads_the_hosts_alone() {
    let mut rig = crate::agent_api::job_rig::rig("metrics_no_tables", false);
    rig.register("host-a", true);
    let shared = shared_over(&rig);
    let seen = snapshot(&shared).await.unwrap();
    let free = |total| super::render::Split::of(total, 0);
    let host = super::render::HostSeen {
        host: HostId::new("host-a").unwrap(),
        cpu: free(8000),
        memory: free(17_179_869_184),
        mark: None,
        live: true,
        cpu_pressure_some_usec: None,
        actions_oom_events: None,
        host_swap_used_bytes: None,
        agent_version: Some("0.1.0".to_owned()),
        agent_start_secs: None,
        agent_rss_bytes: None,
    };
    let expected = super::render::Snapshot {
        jobs: None,
        hosts: vec![host],
        curves: None,
        telemetry: None,
        memory: None,
    };
    assert_eq!(seen, expected);
}

/// Asserts the bucket a duration falls in: one on a bound falls in that bound's bucket, one
/// just over it in the next, one over the last bound only in `+Inf`; the buckets are
/// cumulative and the sum is exact. It catches an exclusive bound and a bucket that is not
/// cumulative.
#[test]
fn a_duration_on_a_bound_falls_in_its_bucket_and_one_past_the_last_only_in_inf() {
    let histogram = Histogram::new(QUEUE_WAIT);
    histogram.observe(Duration::from_secs(1));
    histogram.observe(Duration::from_millis(1_001));
    histogram.observe(Duration::from_secs(86_401));
    let (below, count, sum) = histogram.read();
    assert_eq!(&below[..3], &[("1", 1), ("5", 2), ("30", 2)]);
    assert_eq!(below.last(), Some(&("86400", 2)));
    assert_eq!((count, sum), (3, 86_403_001_000));
}

/// Asserts that only a refusal for capacity or quota counts as a failover, and that every
/// answer counts as a launch asked, each pool on its own. It catches a failover counted for a
/// refusal of the request itself (`shape`, `denied`) or for an answer that is not a refusal.
#[test]
fn only_a_capacity_or_quota_refusal_fails_over() {
    let recorder = Recorder::default();
    let refused = |code| {
        Acquired::Refused(Refusal {
            code,
            reason: Reason::Api("refused".to_owned()),
        })
    };
    let answers = [
        refused(RefusalCode::Capacity),
        refused(RefusalCode::Quota),
        refused(RefusalCode::Shape),
        refused(RefusalCode::Denied),
        Acquired::Unknown,
        Acquired::Deferred {
            wait: Duration::from_secs(5),
        },
    ];
    for answer in &answers {
        recorder.acquire_answered("gpu", answer);
    }
    recorder.acquire_answered("cpu", &refused(RefusalCode::Quota));
    let gpu = Acquires {
        asked: 6,
        failed_over: 2,
    };
    let cpu = Acquires {
        asked: 1,
        failed_over: 1,
    };
    let expected = BTreeMap::from([("cpu".to_owned(), cpu), ("gpu".to_owned(), gpu)]);
    assert_eq!(recorder.acquires(), expected);
}

/// Asserts that the placer's pass tells the recorder each refusal through the pass sink, and
/// that the recorder keeps them by host and reason: two for `cpu` on one host, one for
/// `cold-cap` on it and one for `cpu` on another. It catches a pass sink that does not
/// forward, and counts kept under the wrong host or reason.
#[test]
fn the_pass_sink_counts_each_refusal_by_host_and_reason() {
    use js_sched_placer::engine::jobs::PassMetrics;
    let recorder = Recorder::default();
    let sink = PassSink::new(&recorder);
    let (a, b) = (HostId::new("a").unwrap(), HostId::new("b").unwrap());
    sink.refused(&a, "cpu");
    sink.refused(&a, "cpu");
    sink.refused(&a, "cold-cap");
    sink.refused(&b, "cpu");
    let expected = BTreeMap::from([
        (("a".to_owned(), "cold-cap"), 1),
        (("a".to_owned(), "cpu"), 2),
        (("b".to_owned(), "cpu"), 1),
    ]);
    assert_eq!(recorder.refusals(), expected);
}

/// Asserts that a refusal is one line of the counter, labelled with its host and reason.
#[test]
fn a_refusal_is_written_with_its_host_and_reason_labels() {
    let recorder = Recorder::default();
    recorder.placement_refused(&HostId::new("h").unwrap(), "cpu");
    let seen = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let text = render(&seen, &recorder);
    let line = "\njs_placement_refusals_total{host=\"h\",reason=\"cpu\"} 1\n";
    assert!(text.contains(line), "{line} is not in:\n{text}");
}

/// Asserts the three curve families of a scrape that read a view: `js_curve_classes` has its
/// `curve` line then its `flat` line, each with its own count (3 and 5, so a swap shows);
/// `js_curve_class_checks` has a line for each check and one for all four, in label order, each
/// with its own count; and `js_host_cpu_booked_peak_millicores` has a line for each host in the
/// view in host order, with a host id written escaped; all under their HELP and TYPE as gauges.
/// Catches counts that are swapped, a check or a host left out or given another's count, and a
/// label left unescaped.
#[test]
fn a_curve_view_is_written_as_its_classes_and_each_hosts_peak() {
    let view = CurveView {
        curve_classes: 3,
        flat_classes: 5,
        checks: js_sched_placer::curves::ClassChecks {
            scored: 7,
            shaped: 2,
            calibrated: 6,
            usable: 4,
            all: 1,
        },
        memory_curve_classes: 7,
        memory_flat_classes: 11,
        host_peaks: BTreeMap::from([
            (HostId::new("host-b").unwrap(), 0),
            (HostId::new("host-a").unwrap(), 12_250),
        ]),
    };
    let seen = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: Some(view),
        telemetry: None,
        memory: None,
    };
    let text = render(&seen, &Recorder::default());
    let classes = "# TYPE js_curve_classes gauge\n\
        js_curve_classes{state=\"curve\"} 3\n\
        js_curve_classes{state=\"flat\"} 5\n";
    assert!(text.contains(classes), "{text}");
    let checks = "# TYPE js_curve_class_checks gauge\n\
        js_curve_class_checks{check=\"all\"} 1\n\
        js_curve_class_checks{check=\"calibrated\"} 6\n\
        js_curve_class_checks{check=\"scored\"} 7\n\
        js_curve_class_checks{check=\"shaped\"} 2\n\
        js_curve_class_checks{check=\"usable\"} 4\n";
    assert!(text.contains(checks), "{text}");
    let memory = "# TYPE js_memory_curve_classes gauge\n\
        js_memory_curve_classes{state=\"curve\"} 7\n\
        js_memory_curve_classes{state=\"flat\"} 11\n";
    assert!(text.contains(memory), "{text}");
    let peaks = "# TYPE js_host_cpu_booked_peak_millicores gauge\n\
        js_host_cpu_booked_peak_millicores{host=\"host-a\"} 12250\n\
        js_host_cpu_booked_peak_millicores{host=\"host-b\"} 0\n";
    assert!(text.contains(peaks), "{text}");
    assert!(
        text.ends_with(peaks),
        "the peaks are the last family:\n{text}"
    );
}

/// Asserts that a scrape with no curve view (no placer, or a placer at `off`) writes neither
/// curve family, and one with an empty view writes both families with their zero lines and no
/// host line. Catches a family written with no view, and one dropped for an empty view.
#[test]
fn the_curve_families_are_written_only_when_there_is_a_view() {
    let none = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let text = render(&none, &Recorder::default());
    assert!(!text.contains("js_curve_classes"), "{text}");
    assert!(
        !text.contains("js_host_cpu_booked_peak_millicores"),
        "{text}"
    );
    let empty = super::render::Snapshot {
        curves: Some(CurveView::default()),
        memory: None,
        ..none
    };
    let text = render(&empty, &Recorder::default());
    assert!(
        text.contains("js_curve_classes{state=\"curve\"} 0\njs_curve_classes{state=\"flat\"} 0\n")
    );
    assert!(
        text.contains("js_curve_class_checks{check=\"all\"} 0\n"),
        "{text}"
    );
    assert!(
        text.contains(
            "js_memory_curve_classes{state=\"curve\"} 0\njs_memory_curve_classes{state=\"flat\"} 0\n"
        ),
        "{text}"
    );
    assert!(
        text.contains("# TYPE js_host_cpu_booked_peak_millicores gauge\n"),
        "{text}"
    );
    assert!(
        !text.contains("js_host_cpu_booked_peak_millicores{"),
        "{text}"
    );
}

/// Asserts the memory shadow's families of a scrape that read its view: the placements by
/// verdict (2, 3 and 1, so a swap shows), the milliseconds the sooner ones would have gained,
/// and for each host in host order its projected memory, its last reading (left out for a host
/// with none), its comparisons, and those too low and by how much; the same for the remaining
/// maximum (verdicts 5, 8 and 4, 9000 ms, the host's charge, checks, low and short); and that a scrape with no view writes none of them. Catches a verdict given another's count, a
/// reading written for a host that has none, and a family written while the shadow is off.
#[test]
fn a_memory_shadow_view_is_written_as_its_verdicts_and_each_hosts_projection() {
    let seen = HostMemoryShadow {
        projected_bytes: 3 << 30,
        measured_bytes: Some(5 << 30),
        checks: 4,
        too_low: 1,
        short_bytes: 1 << 30,
        remaining_bytes: Some(2 << 30),
        remaining_checks: 6,
        remaining_too_low: 2,
        remaining_short_bytes: 1 << 20,
    };
    let view = MemoryShadowView {
        same: 2,
        sooner: 3,
        later: 1,
        sooner_ms: 45_000,
        remaining_same: 5,
        remaining_sooner: 8,
        remaining_later: 4,
        remaining_sooner_ms: 9_000,
        hosts: BTreeMap::from([
            (HostId::new("host-b").unwrap(), HostMemoryShadow::default()),
            (HostId::new("host-a").unwrap(), seen),
        ]),
    };
    let none = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let text = render(&none, &Recorder::default());
    assert!(!text.contains("js_memory_curve"), "{text}");
    assert!(!text.contains("js_host_memory_projected_bytes"), "{text}");
    assert!(!text.contains("js_memory_remaining_max"), "{text}");
    assert!(!text.contains("js_host_memory_remaining_max"), "{text}");
    let seen = super::render::Snapshot {
        memory: Some(view),
        ..none
    };
    let text = render(&seen, &Recorder::default());
    let wanted = [
        "# TYPE js_memory_curve_placements_total counter\n\
            js_memory_curve_placements_total{verdict=\"same\"} 2\n\
            js_memory_curve_placements_total{verdict=\"sooner\"} 3\n\
            js_memory_curve_placements_total{verdict=\"later\"} 1\n",
        "# TYPE js_memory_curve_sooner_milliseconds_total counter\n\
            js_memory_curve_sooner_milliseconds_total 45000\n",
        "# TYPE js_host_memory_projected_bytes gauge\n\
            js_host_memory_projected_bytes{host=\"host-a\"} 3221225472\n\
            js_host_memory_projected_bytes{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_measured_bytes gauge\n\
            js_host_memory_measured_bytes{host=\"host-a\"} 5368709120\n# HELP",
        "# TYPE js_host_memory_projection_checks_total counter\n\
            js_host_memory_projection_checks_total{host=\"host-a\"} 4\n\
            js_host_memory_projection_checks_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_projection_low_total counter\n\
            js_host_memory_projection_low_total{host=\"host-a\"} 1\n\
            js_host_memory_projection_low_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_projection_short_bytes_total counter\n\
            js_host_memory_projection_short_bytes_total{host=\"host-a\"} 1073741824\n\
            js_host_memory_projection_short_bytes_total{host=\"host-b\"} 0\n",
        "# TYPE js_memory_remaining_max_placements_total counter\n\
            js_memory_remaining_max_placements_total{verdict=\"same\"} 5\n\
            js_memory_remaining_max_placements_total{verdict=\"sooner\"} 8\n\
            js_memory_remaining_max_placements_total{verdict=\"later\"} 4\n",
        "# TYPE js_memory_remaining_max_sooner_milliseconds_total counter\n\
            js_memory_remaining_max_sooner_milliseconds_total 9000\n",
        "# TYPE js_host_memory_remaining_max_bytes gauge\n\
            js_host_memory_remaining_max_bytes{host=\"host-a\"} 2147483648\n# HELP",
        "# TYPE js_host_memory_remaining_max_checks_total counter\n\
            js_host_memory_remaining_max_checks_total{host=\"host-a\"} 6\n\
            js_host_memory_remaining_max_checks_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_remaining_max_low_total counter\n\
            js_host_memory_remaining_max_low_total{host=\"host-a\"} 2\n\
            js_host_memory_remaining_max_low_total{host=\"host-b\"} 0\n",
        "# TYPE js_host_memory_remaining_max_short_bytes_total counter\n\
            js_host_memory_remaining_max_short_bytes_total{host=\"host-a\"} 1048576\n\
            js_host_memory_remaining_max_short_bytes_total{host=\"host-b\"} 0\n",
    ];
    for part in wanted {
        assert!(text.contains(part), "{part}\n{text}");
    }
}

/// Asserts that a scrape reads the placer's memory shadow view: over a server whose placer is at
/// `shadow` the snapshot carries the view the placer gives (empty: nothing was walked), with a
/// curve view of no class and no host peak, and over
/// the fixture's placer, at `off`, none. Catches a scrape that never asks the placer for it.
#[tokio::test]
async fn a_scrape_reads_the_memory_shadow_view_of_a_placer_in_shadow() {
    use js_sched_placer::engine::Settings;
    use js_sched_placer::place::SchedPlacer;
    use js_sched_placer::sizes::Curves;
    let mut rig = crate::agent_api::job_rig::rig("metrics_memory_view", false);
    rig.register("host-a", true);
    let shared = shared_over(&rig);
    let seen = snapshot(&shared).await.unwrap();
    assert_eq!(seen.memory, None);
    let settings = Settings {
        curves: Curves::Shadow,
        ..Settings::default()
    };
    let placer = SchedPlacer::new(settings, rig.shared.clone());
    drop(shared);
    let agents = Arc::try_unwrap(rig.agents).ok().unwrap();
    let agents = Arc::new(agents.with_placer(Arc::new(placer)));
    let shared = Arc::new(Shared::new(parse_token(&TOKEN).unwrap(), agents));
    let seen = snapshot(&shared).await.unwrap();
    assert_eq!(seen.memory, Some(MemoryShadowView::default()));
    // Under shadow the curve view carries the class counts (none learned yet) and no host peak.
    assert_eq!(seen.curves, Some(CurveView::default()));
}

/// Asserts that a scrape reads the placer's curve view: over a server whose placer is at `on`
/// the snapshot carries the view the placer gives, and over a rig with no placer it carries
/// none, so such a server writes no curve family. Catches a scrape that never reads the placer
/// and one that shows a view where there is none.
#[tokio::test]
async fn a_scrape_reads_the_curve_view_of_a_placer_at_on_and_none_otherwise() {
    use js_sched_placer::engine::Settings;
    use js_sched_placer::place::SchedPlacer;
    use js_sched_placer::sizes::Curves;
    let mut rig = crate::agent_api::job_rig::rig("metrics_curve_view", false);
    rig.register("host-a", true);
    let shared = shared_over(&rig);
    let seen = snapshot(&shared).await.unwrap();
    assert_eq!(seen.curves, None);
    let settings = Settings {
        curves: Curves::On,
        ..Settings::default()
    };
    let placer = SchedPlacer::new(settings, rig.shared.clone());
    let expected = placer.curve_view();
    assert!(expected.is_some());
    drop(shared);
    let agents = Arc::try_unwrap(rig.agents).ok().unwrap();
    let agents = Arc::new(agents.with_placer(Arc::new(placer)));
    let shared = Arc::new(Shared::new(parse_token(&TOKEN).unwrap(), agents));
    let seen = snapshot(&shared).await.unwrap();
    assert_eq!(seen.curves, expected);
}

/// Asserts the curve families through the mounted route, over a server whose placer is at `on`:
/// a job of a class that ran once and ended, taught at the start (its class has a profile that
/// fails its checks), and a job placed on `host-a` that named its 1.5 cores (booked flat, so
/// charged 1500 m at every slot) make GET /metrics answer `js_curve_classes` with no class by
/// curve and one flat, and `js_host_cpu_booked_peak_millicores` of 1500 for `host-a`, beside
/// the summed bookings. Catches a route whose scrape leaves out the placer's view, and a view
/// the scrape reads before the passes that make it.
#[tokio::test]
async fn get_metrics_at_on_answers_the_curve_classes_and_each_curve_hosts_peak() {
    let mut rig = crate::agent_api::job_rig::clocked_curve_rig("metrics_curve_route");
    rig.register("host-a", true);
    let old = queue(&rig, "old-ran");
    let jobs = &rig.jobs;
    jobs.place(&old, HostId::new("host-a").unwrap(), BOOKED)
        .unwrap();
    jobs.transition(&old, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(&old, JobState::Starting, JobState::Running)
        .unwrap();
    rig.advance(Duration::from_secs(10));
    jobs.end_and_free(&old, exited(0), js_jobs::EndReason::Exited)
        .unwrap();
    let placer = rig.agents.placer.clone().unwrap();
    // The run reports no usage, so it teaches no memory sample (0), but its class's profile.
    assert_eq!(
        crate::job_sizes::begin(&placer, jobs).teach(),
        crate::job_sizes::Taught::Read { classes: 0 }
    );
    rig.place("new-live", "host-a");
    let agent = crate::agent_api::job_rig::FakeAgent::new("host-a");
    rig.beat(&agent).await.unwrap();
    let fixture = Fixture {
        shared: shared_over(&rig),
        rig,
        recorder: Arc::new(Recorder::default()),
        ids: Vec::new(),
        procfs: super::process_tests::procfs("curves_route"),
    };
    let (status, _, body) = answer(&fixture, from(Some("10.0.0.9:4000"), "/metrics")).await;
    assert_eq!(status, StatusCode::OK);
    let lines = |family: &str| -> Vec<&str> {
        body.lines()
            .filter(|line| line.starts_with(family))
            .collect()
    };
    assert_eq!(
        lines("js_curve_classes{"),
        [
            "js_curve_classes{state=\"curve\"} 0",
            "js_curve_classes{state=\"flat\"} 1"
        ]
    );
    assert_eq!(
        lines("js_host_cpu_booked_peak_millicores{"),
        ["js_host_cpu_booked_peak_millicores{host=\"host-a\"} 1500"]
    );
    assert_eq!(
        lines("js_host_cpu_booked_millicores{host=\"host-a\"}"),
        ["js_host_cpu_booked_millicores{host=\"host-a\"} 1500"]
    );
}

/// Asserts that an agent's refusal code is a label of its own only when it is 1 to 64 characters
/// of `a-z`, `0-9` and `-` (a code with a digit among them), and is counted as `other` otherwise (a capital, a space, a quote,
/// no characters, 65 characters, nothing before a colon); that a detail with text after its
/// code (a provider's reason) is counted under the code, as the code alone is; and that with
/// no refusal counted the family is only its HELP and TYPE lines. Catches a label value the
/// agent's text chooses without bound, and a provider's refusals with a reason counted as
/// `other`.
#[test]
fn a_refusal_code_outside_the_label_rule_is_counted_as_other() {
    let seen = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let recorder = Recorder::default();
    let empty = render(&seen, &recorder);
    assert!(empty.contains("# TYPE js_agent_start_refusals_total counter\n"));
    assert!(!empty.contains("js_agent_start_refusals_total{"), "{empty}");
    let host = HostId::new("h").unwrap();
    let longest = "a".repeat(64);
    let too_long = "a".repeat(65);
    for code in [
        "no-capacity",
        "tree-v2",
        "No-capacity",
        "no capacity",
        "x\"y",
        "",
        &longest,
        &too_long,
        "provider-refused: tree list not supported: missing_sidecar",
        "provider-refused",
        ": no code",
    ] {
        recorder.start_refused(&host, code);
    }
    let expected = BTreeMap::from([
        (("h".to_owned(), "no-capacity".to_owned()), 1),
        (("h".to_owned(), "tree-v2".to_owned()), 1),
        (("h".to_owned(), "provider-refused".to_owned()), 2),
        (("h".to_owned(), "other".to_owned()), 6),
        (("h".to_owned(), longest), 1),
    ]);
    assert_eq!(recorder.start_refusals(), expected);
    let text = render(&seen, &recorder);
    let line = "\njs_agent_start_refusals_total{host=\"h\",code=\"other\"} 6\n";
    assert!(text.contains(line), "{line} is not in:\n{text}");
}

/// Asserts that a pool's name is written escaped in the text, so a name with a quote or a line
/// feed cannot end its label or add a line.
#[test]
fn a_pool_name_is_written_escaped() {
    let recorder = Recorder::default();
    recorder.acquire_answered("a\"b\nc", &Acquired::Unknown);
    let seen = super::render::Snapshot {
        jobs: None,
        hosts: Vec::new(),
        curves: None,
        telemetry: None,
        memory: None,
    };
    let text = render(&seen, &recorder);
    let line = "\njs_acquires_total{pool=\"a\\\"b\\nc\"} 1\n";
    assert!(text.contains(line), "{line} is not in:\n{text}");
}

/// Asserts that a label value escapes the three characters the text format gives a meaning
/// (backslash, double quote, line feed) and keeps every other, so a pool name cannot end its
/// label or add a line.
#[test]
fn a_label_value_escapes_backslash_quote_and_line_feed() {
    assert_eq!(label("a\"b\\c\nd é-1"), "a\\\"b\\\\c\\nd é-1");
}

/// Asserts that the meter that counts nothing reads no time: a pass timed by it took zero,
/// and what the work returned is passed through.
#[test]
fn the_off_meter_times_nothing() {
    let (done, took) = Meter::off().timed(|| 7);
    assert_eq!((done, took), (7, Duration::ZERO));
}

/// A request for `path` from `peer`, as the listener hands it on.
fn from(peer: Option<&str>, path: &str) -> HttpRequest<Body> {
    let mut request = HttpRequest::get(path).body(Body::empty()).unwrap();
    if let Some(peer) = peer {
        let addr: SocketAddr = peer.parse().unwrap();
        request.extensions_mut().insert(ConnectInfo(addr));
    }
    request
}

/// The families of the server's own work a server with no Postgres store serves, up to the
/// count of its blocking tasks.
const WORK: &str = "# HELP js_blocking_tasks_total Tasks the server ran on the runtime's pool for blocking calls: its store calls, file writes and syncs, each a hand-off to a thread of that pool and back.\n# TYPE js_blocking_tasks_total counter\njs_blocking_tasks_total ";

/// The family of the queue status writes, up to its count, which follows [`WORK`]'s line.
const WRITES: &str = "# HELP js_queue_status_writes_total Queue statuses of jobs a pass did not place that the pass wrote, each a read and a transaction of its own: a job's status changed (it waits for another reason, or the detail of its wait changed). A rate near the rate of passes times the queued jobs means every pass rewrites every queued job.\n# TYPE js_queue_status_writes_total counter\njs_queue_status_writes_total ";

/// The status, the content type and the body of the metrics router's answer to `request`.
async fn answer(fixture: &Fixture, request: HttpRequest<Body>) -> (StatusCode, String, String) {
    let process = Process::start(&fixture.procfs);
    let app = router(
        Arc::clone(&fixture.shared),
        Arc::clone(&fixture.recorder),
        process,
    );
    let reply = app.oneshot(request).await.unwrap();
    let kind = reply.headers().get("content-type");
    let kind = kind
        .map(|kind| kind.to_str().unwrap().to_owned())
        .unwrap_or_default();
    let status = reply.status();
    let body = to_bytes(reply.into_body(), 1 << 20).await.unwrap();
    (status, kind, String::from_utf8(body.to_vec()).unwrap())
}

/// Asserts who the route answers: a private peer (v4 or v6) gets 200 with the text format's
/// content type and the scrape, followed by the figures of the process the router was given
/// (those of the fixture's procfs), then by the server's own work (the blocking tasks and the
/// queue status writes, and no store families, as this server has no Postgres store); a
/// public peer, a request whose peer is unknown and another path get the answer of an
/// unknown route. It catches metrics served to the internet
/// from a wildcard listener, and a route that leaves out the server's work or the process's
/// figures.
#[tokio::test]
async fn only_a_private_peer_is_answered_and_only_on_metrics() {
    let fixture = fixture("route").await;
    for peer in ["10.0.0.9:4000", "[::1]:4000"] {
        let (status, kind, body) = answer(&fixture, from(Some(peer), "/metrics")).await;
        assert_eq!(
            (status, kind.as_str()),
            (StatusCode::OK, TEXT_FORMAT),
            "{peer}"
        );
        // The count of blocking tasks is the process's, which the other tests move, so the
        // work is held to its form, with any count.
        let (scrape, work) = body.split_at(body.find(WORK).unwrap());
        assert_eq!(scrape, scraped_as_served(&fixture).await);
        let (tasks, writes) = work.strip_prefix(WORK).unwrap().split_once('\n').unwrap();
        assert!(tasks.parse::<u64>().is_ok(), "{work}");
        let written = fixture.recorder.queue_status_writes.load(Ordering::Relaxed);
        assert_eq!(writes, format!("{WRITES}{written}\n"));
    }
    let unknown = crate::api::not_found();
    let unknown = to_bytes(unknown.into_body(), 1 << 20).await.unwrap();
    let unknown = String::from_utf8(unknown.to_vec()).unwrap();
    let refused = [
        (Some("192.0.2.1:4000"), "/metrics"),
        (None, "/metrics"),
        (Some("10.0.0.9:4000"), "/other"),
    ];
    for (peer, path) in refused {
        let (status, _, body) = answer(&fixture, from(peer, path)).await;
        assert_eq!(
            (status, &body),
            (StatusCode::NOT_FOUND, &unknown),
            "{peer:?} {path}"
        );
    }
}

/// The log lines a test's subscriber wrote.
#[derive(Clone, Default)]
struct Logged(Arc<std::sync::Mutex<Vec<u8>>>);

impl std::io::Write for Logged {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Asserts that a scrape whose read of the job tables fails answers 503 with a line that says
/// so, and logs the failure with the store's error, and that one whose read of the live
/// allocations fails (the jobs read) answers the same: a scrape never shows a part of the
/// state as all of it.
#[tokio::test]
async fn a_failed_read_of_the_job_tables_answers_503() {
    let fixture = fixture("read_fails").await;
    let logged = Logged::default();
    let writer = logged.clone();
    crate::api::rig::process_sink();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(move || writer.clone())
        .with_ansi(false)
        .finish();
    let _scope = tracing::subscriber::set_default(subscriber);
    // Each read the scrape makes (the jobs, the callbacks, the hosts' rows and their orphans,
    // the allocations), failed in turn, answers the same.
    fixture.rig.store.take_reads();
    let (status, _, _) = answer(&fixture, from(Some("127.0.0.1:1"), "/metrics")).await;
    assert_eq!(status, StatusCode::OK);
    let total = fixture.rig.store.take_reads().len();
    assert!(total >= 3, "the scrape read {total} times");
    for reads in 0..total {
        fixture.rig.store.fail_read_after(reads);
        let (status, _, body) = answer(&fixture, from(Some("127.0.0.1:1"), "/metrics")).await;
        let expected = (
            StatusCode::SERVICE_UNAVAILABLE,
            "the job tables could not be read\n",
        );
        assert_eq!((status, body.as_str()), expected, "after {reads} reads");
    }
    let text = String::from_utf8(logged.0.lock().unwrap().clone()).unwrap();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), total, "{text}");
    for line in lines {
        assert!(
            line.contains("a scrape could not read the job tables"),
            "{line}"
        );
        assert!(line.contains("error="), "{line}");
    }
}
