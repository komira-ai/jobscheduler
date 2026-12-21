//! A pass that walks only the jobs queued since the last pass, from where that pass's walk ended
//! ([`super::Resume`]), against a walk of the whole queue: the same placements, a walk of the
//! new jobs alone, and the whole queue walked again whenever anything else changed. The job
//! tables are on the in-memory fake; two placers built alike stand for the same server with and
//! without the resumed walk.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Mutex;
use std::time::Duration;

use js_jobs::{EndReason, JobId, JobRecord, Needs, NewJob};
use js_registry::Placer;
use js_types::{HostId, ManualClock, Resources, Timestamp};

use super::super::jobs::{JobHosts, JobStarts, OpenHost, PassMetrics};
use super::super::rig::{Tables, at, candidate, capped_shape, host, spec_of};
use super::{Resume, WalkEnd};
use crate::engine::Settings;
use crate::place::SchedPlacer;

/// The queued jobs each pass told it examined; hands no start on.
#[derive(Default)]
struct Examined(Mutex<Vec<usize>>);

impl Examined {
    /// What the passes told since the last call, taken.
    fn take(&self) -> Vec<usize> {
        std::mem::take(&mut *self.0.lock().unwrap())
    }
}

impl PassMetrics for Examined {
    fn job_placed(&self, _: Duration) {}

    fn store_write_failed(&self) {}

    fn jobs_examined(&self, count: usize) {
        self.0.lock().unwrap().push(count);
    }
}

impl JobStarts for Examined {
    fn placed(&self, _: &JobId, _: &HostId) {}

    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// A placer on a clock it keeps, told of two hosts: `big`, of 8 cores, busy with the one-core
/// allocation of the job `held-1`, and `small`, of 4 cores and nothing running; and the job
/// tables, which record that allocation.
struct Rig {
    placer: SchedPlacer,
    clock: ManualClock,
    tables: Tables,
    /// The job of the allocation on `big`.
    held: JobId,
    examined: Examined,
    open: BTreeMap<HostId, OpenHost>,
}

/// A job asking for `millis` thousandths of a core and 1 GiB.
fn cores(millis: u64) -> Needs {
    Needs::Shape(Resources::new(millis, 1 << 30, 0, None).unwrap())
}

fn id(text: &str) -> JobId {
    JobId::parse(text).unwrap()
}

fn ids(names: &[&str]) -> Vec<JobId> {
    names.iter().map(|name| id(name)).collect()
}

impl Rig {
    fn new() -> Rig {
        let clock = ManualClock::new(Timestamp::from_millis(0));
        let placer = SchedPlacer::new(Settings::default(), clock.clone());
        let big = candidate("big", &[1]);
        placer.host_up(&big.host, &big.shape);
        let tables = Tables::new();
        let held = tables.occupy(std::slice::from_ref(&big)).remove(0).job;
        placer.host_up(&host("small"), &capped_shape(4000, 16 << 30));
        let open = ["big", "small"]
            .into_iter()
            .map(|name| (host(name), OpenHost::default()))
            .collect();
        Rig {
            placer,
            clock,
            tables,
            held,
            examined: Examined::default(),
            open,
        }
    }

    fn hosts(&self) -> (BTreeSet<HostId>, BTreeSet<HostId>) {
        (self.open.keys().cloned().collect(), BTreeSet::new())
    }

    /// The pass a poke brings: the jobs it placed, or `None` when it was skipped.
    fn poked(&self) -> Option<Vec<JobId>> {
        let (hello, tainted) = self.hosts();
        let hosts = JobHosts {
            open: &self.open,
            hello: &hello,
            tainted: &tainted,
            whole: None,
        };
        let sinks = (
            &self.examined as &dyn JobStarts,
            &self.examined as &dyn PassMetrics,
        );
        self.placer
            .place_jobs_if_changed(&self.tables.jobs, &hosts, sinks)
            .unwrap()
    }

    /// The tick's pass, a walk of the whole queue: the jobs it placed.
    fn tick(&self) -> Vec<JobId> {
        let (hello, tainted) = self.hosts();
        let hosts = JobHosts {
            open: &self.open,
            hello: &hello,
            tainted: &tainted,
            whole: None,
        };
        let sinks = (
            &self.examined as &dyn JobStarts,
            &self.examined as &dyn PassMetrics,
        );
        self.placer
            .place_jobs_with(&self.tables.jobs, &hosts, sinks)
            .unwrap()
    }

    /// Records the queued job `name` asking for `millis` thousandths of a core at `priority`,
    /// and tells the placer of it as this server's submit does when `noted` (which adds it to
    /// the tables kept only when no other write came since they were read).
    fn submit(&self, name: &str, millis: u64, priority: i32, noted: bool) {
        let new = NewJob {
            id: Some(id(name)),
            spec: spec_of(cores(millis), 600),
            priority,
            client: None,
        };
        let inserted = self.tables.jobs.insert_queued(new).unwrap();
        if noted {
            let _ = self.placer.note_inserted(&inserted);
        }
    }
}

/// Asserts the change: a head of 8 cores that waits for `big` (where one core is taken), and
/// jobs submitted one at a time behind it, each followed by the pass its submit's poke brings.
/// The first pass walks the head; each pass after a submit walks the one job submitted alone
/// (one job examined), whether the submit told the placer of it or the pass read it from the
/// store's feed, and places what a walk of the whole queue places: nothing, since `big` is held
/// for the head and `small` is too small for each. It catches a pass that walks the whole
/// queue after every submit (it examines 2, 3, 4, 5, 6).
#[test]
fn each_pass_after_a_submit_behind_a_waiting_head_walks_the_submitted_job_alone() {
    let rig = Rig::new();
    rig.submit("head", 8000, 0, false);
    assert_eq!(rig.poked(), Some(Vec::new()));
    for (k, millis) in [5000, 6000, 7000, 7500, 6500].into_iter().enumerate() {
        rig.submit(&format!("late-{k}"), millis, 0, k % 2 == 0);
        assert_eq!(rig.poked(), Some(Vec::new()), "late-{k}");
    }
    assert_eq!(rig.examined.take(), [1, 1, 1, 1, 1, 1]);
    assert_eq!(rig.tick(), Vec::<JobId>::new());
    assert_eq!(rig.examined.take(), [6]);
}

/// Asserts that a change in free room brings a walk of the whole queue back, which places the
/// head: `held-1` ends after two jobs were walked alone behind the head, and the pass after it
/// examines all three queued jobs and places the head on `big`. It catches a resumed walk that
/// misses the room a freed allocation leaves.
#[test]
fn room_freed_after_resumed_walks_brings_the_whole_queue_back_and_places_the_head() {
    let rig = Rig::new();
    rig.submit("head", 8000, 0, false);
    assert_eq!(rig.poked(), Some(Vec::new()));
    rig.submit("late-a", 6000, 0, true);
    assert_eq!(rig.poked(), Some(Vec::new()));
    rig.submit("late-b", 7000, 0, false);
    assert_eq!(rig.poked(), Some(Vec::new()));
    rig.tables.jobs.free(&rig.held, EndReason::Exited).unwrap();
    assert_eq!(rig.poked(), Some(ids(&["head"])));
    assert_eq!(rig.examined.take(), [1, 1, 1, 3]);
}

/// Asserts that a resumed walk places a submitted job a walk of the whole queue places, on the
/// host the waiting head does not hold (`small`), and refuses one it refuses (a job `big` alone
/// could run, held for the head): each step on a placer that resumes and on one built alike that
/// walks the whole queue every time, with the same answers; and that after the placement the
/// pass walks the whole queue again (the tables changed). It catches a resumed walk that drops
/// the holds of the jobs ahead (it places `late-big` on `big`) and one that never places.
#[test]
fn a_resumed_walk_places_what_a_walk_of_the_whole_queue_places() {
    let resumed = Rig::new();
    let whole = Rig::new();
    let steps: [(&str, u64, &[&str]); 4] = [
        ("head", 8000, &[]),
        ("late-big", 6000, &[]),
        ("late-small", 1000, &["late-small"]),
        ("late-two", 2000, &["late-two"]),
    ];
    for (name, millis, placed) in steps {
        resumed.submit(name, millis, 0, true);
        whole.submit(name, millis, 0, true);
        assert_eq!(resumed.poked(), Some(ids(placed)), "{name} resumed");
        assert_eq!(whole.tick(), ids(placed), "{name} whole");
    }
    assert_eq!(resumed.examined.take(), [1, 1, 1, 3]);
    assert_eq!(whole.examined.take(), [1, 2, 3, 3]);
}

/// Asserts that a job submitted ahead of the jobs the last pass walked (a higher priority, more
/// than `big` has room for under its CPU slack) brings a walk of the whole queue, which places
/// nothing as a whole walk does, and so does a job that
/// needs the whole host; a job behind them all after that is walked alone again. It catches a
/// resumed walk that walks a job queued ahead of the jobs it holds hosts for after them, and one
/// that walks a whole-host job as a shape.
#[test]
fn a_job_queued_ahead_or_one_that_needs_the_whole_host_brings_the_whole_queue_back() {
    let rig = Rig::new();
    rig.submit("head", 8000, 0, false);
    assert_eq!(rig.poked(), Some(Vec::new()));
    rig.submit("urgent", 7900, 10, true);
    assert_eq!(rig.poked(), Some(Vec::new()));
    rig.tables.whole("whole");
    assert_eq!(rig.poked(), Some(Vec::new()));
    rig.submit("x-late", 6000, 0, false);
    assert_eq!(rig.poked(), Some(Vec::new()));
    assert_eq!(rig.examined.take(), [1, 2, 3, 1]);
}

/// Asserts that a cordon that lapses by the clock alone between two passes brings a walk of the
/// whole queue, which places what the tick's walk of the whole queue places: the host the cordon
/// kept out is offered again. Two rigs alike, a cordon of 10 s on `small` in each, a pass that
/// walks the head, the clock 20 s on and a job submitted; one rig runs the poke's pass, the
/// other the tick's. The poke's pass examines both jobs, and places what the tick's places. It
/// catches a resumed walk that keeps the hosts the last walk was offered when the cordons the
/// store holds lapse, which examines `late` alone.
#[test]
fn a_cordon_that_lapses_brings_the_whole_queue_back() {
    let (rig, whole) = (Rig::new(), Rig::new());
    let lease = Duration::from_secs(10);
    let by = js_types::cordon::Asker::Unnamed;
    for rig in [&rig, &whole] {
        let cordon = rig.tables.jobs.cordon_host(&host("small"), lease, &by);
        cordon.unwrap();
        rig.submit("head", 8000, 0, false);
    }
    assert_eq!(rig.poked(), Some(Vec::new()));
    assert_eq!(whole.tick(), Vec::<JobId>::new());
    for rig in [&rig, &whole] {
        rig.clock.advance(Duration::from_secs(20));
        rig.submit("late", 1000, 0, true);
    }
    let placed = rig.poked();
    assert_eq!(rig.examined.take(), [1, 2], "the whole queue walked again");
    assert_eq!(
        placed,
        Some(whole.tick()),
        "placed apart from the tick's walk"
    );
}

/// The queued job records of `names`, as `tables` hold them, in queue order.
fn records(tables: &Tables, names: &[&str]) -> Vec<JobRecord> {
    for name in names {
        tables.share(name);
    }
    tables.jobs.queued().unwrap()
}

/// Asserts which queues a walk may resume on ([`Resume::matching`]): the jobs it walked first,
/// in order, with shapes behind them, on the same hosts, 1.999 s after it (how many it walked,
/// with its end); not a queue missing one of them or holding them in another order, not one
/// with a whole-host job behind them, not on other hosts, and not 2 s after it. It catches a
/// resumed walk on a queue it never walked, and one a window or more after it.
#[test]
fn a_walk_resumes_only_on_the_queue_it_walked_with_shapes_behind_it() {
    let tables = Tables::new();
    let walked = records(&tables, &["a-first", "b-second"]);
    let open: BTreeMap<HostId, OpenHost> = [(host("h"), OpenHost::default())].into();
    let end = WalkEnd::start(&open.keys().cloned().collect(), at(0));
    let resume = Resume::new(&walked, &open, end);
    let soon = (&open, at(1_999));
    let now = records(&tables, &["c-third"]);
    assert_eq!(
        resume.clone().matching(soon, &now).map(|(ahead, _)| ahead),
        Some(2)
    );
    assert!(resume.clone().matching(soon, &now[..1]).is_none());
    let swapped = [now[1].clone(), now[0].clone(), now[2].clone()];
    assert!(resume.clone().matching(soon, &swapped).is_none());
    let mut whole = now.clone();
    whole.push(tables.whole("d-fourth"));
    assert!(resume.clone().matching(soon, &whole).is_none());
    let other: BTreeMap<HostId, OpenHost> = [(host("g"), OpenHost::default())].into();
    let elsewhere = (&other, at(1_999));
    assert!(resume.clone().matching(elsewhere, &now).is_none());
    let late = (&open, at(2_000));
    assert!(resume.matching(late, &now).is_none());
}

/// Asserts that a walk resumes only within the window of the walk of the whole queue it began
/// from, and that a resumed walk keeps that walk's time: a pass that walks the head at 0 s, a
/// job submitted at 1.5 s (walked alone, from where the head's walk ended), one at 2.5 s (the
/// whole queue walked again: the window is over, though the resumed walk ran 1 s before), and one
/// at 3 s (walked alone again, from the walk at 2.5 s). It catches resumed walks one after
/// another that hold the starts of a walk many windows old.
#[test]
fn a_walk_resumes_only_within_the_window_of_the_whole_walk_it_began_from() {
    let rig = Rig::new();
    rig.submit("head", 8000, 0, false);
    assert_eq!(rig.poked(), Some(Vec::new()));
    for (millis, name) in [(1_500, "late-1"), (1_000, "late-2"), (500, "late-3")] {
        rig.clock.advance(Duration::from_millis(millis));
        rig.submit(name, 7900, 0, true);
        assert_eq!(rig.poked(), Some(Vec::new()));
    }
    assert_eq!(rig.examined.take(), [1, 1, 3, 1]);
}
