//! The passes of the placer over job tables on the in-memory fake, for where a job enters the
//! queue ([`js_jobs::QueueHint`]): a rerun of a job the farm lost keeps the earlier job's place,
//! a queue lead moves a job ahead of the jobs of its priority submitted less than the bound
//! before it and no further, and a pass tells its metrics which placed jobs had a lead.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Mutex;
use std::time::Duration;

use js_jobs::{ClientName, EndReason, JobEnd, JobId, JobRecord, Needs, NewJob, QueueHint};
use js_registry::Placer;
use js_types::{HostId, ManualClock, Resources, Timestamp};

use crate::engine::Settings;
use crate::engine::jobs::{JobHosts, JobStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, candidate, host, spec_of};
use crate::place::SchedPlacer;

/// What a pass told its metrics: the `led` of each job it placed, in placement order.
#[derive(Default)]
struct Told {
    led: Mutex<Vec<bool>>,
}

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration, led: bool) {
        self.led.lock().expect("the lock is not poisoned").push(led);
    }

    fn store_write_failed(&self) {}
}

impl JobStarts for Told {
    fn placed(&self, _: &JobId, _: &HostId) {}

    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// A placer that knows of the hosts `names` (8 cores and 16 GiB each), over job tables, with
/// both clocks the test's.
struct Farm {
    placer: SchedPlacer,
    clock: ManualClock,
    tables: Tables,
    names: Vec<&'static str>,
}

impl Farm {
    /// A farm of the host `a` alone.
    fn new() -> Farm {
        Farm::of(&["a"])
    }

    fn of(names: &[&'static str]) -> Farm {
        let clock = ManualClock::new(Timestamp::from_millis(0));
        let placer = SchedPlacer::new(Settings::default(), clock.clone());
        for name in names {
            placer.host_up(&host(name), &candidate(name, &[]).shape);
        }
        Farm {
            placer,
            clock,
            tables: Tables::new(),
            names: names.to_vec(),
        }
    }

    /// A pass at `now_ms` on both clocks, with every host open: the jobs it placed, and what it
    /// told its metrics.
    fn pass(&self, now_ms: u64) -> (Vec<JobId>, Vec<bool>) {
        self.clock.set(Timestamp::from_millis(now_ms));
        self.tables.set_ms(now_ms);
        let offered: BTreeMap<_, _> = self
            .names
            .iter()
            .map(|name| (host(name), OpenHost::default()))
            .collect();
        for name in &self.names {
            self.placer.heard(&host(name), None);
        }
        let hello: BTreeSet<_> = offered.keys().cloned().collect();
        let tainted = BTreeSet::new();
        let hosts = JobHosts {
            open: &offered,
            hello: &hello,
            tainted: &tainted,
            whole: None,
        };
        let told = Told::default();
        let sinks = (&told as &dyn JobStarts, &told as &dyn PassMetrics);
        let placed = self
            .placer
            .place_jobs_with(&self.tables.jobs, &hosts, sinks)
            .expect("the pass reads the tables");
        let led = told.led.into_inner().expect("the lock is not poisoned");
        (placed, led)
    }

    /// Records the job `name` at `at_ms` that books `cpu_millis` thousandths of a core, asking
    /// for `hint`, for `client`.
    fn submit(
        &self,
        name: &str,
        at_ms: u64,
        cpu_millis: u64,
        hint: &QueueHint,
        client: Option<&ClientName>,
    ) -> JobRecord {
        self.tables.set_ms(at_ms);
        let resources = Resources::new(cpu_millis, 1 << 30, 0, None).expect("a valid shape");
        let new = NewJob {
            id: Some(id(name)),
            spec: spec_of(Needs::Shape(resources), 600),
            priority: 0,
            client: client.cloned(),
        };
        self.tables
            .jobs
            .insert_queued_hinted(new, hint, None)
            .expect("the job is recorded")
            .record
    }

    /// Ends the placed job `name` as lost and frees its allocation, as the farm does when its
    /// host is gone.
    fn lose(&self, name: &str, at_ms: u64) {
        self.tables.set_ms(at_ms);
        self.tables
            .jobs
            .end_job(&id(name), JobEnd::Lost)
            .expect("the placed job ends lost");
        self.tables
            .jobs
            .free(&id(name), EndReason::HostAbsent)
            .expect("the allocation is freed");
    }
}

/// The id `name`.
fn id(name: &str) -> JobId {
    JobId::parse(name).expect("a valid job id")
}

/// The hint of a lead of `secs` seconds.
fn lead(secs: u64) -> QueueHint {
    QueueHint {
        lead: Duration::from_secs(secs),
        rerun_of: None,
    }
}

/// The hint of a rerun of `earlier`.
fn rerun(earlier: &str) -> QueueHint {
    QueueHint {
        lead: Duration::ZERO,
        rerun_of: Some(id(earlier)),
    }
}

/// The cores one job books so that the farm's one host has room for exactly one of them.
const WHOLE_HOST: u64 = 8000;

/// Runs the farm-lost scenario: `old` is submitted, placed by a pass and lost, then `young` is
/// submitted, then `zz-old-2` (an id that sorts after `young`, so the id never decides) with
/// `hint`; the one job the next pass places.
fn placed_after_loss(hint: &QueueHint) -> Vec<JobId> {
    let farm = Farm::new();
    let client = ClientName::parse("kbf").expect("a valid client name");
    let none = QueueHint::default();
    farm.submit("old", 1_000, WHOLE_HOST, &none, Some(&client));
    assert_eq!(farm.pass(2_000).0, [id("old")]);
    farm.lose("old", 3_000);
    farm.submit("young", 4_000, WHOLE_HOST, &none, Some(&client));
    farm.submit("zz-old-2", 5_000, WHOLE_HOST, hint, Some(&client));
    farm.pass(6_000).0
}

/// Asserts that on a farm with room for one job, the rerun of a job the farm lost is placed
/// before a job submitted after the lost one, and that the same rerun without the hint is
/// placed after it. Catches a queue ordered by submit time, which sends the rerun behind every
/// job submitted while the first run was placed and lost.
#[test]
fn a_rerun_of_a_lost_job_is_placed_ahead_of_a_job_submitted_after_the_lost_one() {
    assert_eq!(placed_after_loss(&rerun("old")), [id("zz-old-2")]);
    assert_eq!(placed_after_loss(&QueueHint::default()), [id("young")]);
}

/// Asserts that a job with a 600 s lead is placed before a job of its priority submitted 300 s
/// before it. Catches a lead that does not move the job in the pass's order.
#[test]
fn a_job_with_a_lead_is_placed_before_a_job_submitted_300_seconds_before_it() {
    let farm = Farm::new();
    let none = QueueHint::default();
    farm.submit("a-plain", 1_000_000, WHOLE_HOST, &none, None);
    farm.submit("z-led", 1_300_000, WHOLE_HOST, &lead(600), None);
    assert_eq!(farm.pass(2_000_000).0, [id("z-led")]);
}

/// Asserts that a job asking for a lead of an hour is cut to the bound: it is placed after a
/// job of its priority submitted 900 s before it. Catches a lead that is not cut to
/// `MAX_QUEUE_LEAD`, which lets a stream of led jobs keep an unled job waiting for ever.
#[test]
fn a_lead_does_not_go_ahead_of_a_job_submitted_900_seconds_before() {
    let farm = Farm::new();
    let none = QueueHint::default();
    farm.submit("z-plain", 1_000_000, WHOLE_HOST, &none, None);
    farm.submit("a-led", 1_900_000, WHOLE_HOST, &lead(3_600), None);
    assert_eq!(farm.pass(2_000_000).0, [id("z-plain")]);
}

/// Asserts that a pass tells its metrics `led` for a placed job that has a queue lead and not
/// for one that has none. Catches a pass that reports every job as led, or none.
#[test]
fn the_pass_tells_its_metrics_which_placed_jobs_had_a_lead() {
    let farm = Farm::new();
    let none = QueueHint::default();
    farm.submit("plain", 1_000_000, 1000, &none, None);
    farm.submit("led", 1_000_000, 1000, &lead(60), None);
    let (placed, mut led) = farm.pass(2_000_000);
    assert_eq!(placed.len(), 2);
    led.sort();
    assert_eq!(led, [false, true]);
}

/// Asserts that a job that fits no host now holds one of the hosts it could use, and that a job
/// behind it is placed on the other: two hosts each run a job of 6 of their 8 cores, a job of 8
/// waits and holds `a` (both are booked alike, so the first by name), and a job of 1 queued
/// after it goes to `b`. A walk that closed every host the waiting job could use placed
/// nothing there, leaving 2 cores idle on each host. Catches that, and a held host given to the
/// job behind the head.
#[test]
fn a_job_behind_a_waiting_one_is_placed_on_a_host_the_waiting_one_does_not_hold() {
    let farm = Farm::of(&["a", "b"]);
    let none = QueueHint::default();
    farm.submit("fill-a", 1_000, 6_000, &none, None);
    farm.submit("fill-b", 2_000, 6_000, &none, None);
    let (filled, _) = farm.pass(3_000);
    assert_eq!(
        filled.len(),
        2,
        "the two jobs of 6 cores were not both placed"
    );
    farm.submit("big", 4_000, WHOLE_HOST, &none, None);
    farm.submit("small", 5_000, 1_000, &none, None);
    assert_eq!(farm.pass(6_000).0, [id("small")]);
    let small = farm.tables.jobs.get_job(&id("small")).expect("reads");
    let placed_on = small.and_then(|job| job.host);
    assert_eq!(
        placed_on,
        Some(host("b")),
        "the job behind took the held host"
    );
}

/// The host the job `name` was placed on, if any.
fn host_of(farm: &Farm, name: &str) -> Option<HostId> {
    let job = farm.tables.jobs.get_job(&id(name)).expect("reads");
    job.and_then(|job| job.host)
}

/// Asserts that a large share job waiting for room is not starved by small jobs that keep
/// arriving behind it: on two hosts each running a job of 6 of their 8 cores, a job of 8 waits
/// and holds `a`; three passes each place a small job submitted after it, every one on `b` and
/// none on `a`; once `a`'s job ends, the next pass places the large job on `a`, and a small job
/// submitted before that pass beside it. Catches a held host given to the jobs
/// behind the head (the large job would wait for ever while small jobs keep `a` busy), and a
/// head that holds another host than the one it can start on first.
#[test]
fn a_large_job_is_not_starved_by_small_jobs_filling_the_other_hosts() {
    let farm = Farm::of(&["a", "b"]);
    let none = QueueHint::default();
    farm.submit("fill-a", 1_000, 6_000, &none, None);
    farm.submit("fill-b", 2_000, 6_000, &none, None);
    assert_eq!(farm.pass(3_000).0.len(), 2, "the two fills were not placed");
    farm.submit("big", 4_000, WHOLE_HOST, &none, None);
    for n in 0..3u64 {
        let name = format!("small-{n}");
        farm.submit(&name, 5_000 + n * 1_000, 500, &none, None);
        let (placed, _) = farm.pass(5_500 + n * 1_000);
        assert_eq!(placed, [id(&name)], "pass {n}");
        assert_eq!(host_of(&farm, &name), Some(host("b")), "pass {n}");
    }
    farm.lose("fill-a", 9_000);
    farm.submit("small-late", 9_500, 500, &none, None);
    let (mut placed, _) = farm.pass(10_000);
    placed.sort();
    assert_eq!(placed, [id("big"), id("small-late")]);
    assert_eq!(host_of(&farm, "big"), Some(host("a")), "the large job");
}
