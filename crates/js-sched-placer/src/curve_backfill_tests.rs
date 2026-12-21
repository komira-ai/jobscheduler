//! The walk's backfill under `--placement-curves on` (`jobs_backfill`): hosts of 88 cores
//! (88 000 m, the limit of a curve host) busy with jobs of `fill` (4000 m each for 40 s, then done),
//! a compile at the front of the queue that fits no host now, and small jobs behind it. Every
//! clock is the test's: a pass at a farm time first ends the jobs that ran their time, then walks
//! the queue, and each job it places starts at once. Each job uses, second by second, what its
//! class was taught; where a test says so, each host reads that use every 5 s, as a host's
//! heartbeat does, so the readings take part in each placement.
//!
//! The classes, each taught 24 runs:
//! - `fill` uses 4 cores for 40 s;
//! - `compile` uses 22 cores for 60 s, then a quarter core to 140 s;
//! - `link` uses 22 cores for 80 s, then a quarter core to 140 s;
//! - `pin` uses a core and 64 MiB for 6 s (its CPU and memory end at the 3rd point);
//! - `slow` uses a core and 64 MiB for 30 s (both end at the 15th point);
//! - `ward` uses 4 cores for 200 s.
//!
//! Only `pin` and `slow` are taught a memory series, so only their ends are told: a job ends where
//! the later of its CPU and memory curves does, and a class with a CPU curve and no memory run has
//! no end the walk can tell.

use std::collections::BTreeMap;

use js_jobs::{Capacity, JobId, JobRecord, NewJob};
use js_sched::RefusalKind;
use js_types::HostId;

use super::burst_tests::{slack, started};
use super::tests::{NOW_MS, engine_in, live, mode, reading};
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{busy_until, queued_of, spec_of_class, teach, teach_both};

const GIB: u64 = 1 << 30;

/// The cores of a host of the tests, in millicores.
const CORES: u64 = 88_000;

/// What a job of `fill` books while it runs.
const FILL_MILLIS: u64 = 4_000;

/// Each class: how long its run lasts, in seconds, and what it uses (in millicores) for how many
/// seconds from its start; a quarter core after that, to its end.
const CLASSES: [(&str, u64, (u64, u64)); 6] = [
    ("compile", 140, (22_000, 60)),
    ("fill", 40, (4_000, 40)),
    ("link", 140, (22_000, 80)),
    ("pin", 6, (1_000, 6)),
    ("slow", 30, (1_000, 30)),
    ("ward", 200, (4_000, 200)),
];

/// What a job uses after its burst, in millicores: a quarter core.
const IDLE_MILLIS: u64 = 250;

/// Seconds between two readings of a host, when the hosts read.
const READ_EVERY_S: u64 = 5;

/// The hosts of the measured shape, and of the test of which jobs hold.
const HOSTS: [&str; 3] = ["a", "b", "c"];

/// The measured shape: each host holds 19 jobs of `fill` (76 000 m) that end 10 s (`a`), 20 s
/// (`b`) and 30 s (`c`) after [`NOW_MS`], so a compile's 22 000 m fits none of them now (98 000 m)
/// and fits `a` first, from 10 s, while a small job fits every one of them now.
const MEASURED: [(&str, usize, u64); 3] = [("a", 19, 30), ("b", 19, 20), ("c", 19, 10)];

/// The class of the job `id`, the one its id starts with: how long its run lasts and what it uses.
fn class_of(id: &JobId) -> (u64, (u64, u64)) {
    let class =
        |(name, ..): &&(&str, u64, (u64, u64))| id.as_str().starts_with(&format!("{name}-"));
    let found = CLASSES.iter().find(class);
    found.map_or((0, (0, 0)), |(_, run, uses)| (*run, *uses))
}

/// How long a run of the job `id` lasts, in seconds.
fn run_of(id: &JobId) -> u64 {
    class_of(id).0
}

/// What the job `id` uses `age_s` seconds into its run, in millicores.
fn use_of(id: &JobId, age_s: u64) -> u64 {
    let (_, (burst, secs)) = class_of(id);
    [IDLE_MILLIS, burst][usize::from(age_s < secs)]
}

/// What a pass decided: each placement as the job and its host, and each job that waits with
/// whether some host could run it.
type Walked = (Vec<(JobId, HostId)>, Vec<(JobId, bool)>);

/// Hosts under settings, their running jobs, and the job tables of the queue.
struct Scene {
    engine: Engine,
    tables: Tables,
    names: Vec<&'static str>,
    /// Each running job, its host and the farm time it started, in milliseconds.
    running: BTreeMap<JobId, (HostId, u64)>,
}

impl Scene {
    /// The hosts of `fills` under `settings`, the classes taught, each host holding its count of
    /// jobs of `fill` started its age in seconds before [`NOW_MS`].
    fn new(settings: Settings, fills: &[(&'static str, usize, u64)]) -> Self {
        let tables = Tables::new();
        let names: Vec<&'static str> = fills.iter().map(|(on, _, _)| *on).collect();
        let mut engine = engine_in(settings, CurveSettings::default(), &names);
        let sizes = engine.sizes();
        teach(sizes, &tables, ("fill", 24), &busy_until(40, 64, 40));
        teach(sizes, &tables, ("compile", 24), &busy_until(60, 352, 140));
        teach(sizes, &tables, ("link", 24), &busy_until(80, 352, 140));
        teach_both(sizes, &tables, ("pin", 24), (16, 64, 6));
        teach_both(sizes, &tables, ("slow", 24), (16, 64, 30));
        teach(sizes, &tables, ("ward", 24), &busy_until(200, 64, 200));
        let mut scene = Self {
            engine,
            tables,
            names,
            running: BTreeMap::new(),
        };
        for (on, count, age_s) in fills {
            scene.hold(on, ("fill", *count), *age_s);
        }
        scene
    }

    /// `count` live jobs of `class` on `on`, each booking [`FILL_MILLIS`] flat, started `age_s`
    /// seconds before [`NOW_MS`].
    fn hold(&mut self, on: &str, (class, count): (&str, usize), age_s: u64) {
        let model = queued_of(&self.tables, &format!("{class}-model-{on}"), class);
        for at in 0..count {
            let name = format!("{class}-{on}-{at:02}");
            let age = (Some(&model), Some(age_s * 1000));
            live(&mut self.engine, on, (&name, FILL_MILLIS), age);
            let start = NOW_MS - age_s * 1000;
            let job = JobId::parse(&name).unwrap();
            self.running.insert(job, (host(on), start));
        }
    }

    /// The queued jobs `prefix-00` onwards, `count` of them, of `class`.
    fn queue(&self, (prefix, count): (&str, usize), class: &str) -> Vec<JobRecord> {
        let id = |n: usize| format!("{prefix}-{n:02}");
        let queued = (0..count).map(|n| queued_of(&self.tables, &id(n), class));
        queued.collect()
    }

    /// One pass at `now_ms` over every host, open as `open` offers it (open with no capacity
    /// when `None`): the jobs that ran their time end, then `queue` is walked and each job placed
    /// starts at once and leaves it. The placements, and the jobs that wait with whether some
    /// host could run them.
    fn pass(
        &mut self,
        queue: &mut Vec<JobRecord>,
        now_ms: u64,
        open: Option<&BTreeMap<HostId, OpenHost>>,
    ) -> Walked {
        self.end_ran(now_ms);
        self.walk(queue, now_ms, open)
    }

    /// Ends the jobs that ran their time by `now_ms`.
    fn end_ran(&mut self, now_ms: u64) {
        let ran =
            |(job, (_, start)): &(&JobId, &(HostId, u64))| start + run_of(job) * 1000 <= now_ms;
        let ended: Vec<JobId> = self
            .running
            .iter()
            .filter(ran)
            .map(|(job, _)| job.clone())
            .collect();
        for job in ended {
            self.running.remove(&job);
            self.engine.book.live.remove(&job);
            self.engine.job_failed(&job);
        }
    }

    /// The walk of [`Scene::pass`], with no job ended first.
    fn walk(
        &mut self,
        queue: &mut Vec<JobRecord>,
        now_ms: u64,
        open: Option<&BTreeMap<HostId, OpenHost>>,
    ) -> Walked {
        let plain = self.names.iter();
        let plain: BTreeMap<HostId, OpenHost> =
            plain.map(|on| (host(on), OpenHost::default())).collect();
        for on in &self.names {
            self.engine.heard(&host(on), None, at(now_ms));
        }
        let open = open.unwrap_or(&plain);
        let (decided, waiting) = self.engine.walk_jobs(queue, open, at(now_ms));
        let mut placed = Vec::new();
        for (job, on, booked, _) in decided {
            let record = queue
                .iter()
                .find(|queued| queued.id == job)
                .unwrap()
                .clone();
            started(&mut self.engine, (&job, &record), &on, booked, now_ms);
            self.running.insert(job.clone(), (on.clone(), now_ms));
            placed.push((job, on));
        }
        queue.retain(|queued| !placed.iter().any(|(job, _)| *job == queued.id));
        (placed, waiting)
    }

    /// What each host's running jobs use at `now_ms`, in millicores.
    fn uses(&self, now_ms: u64) -> BTreeMap<HostId, u64> {
        let mut uses: BTreeMap<HostId, u64> = self.names.iter().map(|on| (host(on), 0)).collect();
        for (job, (on, start)) in &self.running {
            let age_s = now_ms.saturating_sub(*start) / 1000;
            *uses.entry(on.clone()).or_default() += use_of(job, age_s);
        }
        uses
    }

    /// The largest total each host's table reaches after the last walk.
    fn peaks(&self) -> BTreeMap<HostId, u64> {
        let tables = self.engine.book.tables.iter();
        tables
            .map(|(on, table)| (on.clone(), table.peak().total))
            .collect()
    }
}

/// How many of `placed` have an id starting with `prefix` and went to `on`.
fn count_on(placed: &[(JobId, HostId)], prefix: &str, on: &str) -> usize {
    let here = |(job, to): &&(JobId, HostId)| job.as_str().starts_with(prefix) & (*to == host(on));
    placed.iter().filter(here).count()
}

/// What a minute of passes showed: the pass, in seconds after [`NOW_MS`], that placed
/// `compile-00` and the host it went to; the fullest any host's table booked at any moment after any pass;
/// the most any host's jobs used in any second; and how many jobs of the queue were still queued
/// at the end.
#[derive(Debug, PartialEq, Eq)]
struct Minute {
    compile: Option<(u64, HostId)>,
    fullest: u64,
    used: u64,
    left: usize,
}

/// A pass a second for 60 s over the measured shape under `settings`, with `queue` (each entry an
/// id prefix, a count and a class) queued in its order. With `reads`, every [`READ_EVERY_S`]
/// seconds, before the pass, each host reads what its jobs used over the window before (as the
/// burst of `curve_burst_tests` reads it), from a reading of an idle host just before the minute.
fn minute(settings: Settings, queue: &[(&str, usize, &str)], reads: bool) -> Minute {
    let mut scene = Scene::new(settings, &MEASURED);
    let mut queued = Vec::new();
    for (prefix, count, class) in queue {
        queued.extend(scene.queue((prefix, *count), class));
    }
    let hosts: Vec<HostId> = scene.names.iter().map(|on| host(on)).collect();
    let mut seq = 1;
    if reads {
        for on in &hosts {
            let before = at(NOW_MS - READ_EVERY_S * 1000);
            scene.engine.heard(on, Some(&reading(seq, 0)), before);
        }
    }
    let mut busy: BTreeMap<HostId, u64> = hosts.iter().map(|on| (on.clone(), 0)).collect();
    let mut window = scene.uses(NOW_MS);
    window.values_mut().for_each(|used| *used *= READ_EVERY_S);
    let mut shown = Minute {
        compile: None,
        fullest: 0,
        used: 0,
        left: 0,
    };
    for second in 0..60 {
        let now_ms = NOW_MS + second * 1000;
        scene.end_ran(now_ms);
        if reads & second.is_multiple_of(READ_EVERY_S) {
            seq += 1;
            for on in &hosts {
                let used = busy.get_mut(on).unwrap();
                *used += window[on] / READ_EVERY_S;
                window.insert(on.clone(), 0);
                scene
                    .engine
                    .heard(on, Some(&reading(seq, *used)), at(now_ms));
            }
        }
        let (placed, _) = scene.walk(&mut queued, now_ms, None);
        let compile = placed.iter().find(|(job, _)| job.as_str() == "compile-00");
        shown.compile = shown
            .compile
            .or(compile.map(|(_, on)| (second, on.clone())));
        let fullest = scene.peaks().values().copied().max().unwrap_or(0);
        shown.fullest = shown.fullest.max(fullest);
        let uses = scene.uses(now_ms);
        for (on, used) in &uses {
            *window.get_mut(on).unwrap() += used;
        }
        let used = uses.values().copied().max().unwrap_or(0);
        shown.used = shown.used.max(used);
    }
    shown.left = queued.len();
    shown
}

/// Asserts the measured shape: a compile at the front of the queue fits no host now (each holds
/// 76 000 m of jobs that end 10, 20 and 30 s from now, and its 22 000 m would pass the 88 000 m),
/// and the six jobs of `pin` and six of `slow` behind it are all placed at once, two of each on
/// `a`: the compile holds `a`, where its CPU fits first (from 10 s), with its curve in `a`'s sum
/// from then, and a job of `pin` (it ends at 6 s) and one of `slow` (1000 m to 30 s, beside the
/// compile's 22 000 m from 10 s) both fit that sum. The compile waits, a host could run it, and
/// it is placed on `a` by the
/// pass 10 s from now, when the jobs on `a` end: the same pass as when no job queues behind it.
/// Before backfill the compile closed every host to every job behind it, and the twelve small jobs
/// waited 10 s for it. Catches a walk where one job that fits no host now holds every host it
/// could use from the jobs behind it, one that keeps a job that fits beside the held job off the
/// held host, and one that delays the held job.
#[test]
fn small_jobs_behind_a_compile_that_fits_no_host_now_are_placed_at_once_and_it_starts_as_early() {
    let mut scene = Scene::new(mode(Curves::On), &MEASURED);
    let mut queue = scene.queue(("compile", 1), "compile");
    queue.extend(scene.queue(("pin", 6), "pin"));
    queue.extend(scene.queue(("slow", 6), "slow"));
    let (placed, waiting) = scene.pass(&mut queue, NOW_MS, None);
    assert_eq!(waiting, vec![(JobId::parse("compile-00").unwrap(), true)]);
    assert_eq!(placed.len(), 12, "{placed:?}");
    assert_eq!(count_on(&placed, "slow-", "a"), 2, "{placed:?}");
    assert_eq!(count_on(&placed, "pin-", "a"), 2, "{placed:?}");
    let a = host("a");
    let refused = scene.engine.take_refused();
    assert_eq!(
        refused.count(&a, RefusalKind::CpuCurve),
        1,
        "the compile alone"
    );

    let alone = minute(mode(Curves::On), &[("compile", 1, "compile")], false);
    let behind = [
        ("compile", 1, "compile"),
        ("pin", 6, "pin"),
        ("slow", 6, "slow"),
    ];
    let with_smalls = minute(mode(Curves::On), &behind, false);
    assert_eq!(alone.compile, Some((10, a)));
    assert_eq!(with_smalls.compile, alone.compile);
    assert_eq!(with_smalls.left, 0);
}

/// Asserts the burst when the compile finally places, with each job using what its class was
/// taught and each host reading that use every 5 s (so the readings judge each placement, as on
/// the farm): at a slack of 1.0, a queue of the compile, 60 jobs of `pin` and
/// 30 of `slow` over the measured shape, a pass a second for 60 s. In no second does any host's
/// jobs use more than its 88 000 m, nor does any host's table book more than that at any moment
/// after any pass: not in the pass that places the compile, nor in those after it, when the jobs
/// behind it no longer wait for it and the hosts the fills leave fill again. The compile is placed
/// on `a`, the host it held, in the same pass as when it queues alone, and every job of the queue
/// is placed within the minute. Catches a queue that drains in a burst onto a host past its cores
/// once the held job places, small jobs piled onto one host because its reading lags their use,
/// and small jobs that keep the held host from the compile past its start.
#[test]
fn the_queue_never_fills_a_host_past_its_cores_when_the_held_compile_places() {
    let queue = [
        ("compile", 1, "compile"),
        ("pin", 60, "pin"),
        ("slow", 30, "slow"),
    ];
    let shown = minute(slack(0), &queue, true);
    let alone = minute(slack(0), &[("compile", 1, "compile")], true);
    let placed = shown.compile.clone().map(|(_, on)| on);
    assert_eq!(placed, Some(host("a")), "{shown:?}");
    assert_eq!(shown.compile, alone.compile, "{shown:?} {alone:?}");
    assert!(shown.used <= CORES, "{shown:?}");
    assert!(shown.fullest <= CORES, "{shown:?}");
    assert_eq!(shown.left, 0, "{shown:?}");
}

/// Asserts which jobs hold: of two compiles at the front, the second (the same size) waits
/// without being offered a host, so only the first is refused on `b`; a `link` behind them, of
/// another size, fits no host now either and is refused on `b` and `c`, but it holds nothing,
/// since the host it could start on first is not held and a host it could use is held for the
/// compile ahead of it; so a job of `slow` behind all three is placed on `a`, held for the
/// compile from 10 s, where it fits beside it (1000 m to 30 s beside the compile's 22 000 m). `a`
/// frees first (10 s), `b` next (20 s); `c` is full (96 000 m) and refuses all three it is
/// offered: the compile, the link and the job of `slow`. `a`, held, refuses the compile and the
/// link, offered it behind the compile: its 22 000 m now meets the 76 000 m on `a`.
/// Catches a walk where every job that waits holds a host, which closes the hosts again once
/// a few large jobs wait, and one that offers a waiting size again.
#[test]
fn a_large_job_behind_one_that_holds_holds_nothing_and_one_of_the_same_size_waits_unoffered() {
    let fills = [("a", 19, 30), ("b", 19, 20), ("c", 24, 10)];
    let mut scene = Scene::new(mode(Curves::On), &fills);
    let mut queue = scene.queue(("compile", 2), "compile");
    queue.extend(scene.queue(("link", 1), "link"));
    queue.extend(scene.queue(("slow", 1), "slow"));
    let (placed, waiting) = scene.pass(&mut queue, NOW_MS, None);
    let slow = (JobId::parse("slow-00").unwrap(), host("a"));
    assert_eq!(placed, vec![slow]);
    let waits = ["compile-00", "compile-01", "link-00"];
    let waits: Vec<(JobId, bool)> = waits.map(|id| (JobId::parse(id).unwrap(), true)).into();
    assert_eq!(waiting, waits);
    let refused = scene.engine.take_refused();
    let counts = HOSTS.map(|on| refused.count(&host(on), RefusalKind::CpuCurve));
    assert_eq!(counts, [2, 2, 3]);
}

/// Asserts that a job that fits no curve host by its memory now holds one curve host alone, at a
/// start that takes nothing: a job naming 150 GiB on hosts `a` and `b`, each held to 100 GiB, can
/// run on both (each has 256 GiB) and fits neither now, so it holds `a` (the first) and every job
/// of `pin` behind it goes to `b`. Catches a job whose start no host can tell holding every curve
/// host from the jobs behind it, and one that holds no host and lets the jobs behind it keep
/// every host from it.
#[test]
fn a_job_its_memory_keeps_off_every_host_now_holds_one_host_closed() {
    let mut scene = Scene::new(mode(Curves::On), &[("a", 0, 0), ("b", 0, 0)]);
    let spec = spec_of_class("bigmem", 1_000, 150 * GIB);
    let new = NewJob {
        id: Some(JobId::parse("bigmem-00").unwrap()),
        spec,
        priority: 0,
        client: None,
    };
    let mut queue = vec![scene.tables.jobs.insert_queued(new).unwrap().record];
    queue.extend(scene.queue(("pin", 4), "pin"));
    let capacity = Capacity {
        cpu_millis: CORES,
        memory_bytes: 100 * GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(host("a"), offer.clone()), (host("b"), offer)]);
    scene.engine.set_room(Room::of(&open, &[]));
    let (placed, waiting) = scene.pass(&mut queue, NOW_MS, Some(&open));
    assert_eq!(waiting, vec![(JobId::parse("bigmem-00").unwrap(), true)]);
    assert_eq!(count_on(&placed, "pin-", "b"), 4, "{placed:?}");
}

/// Asserts that `--placement-curves off` keeps the order before backfill: with no curve to tell a
/// start by, a compile that names its 22 000 m and fits no host of the measured shape now holds
/// every host it could run on, and the jobs of `pin` and `slow` behind it, which fit every host
/// now, all wait. Catches backfill that reaches a mode with no curves, where the walk cannot tell
/// when a held host's job would start.
#[test]
fn without_curves_a_job_that_fits_no_host_holds_every_host_it_could_use() {
    let mut scene = Scene::new(mode(Curves::Off), &MEASURED);
    let spec = spec_of_class("named", 22_000, GIB);
    let new = NewJob {
        id: Some(JobId::parse("named-00").unwrap()),
        spec,
        priority: 0,
        client: None,
    };
    let mut queue = vec![scene.tables.jobs.insert_queued(new).unwrap().record];
    queue.extend(scene.queue(("pin", 3), "pin"));
    queue.extend(scene.queue(("slow", 3), "slow"));
    let (placed, waiting) = scene.pass(&mut queue, NOW_MS, None);
    assert_eq!(placed, Vec::new());
    assert_eq!(waiting.len(), 7, "{waiting:?}");
    assert!(waiting.iter().all(|(_, capable)| *capable), "{waiting:?}");
}

#[path = "curve_held_tests.rs"]
mod held;

#[path = "curve_reserve_tests.rs"]
mod reserve;
