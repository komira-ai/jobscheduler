//! A class whose runs were recorded on a host over its cores: what it books once the engine has
//! heard the host's readings over those runs, and a burst of its jobs placed over five hosts.
//! Hosts of 88 cores, walked at farm times the test sets.

use std::collections::BTreeMap;

use js_jobs::{JobId, JobRecord, NewJob};
use js_sizing::Key;
use js_state::Clock as _;
use js_types::sched::usage::NodeLoad;
use js_types::sched::{FarmTime, Resources as Capacity};
use js_types::{HostId, MemorySeries};

use super::burst_tests::{slack, started};
use super::tests::{NOW_MS, engine_in};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::curve_rig::{busy_until, queued_of, run_booking, series_run, spec_of_class};
use crate::sizes::{CurveCache, JobSizes, Resource, bounds_of};

const GIB: u64 = 1 << 30;

/// The cores of a host of the tests, in millicores.
const CORES: u64 = 88_000;

/// The limit of a curve host of the tests: its cores.
const LIMIT: u64 = CORES;

/// What a job of the class asks while it runs, with room for it, in millicores: 8 cores for
/// [`RUN_S`] seconds.
const ASKS_MILLIS: u64 = 8_000;

/// How long a job of the class runs with room for it, in seconds.
const RUN_S: u64 = 30;

/// What a job of the class got on a host whose readings showed 140.8 cores demanded of its 88
/// (88 busy, some task waiting for a CPU 60% of the time, a squeeze of 1.6): 5 cores (80
/// sixteenths), for 48 s, the same work.
const GOT: u16 = 80;

/// How long a job of the class ran on that host, in seconds.
const SQUEEZED_S: usize = 48;

/// The runs the class is taught.
const TAUGHT: usize = 24;

/// A host's agent: its counters, which each reading carries forward.
#[derive(Debug)]
struct Agent {
    seq: u64,
    mono_usec: u64,
    cpu_usec: u64,
    waited_usec: u64,
}

impl Agent {
    /// An agent whose pressure counter has started (a counter at 0 reads as none).
    fn new() -> Self {
        Self {
            seq: 1,
            mono_usec: 1_000_000,
            cpu_usec: 0,
            waited_usec: 1_000,
        }
    }

    /// The reading its counters make now.
    fn load(&self) -> NodeLoad {
        NodeLoad {
            seq: self.seq,
            mono_usec: self.mono_usec,
            cpu_usage_usec: self.cpu_usec,
            cpu_pressure_some_total_usec: self.waited_usec,
            memory_working_set_bytes: GIB,
            ..NodeLoad::default()
        }
    }

    /// The reading after `ms` more milliseconds in which the host's jobs asked `asked`
    /// millicores: busy at most its cores, and some task waiting for a CPU the share of the time
    /// that makes the demand the readings count what they asked.
    fn after(&mut self, ms: u64, asked: u64) -> NodeLoad {
        let busy = asked.min(CORES);
        let waited = (asked - busy) * 1_000 / busy.max(1);
        self.seq += 1;
        self.mono_usec += ms * 1_000;
        self.cpu_usec += busy * ms;
        self.waited_usec += ms * waited;
        self.load()
    }
}

/// The store's clock, in milliseconds.
fn now_ms(tables: &Tables) -> u64 {
    u64::try_from(tables.clock.now().as_duration().as_millis()).unwrap()
}

/// How a test hears host `a` while the class's runs run on it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Heard {
    /// A reading at the start and the end of each run: the host over its cores by 1.6.
    Over,
    /// No reading: the engine does not know how full the host was.
    Not,
    /// The readings, then the host forgotten before the runs are learned.
    Gone,
}

/// Teaches the engine's history [`TAUGHT`] runs of the class `elastic` that ran on host `a` one
/// after another, each [`GOT`] for [`SQUEEZED_S`] seconds, with a memory series of 1 GiB
/// throughout, the host heard as `heard` says; answers the key of the class and the agent of
/// host `a`, its counters as the last reading left them.
fn teach_squeezed(engine: &mut Engine, tables: &Tables, heard: Heard) -> (Key, Agent) {
    let mut agent = Agent::new();
    let points = busy_until(SQUEEZED_S, GOT, SQUEEZED_S);
    let mut from = now_ms(tables);
    if heard != Heard::Not {
        engine.heard(&host("a"), Some(&agent.load()), at(from));
    }
    let mut jobs = Vec::new();
    for n in 0..TAUGHT {
        let mut job = series_run(
            tables,
            (&format!("elastic-{n:02}"), "elastic"),
            (&points, 2),
        );
        let result = job.result.as_mut().unwrap();
        let run_usec = result.cpu_series.as_ref().unwrap().run_usec;
        let memory = MemorySeries::new(2, vec![1_024; SQUEEZED_S / 2], run_usec, false);
        result.memory_series = Some(memory.unwrap());
        let to = now_ms(tables);
        if heard != Heard::Not {
            let asked = CORES * 1_600 / 1_000;
            engine.heard(&host("a"), Some(&agent.after(to - from, asked)), at(to));
        }
        jobs.push(job);
        from = to;
    }
    if heard == Heard::Gone {
        engine.host_gone(&host("a"));
    }
    for job in &jobs {
        assert!(engine.sizes().observe(job, run_booking()), "{}", job.id);
    }
    let key = JobSizes::key_of(&queued_of(tables, "next", "elastic"));
    (key, agent)
}

/// The CPU curve of the class `class` that `engine` reads for a job of age 0 at [`NOW_MS`], with
/// a largest host of `cores` millicores, at the offsets `at_ms` from its start.
fn curve_at(
    engine: &mut Engine,
    tables: &Tables,
    (class, cores): (&str, u64),
    at_ms: &[u64],
) -> Vec<u64> {
    let keys = JobSizes::mean_keys_of(&queued_of(tables, "probe", class));
    engine
        .sizes()
        .set_bounds(bounds_of([Capacity::new(cores, 256 * GIB)]));
    let mut cache = CurveCache::default();
    let at = (0, FarmTime::from_millis(NOW_MS));
    let ahead = engine
        .sizes()
        .ahead_of(&keys, Resource::Cpu, at, &mut cache);
    let curve = ahead.and_then(|ahead| ahead.curve).expect("a curve");
    at_ms.iter().map(|ms| curve.value_at(*ms)).collect()
}

/// Asserts what a class whose every run was recorded on a host over its cores by 1.6 books:
/// heard over those runs, its CPU curve books what each run asked, 8 cores, for the 30 s
/// the runs would have lasted with room (nothing after: a job older than that is carried flat by
/// its class's mean, as any job past its runs is); not heard,
/// or heard by a host forgotten before its runs were learned, it books what each run got, 5 cores,
/// over 48 s. Its memory curve is the same either way: the 1 GiB of each run over its 48 s as
/// recorded. Catches a class taught the share its host gave its runs, a squeeze read from a host
/// the engine no longer knows, and a memory profile changed by the CPU's squeeze.
#[test]
fn a_class_whose_runs_ran_on_a_host_over_its_cores_books_what_they_asked() {
    let now = FarmTime::from_millis(NOW_MS);
    let offsets = [0, 29_999, 30_000, 47_999, 48_000];
    let curve_of = |heard: Heard| {
        let tables = Tables::new();
        let mut engine = engine_in(slack(100), CurveSettings::default(), &["a"]);
        let (key, _) = teach_squeezed(&mut engine, &tables, heard);
        let cpu = curve_at(&mut engine, &tables, ("elastic", CORES), &offsets);
        let memory = engine
            .sizes()
            .memory_charge_of(&key, 2 * GIB, now)
            .expect("one");
        let slots = [0usize, 14, 15, 23, 24];
        let charged: Vec<u64> = slots.iter().map(|slot| memory.charge(0, *slot)).collect();
        (cpu, charged)
    };
    let (asked, memory) = curve_of(Heard::Over);
    assert_eq!(asked, [ASKS_MILLIS, ASKS_MILLIS, 0, 0, 0]);
    for heard in [Heard::Not, Heard::Gone] {
        let (booked, charged) = curve_of(heard);
        assert_eq!(booked, [5_000, 5_000, 5_000, 5_000, 0], "{heard:?}");
        assert_eq!(charged, memory, "{heard:?}");
    }
    assert_eq!(memory[0], memory[3], "1 GiB over the 48 s recorded");
}

/// All 88 cores of a host of the tests, in sixteenths of a core.
const ALL: u16 = 1_408;

/// How long a run of the class `full` ran, at all of its host's cores, in seconds.
const FULL_S: usize = 40;

/// Teaches the engine's history [`TAUGHT`] runs of the class `full` that ran on host `a` one after
/// another, each at all 88 cores for [`FULL_S`] seconds, while the host's readings showed it twice
/// over its cores (88 busy and some task waiting for a CPU all the time, 176 cores demanded);
/// answers the key of the class and the agent of host `a`.
fn teach_full(engine: &mut Engine, tables: &Tables) -> (Key, Agent) {
    let mut agent = Agent::new();
    let points = busy_until(FULL_S, ALL, FULL_S);
    let mut from = now_ms(tables);
    engine.heard(&host("a"), Some(&agent.load()), at(from));
    let mut jobs = Vec::new();
    for n in 0..TAUGHT {
        let job = series_run(tables, (&format!("full-{n:02}"), "full"), (&points, 2));
        let to = now_ms(tables);
        engine.heard(&host("a"), Some(&agent.after(to - from, 2 * CORES)), at(to));
        jobs.push(job);
        from = to;
    }
    for job in &jobs {
        assert!(engine.sizes().observe(job, run_booking()), "{}", job.id);
    }
    (JobSizes::key_of(&jobs[0]), agent)
}

/// Asserts what a class whose every run used all 88 cores of a host twice over its cores learns,
/// and that its jobs leave room. The runs got every core they could use, so the class learns them
/// as recorded: with a largest host of 704 cores (so that a point may book up to its 704 cores and
/// the curve shows what was learned) its curve is the 88 cores for its 40 s and nothing after; read
/// at the squeeze with no ceiling it peaked at 176 cores, more than the host the runs ran on has.
/// Then, with the farm's hosts of 88 cores, host `a`
/// holds a job of the class that has just started and host `b` nothing, both read idle: a queued
/// job of the class and, behind it, a job of 0.1 core are both placed (each slot booked is held to
/// the host's cores, so this placement holds with or without the ceiling; it guards that a class
/// learned at every core still places). Catches a run learned above its host's cores.
#[test]
fn a_run_at_all_of_its_hosts_cores_on_a_host_twice_over_is_learned_at_them_and_leaves_room() {
    let tables = Tables::new();
    let mut engine = engine_in(slack(100), CurveSettings::default(), &["a", "b"]);
    let (key, mut agent_a) = teach_full(&mut engine, &tables);
    let _ = key;
    let shape = curve_at(
        &mut engine,
        &tables,
        ("full", 8 * CORES),
        &[0, 39_999, 40_000],
    );
    assert_eq!(shape, [CORES, CORES, 0]);

    let running = queued_of(&tables, "running-full", "full");
    let start_ms = NOW_MS - 10_000;
    started(
        &mut engine,
        (&running.id, &running),
        &host("a"),
        run_booking(),
        start_ms,
    );
    let mut agent_b = Agent::new();
    for (on, agent) in [("a", &mut agent_a), ("b", &mut agent_b)] {
        engine.heard(&host(on), Some(&agent.after(5_000, 0)), at(NOW_MS - 5_000));
        engine.heard(&host(on), Some(&agent.after(5_000, 0)), at(NOW_MS));
    }
    let next = queued_of(&tables, "next-full", "full");
    let small = NewJob {
        id: Some(JobId::parse("small").unwrap()),
        spec: spec_of_class("small", 100, GIB),
        priority: 0,
        client: None,
    };
    let small = tables.jobs.insert_queued(small).unwrap().record;
    let open: BTreeMap<HostId, OpenHost> = ["a", "b"]
        .map(|on| (host(on), OpenHost::default()))
        .into_iter()
        .collect();
    let (decided, waiting) = engine.walk_jobs(&[next, small], &open, at(NOW_MS));
    let mut placed: Vec<JobId> = decided.into_iter().map(|(job, ..)| job).collect();
    placed.sort();
    let ids = ["next-full", "small"].map(|id| JobId::parse(id).unwrap());
    assert_eq!(placed, ids, "{waiting:?}");
}

/// The hosts of the burst.
const HOSTS: [&str; 5] = ["a", "b", "c", "d", "e"];

/// The jobs of the burst.
const BURST: usize = 200;

/// Seconds between two readings of a host.
const READ_EVERY_S: u64 = 5;

/// The most seconds the burst is given to place and run every job.
const HORIZON_S: u64 = 900;

/// What the burst showed: per host, the most its sum reached at any offset after any pass
/// (the predicted load) and the most its jobs asked in any second (the simulated load), the jobs
/// placed in all, and the second the last job ended, when all ended.
#[derive(Debug, Default)]
struct Burst {
    predicted: BTreeMap<HostId, u64>,
    simulated: BTreeMap<HostId, u64>,
    placed: usize,
    done_s: Option<u64>,
}

/// Places a burst of [`BURST`] jobs of the class [`teach_squeezed`] taught as `heard` says over
/// the [`HOSTS`] at the default CPU slack, second by second from [`NOW_MS`]: each second the jobs
/// that ran [`RUN_S`] seconds end, every [`READ_EVERY_S`] seconds each host reads what its jobs
/// asked over the window before (busy at most its cores, the rest waiting for a CPU), then one
/// pass walks the queue and each job it places starts at once and asks [`ASKS_MILLIS`] while it
/// runs.
fn burst(heard: Heard) -> Burst {
    let tables = Tables::new();
    let mut engine = engine_in(slack(100), CurveSettings::default(), &HOSTS);
    let (_, agent_a) = teach_squeezed(&mut engine, &tables, heard);
    let mut queue: Vec<JobRecord> = (0..BURST)
        .map(|at| queued_of(&tables, &format!("burst-{at:03}"), "elastic"))
        .collect();
    let records: BTreeMap<JobId, JobRecord> = queue
        .iter()
        .map(|job| (job.id.clone(), job.clone()))
        .collect();
    let hosts: Vec<HostId> = HOSTS.iter().map(|name| host(name)).collect();
    let open: BTreeMap<HostId, OpenHost> = hosts
        .iter()
        .map(|on| (on.clone(), OpenHost::default()))
        .collect();
    let mut agents: BTreeMap<HostId, Agent> =
        hosts.iter().map(|on| (on.clone(), Agent::new())).collect();
    agents.insert(host("a"), agent_a);
    let mut running: BTreeMap<JobId, (HostId, u64)> = BTreeMap::new();
    let mut window: BTreeMap<HostId, u64> = hosts.iter().map(|on| (on.clone(), 0)).collect();
    let mut shown = Burst::default();
    let first_s = NOW_MS / 1000;
    let before = NOW_MS - READ_EVERY_S * 1000;
    for on in &hosts {
        let agent = agents.get_mut(on).unwrap();
        let idle = agent.after(1_000, 0);
        engine.heard(on, Some(&idle), at(before));
    }
    for now_s in first_s..first_s + HORIZON_S {
        let now_ms = now_s * 1000;
        let ended: Vec<JobId> = running
            .iter()
            .filter(|(_, (_, start_s))| now_s - start_s >= RUN_S)
            .map(|(job, _)| job.clone())
            .collect();
        for job in ended {
            running.remove(&job);
            engine.book.live.remove(&job);
            engine.job_failed(&job);
        }
        if queue.is_empty() & running.is_empty() {
            shown.done_s = Some(now_s - first_s);
            break;
        }
        if (now_s - first_s).is_multiple_of(READ_EVERY_S) {
            for on in &hosts {
                let asked = window[on] / READ_EVERY_S;
                window.insert(on.clone(), 0);
                let reading = agents
                    .get_mut(on)
                    .unwrap()
                    .after(READ_EVERY_S * 1000, asked);
                engine.heard(on, Some(&reading), at(now_ms));
            }
        }
        for on in &hosts {
            engine.heard(on, None, at(now_ms));
        }
        let (decided, _) = engine.walk_jobs(&queue, &open, at(now_ms));
        for (job, on, booked, _) in decided {
            started(&mut engine, (&job, &records[&job]), &on, booked, now_ms);
            shown.placed += 1;
            running.insert(job, (on, now_s));
        }
        queue.retain(|job| !running.contains_key(&job.id));
        for on in &hosts {
            let charges = engine.book.tables[on].peak().total;
            let jobs = running.values().filter(|(at, _)| at == on).count() as u64;
            let asked = jobs * ASKS_MILLIS;
            let predicted = shown.predicted.entry(on.clone()).or_default();
            *predicted = (*predicted).max(charges);
            let simulated = shown.simulated.entry(on.clone()).or_default();
            *simulated = (*simulated).max(asked);
            *window.get_mut(on).unwrap() += asked;
        }
    }
    shown
}

/// Asserts the burst when the class was learned over a host that was heard: 200 jobs that each ask
/// 8 cores for 30 s, of a class whose every run was recorded on a host over its cores (5 cores for
/// 48 s), queued at once over five hosts of 88 cores. With the host's readings heard over those
/// runs, the class books what its runs asked: no host's sum reaches more than its 88 000 m at any
/// offset after any pass (the predicted load), no host's jobs ask more than that in any second (the
/// simulated load), every job is placed and has ended, and on every host the prediction is what its
/// jobs asked at its fullest: 11 jobs, 88 000 m. Catches a class taught what a full host gave
/// its runs.
#[test]
fn a_burst_of_a_class_learned_on_a_host_over_its_cores_keeps_every_host_within_its_cores() {
    let shown = burst(Heard::Over);
    assert!(shown.done_s.is_some(), "{shown:?}");
    assert_eq!(shown.placed, BURST);
    for on in HOSTS.map(host) {
        let (predicted, simulated) = (shown.predicted[&on], shown.simulated[&on]);
        assert!(predicted <= LIMIT, "{on}: predicted {predicted}");
        assert!(simulated <= LIMIT, "{on}: simulated {simulated}");
        assert_eq!((predicted, simulated), (88_000, 88_000), "{on}");
    }
}

/// Asserts the burst when the class was learned over a host that was never heard (or was forgotten
/// before its runs were learned): the same 200 jobs, the class learned as recorded, so each job is
/// booked 5 cores. A host's sum holds what is booked until a reading shows more (the placed and
/// not yet started jobs are terms at age 0, and no bound of its own holds back a pass that has no
/// reading), so a pass places 17 of them (85 000 m of the 88 000 m) on each host, and its jobs then
/// ask 136 000 m, 155 percent of its cores: the first
/// reading after the placement shows it, 88 000 m busy and 545 thousandths of that waiting, so the
/// host's sum is 135 960 m, and nothing more is placed on it until it falls. The predicted load is
/// that figure and the simulated load the 17 x 8000 m, and every job is placed and has ended. This
/// is the overbooking a class taught by the share its host gave its runs makes before any reading:
/// the test records it, and what the readings do after it.
#[test]
fn a_burst_of_a_class_learned_without_a_reading_overbooks_a_host_until_a_reading_shows_it() {
    let shown = burst(Heard::Not);
    assert!(shown.done_s.is_some(), "{shown:?}");
    assert_eq!(shown.placed, BURST);
    for on in HOSTS.map(host) {
        let (predicted, simulated) = (shown.predicted[&on], shown.simulated[&on]);
        assert_eq!((predicted, simulated), (135_960, 136_000), "{on}");
    }
}
