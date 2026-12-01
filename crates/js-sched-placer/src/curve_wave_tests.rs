//! A wave of compiles that run a thread on every core, placed over five hosts of 88 cores pass
//! after pass while each host reads its load every 5 s: the CPU curve refuses a host where a
//! compile's burst would meet another's, at every slot of the next 128 s, and a small job still
//! places where the bursts leave room.
//!
//! Two classes are taught 24 runs of 60 s that each use all 88 cores for 20 s:
//! - `compile-early` uses one core for 10 s, then 88 cores for 20 s, then a quarter core;
//! - `compile-late` uses one core for 30 s, then 88 cores for 20 s, then a quarter core.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId, JobRecord, Needs};
use js_sched::RefusalKind;
use js_types::{HostId, Resources};

use super::burst_tests::{slack, started};
use super::tests::{NOW_MS, engine_in, live, reading, refusal, walk};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::curve_rig::{GRANULARITY, IDLE, queued_of, teach};

const MIB: u64 = 1 << 20;

/// The cores of a host of the tests, in millicores.
const CORES: u64 = 88_000;

/// The cores of a host of the tests times the default slack: 96 800 m.
const LIMIT: u64 = 96_800;

/// The hosts of the wave.
const HOSTS: [&str; 5] = ["a", "b", "c", "d", "e"];

/// The compiles of the wave, half of each class.
const WAVE: usize = 30;

/// How long a compile runs, in seconds.
const RUN_S: u64 = 60;

/// One core, and every core of a host, in sixteenths of a core (a series' unit).
const ONE_CORE: u16 = 16;
const ALL_CORES: u16 = 88 * 16;

/// Seconds between two passes: a slot of the curves, so every job starts on a slot's edge.
const PASS_EVERY_S: u64 = 2;

/// Seconds between two readings of a host.
const READ_EVERY_S: u64 = 5;

/// The most seconds the wave is given to place and run every compile.
const HORIZON_S: u64 = 1_800;

/// The series of a run of `class`: one core until its burst, 20 s at every core, then a quarter
/// core, a point every [`GRANULARITY`] seconds.
fn series(class: &str) -> Vec<u16> {
    let burst_s = if class == "compile-early" { 10 } else { 30 };
    let point = |at: usize| {
        let second = at * GRANULARITY;
        if second < burst_s {
            ONE_CORE
        } else if second < burst_s + 20 {
            ALL_CORES
        } else {
            IDLE
        }
    };
    (0..usize::try_from(RUN_S).unwrap() / GRANULARITY)
        .map(point)
        .collect()
}

/// What a run of `class` uses `age_s` seconds into its run, in millicores: its series there, and
/// nothing once it ended.
fn uses(class: &str, age_s: u64) -> u64 {
    let at = usize::try_from(age_s).unwrap() / GRANULARITY;
    series(class)
        .get(at)
        .map_or(0, |point| u64::from(*point) * 1000 / 16)
}

/// A running compile: its class, its host and the second it started.
struct Running {
    class: &'static str,
    on: HostId,
    start_s: u64,
}

/// What the wave showed: per host, the most its compiles' own series (the curves their classes
/// learned) add up to at any second of the next 128 s after any pass (the predicted load), the
/// most they used in any second (the simulated load), and the compiles placed on it; whether any
/// placement was refused for its memory, the bookings the placements were stored with, and the
/// second the last compile ended, when all ended.
#[derive(Debug, Default)]
struct Wave {
    predicted: BTreeMap<HostId, u64>,
    simulated: BTreeMap<HostId, u64>,
    placed: BTreeMap<HostId, usize>,
    memory_refused: u64,
    booked: Vec<Booked>,
    done_s: Option<u64>,
}

/// The CPU `running` adds up to on `on` at `now_s`: each compile's series at its age then.
fn load_at(running: &BTreeMap<JobId, Running>, on: &HostId, now_s: u64) -> u64 {
    let on_host = running.values().filter(|job| job.on == *on);
    on_host
        .map(|job| uses(job.class, now_s - job.start_s))
        .sum()
}

/// Places a wave of [`WAVE`] compiles, the two classes in turn, over the [`HOSTS`] at a CPU slack
/// of `slack_permille` above 1.0, from [`NOW_MS`]: each second the compiles that ran their
/// [`RUN_S`] end, every [`READ_EVERY_S`] seconds each host reads what its compiles used over the
/// window before, and every [`PASS_EVERY_S`] seconds one pass walks the queue and each compile it
/// places starts at once.
fn wave(slack_permille: u32) -> Wave {
    let tables = Tables::new();
    let mut engine = engine_in(slack(slack_permille), CurveSettings::default(), &HOSTS);
    for class in ["compile-early", "compile-late"] {
        teach(engine.sizes(), &tables, (class, 24), &series(class));
    }
    let mut queue: Vec<JobRecord> = (0..WAVE)
        .map(|at| {
            let class = ["compile-early", "compile-late"][at % 2];
            queued_of(&tables, &format!("wave-{at:02}"), class)
        })
        .collect();
    let records: BTreeMap<JobId, (JobRecord, &'static str)> = queue
        .iter()
        .enumerate()
        .map(|(at, job)| {
            let class = ["compile-early", "compile-late"][at % 2];
            (job.id.clone(), (job.clone(), class))
        })
        .collect();
    let hosts: Vec<HostId> = HOSTS.iter().map(|name| host(name)).collect();
    let open: BTreeMap<HostId, OpenHost> = hosts
        .iter()
        .map(|on| (on.clone(), OpenHost::default()))
        .collect();
    let mut running: BTreeMap<JobId, Running> = BTreeMap::new();
    let mut used: BTreeMap<HostId, u64> = hosts.iter().map(|on| (on.clone(), 0)).collect();
    let mut window: BTreeMap<HostId, u64> = hosts.iter().map(|on| (on.clone(), 0)).collect();
    let mut shown = Wave::default();
    let first_s = NOW_MS / 1000;
    let mut seq = 1;
    for on in &hosts {
        engine.heard(on, Some(&reading(seq, 0)), at(NOW_MS - READ_EVERY_S * 1000));
    }
    for now_s in first_s..first_s + HORIZON_S {
        let now_ms = now_s * 1000;
        let ended: Vec<JobId> = running
            .iter()
            .filter(|(_, job)| now_s - job.start_s >= RUN_S)
            .map(|(id, _)| id.clone())
            .collect();
        for id in ended {
            running.remove(&id);
            engine.book.live.remove(&id);
            engine.job_failed(&id);
        }
        if queue.is_empty() & running.is_empty() {
            shown.done_s = Some(now_s - first_s);
            break;
        }
        if (now_s - first_s).is_multiple_of(READ_EVERY_S) {
            seq += 1;
            for on in &hosts {
                let busy = used.get_mut(on).unwrap();
                *busy += window[on] / READ_EVERY_S;
                window.insert(on.clone(), 0);
                engine.heard(on, Some(&reading(seq, *busy)), at(now_ms));
            }
        }
        if (now_s - first_s).is_multiple_of(PASS_EVERY_S) {
            for on in &hosts {
                engine.heard(on, None, at(now_ms));
            }
            let (decided, _) = engine.walk_jobs(&queue, &open, at(now_ms));
            let refused = engine.take_refused();
            let memory = hosts
                .iter()
                .map(|on| refused.count(on, RefusalKind::MemoryCurve));
            shown.memory_refused += memory.sum::<u64>();
            for (id, on, booked, _) in decided {
                let (record, class) = &records[&id];
                let class = *class;
                started(&mut engine, (&id, record), &on, booked, now_ms);
                shown.booked.push(booked);
                *shown.placed.entry(on.clone()).or_default() += 1;
                let start_s = now_s;
                running.insert(id, Running { class, on, start_s });
            }
            queue.retain(|job| !running.contains_key(&job.id));
            for on in &hosts {
                let ahead = (0..128).map(|s| load_at(&running, on, now_s + s));
                let fullest = ahead.max().unwrap_or(0);
                let predicted = shown.predicted.entry(on.clone()).or_default();
                *predicted = (*predicted).max(fullest);
            }
        }
        for on in &hosts {
            let uses = load_at(&running, on, now_s);
            let simulated = shown.simulated.entry(on.clone()).or_default();
            *simulated = (*simulated).max(uses);
            *window.get_mut(on).unwrap() += uses;
        }
    }
    shown
}

/// Asserts the wave: 30 compiles of a thread on every core, queued at once over five hosts of 88
/// cores, placed a pass every 2 s while each host reads its load every 5 s. At the default slack
/// no host's compiles, by the series their classes learned, add up to more than its 96 800 m at
/// any second of the next 128 s after any pass (the predicted load), and none uses more than that
/// in any second (the simulated load): no two bursts meet on a host. Every compile is placed and
/// has ended within the horizon, and the curve still packs: some host holds two compiles at once
/// whose bursts fall apart (one compile's 88 cores and another's single core, above 88 000 m).
/// Every placement is stored with its class's flat number (a quarter of the host, 22 000 m) and
/// its memory booking, and none is refused for its memory: only the CPU curve changed. Catches a
/// curve held below what its class's runs use (held to a quarter of the host, each compile books
/// 22 000 m at its burst, a host takes compiles whose bursts meet, and it is asked for 176 000 m
/// or more).
#[test]
fn a_wave_of_compiles_on_every_core_never_puts_a_host_over_its_cores() {
    let shown = wave(100);
    assert!(shown.done_s.is_some(), "{shown:?}");
    let placed: usize = shown.placed.values().sum();
    assert_eq!(placed, WAVE);
    for on in HOSTS.map(host) {
        let predicted = shown.predicted[&on];
        let simulated = shown.simulated[&on];
        assert!(predicted <= LIMIT, "{on}: predicted {predicted}");
        assert!(simulated <= LIMIT, "{on}: simulated {simulated}");
    }
    let fullest = shown.simulated.values().copied().max().unwrap_or(0);
    assert!(
        fullest > CORES,
        "no host held two compiles at once: {fullest}"
    );
    assert_eq!(shown.memory_refused, 0);
    let flat = shown.booked.iter().all(|booked| match booked {
        Booked::Shape { cpu_millis, .. } => *cpu_millis == 22_000,
        Booked::WholeHost => false,
    });
    assert!(flat, "{:?}", shown.booked);
}

/// Each of `names` running a compile of `compile-early` 10 s old (in its burst: the class's
/// curve charges it 88 000 m for the next 20 s), both classes taught.
fn bursting(slack_permille: u32, names: &[&str], tables: &Tables) -> Engine {
    let mut engine = engine_in(slack(slack_permille), CurveSettings::default(), names);
    for class in ["compile-early", "compile-late"] {
        teach(engine.sizes(), tables, (class, 24), &series(class));
    }
    let early = queued_of(tables, "model", "compile-early");
    for name in names {
        let running = (&format!("{name}-running")[..], 22_000);
        live(&mut engine, name, running, (Some(&early), Some(10_000)));
    }
    engine
}

/// Asserts that a job that names a tenth of a core places beside a compile in its burst where the
/// slack leaves room, and only where some host has room. At the default slack host `a`, its
/// compile charged 88 000 m, takes the job (88 100 m of 96 800 m). At a slack of 1.0 the job is
/// refused on `a` as `cpu-curve` with 88 000 m counted, 100 m new and the 88 000 m limit (the
/// boundary: the compile's burst fills every core), and placed on host `b`, which runs nothing.
/// Catches a CPU curve that refuses a host for the compile's size rather than for what its slots
/// leave, and one that lets a job past the cores at a slack of 1.0.
#[test]
fn a_tenth_of_a_core_places_beside_a_compiles_burst_where_the_slack_leaves_room() {
    let needs = Needs::Shape(Resources::new(100, MIB, 0, None).unwrap());
    let tables = Tables::new();
    let mut engine = bursting(100, &["a"], &tables);
    let small = tables.submit_with("small", needs.clone(), 600);
    let queued = std::slice::from_ref(&small);
    let (placed, _) = walk(&mut engine, queued, (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(small.id.clone(), host("a"))]));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!(table.load(0), CORES + 100);

    let tables = Tables::new();
    let mut engine = bursting(0, &["a"], &tables);
    let small = tables.submit_with("small", needs.clone(), 600);
    let queued = std::slice::from_ref(&small);
    let (placed, _) = walk(&mut engine, queued, (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    assert_eq!(refused, Some(("small".to_owned(), CORES, 100, CORES)));

    let tables = Tables::new();
    let mut engine = bursting(0, &["a"], &tables);
    engine.host_up(&host("b"), &super::tests::shape(), at(0));
    let small = tables.submit_with("small", needs, 600);
    let queued = std::slice::from_ref(&small);
    let (placed, _) = walk(&mut engine, queued, (&["a", "b"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(small.id.clone(), host("b"))]));
}

/// Asserts the wave at a CPU slack of 1.0, where the limit is the host's cores: no host's
/// compiles, by the series their classes learned, add up to more than its 88 000 m at any second
/// of the next 128 s after any pass, and none uses more than that in any second, while every
/// compile is still placed and has ended within the horizon. Each running compile is charged its
/// class's curve at its own age and each queued one is tested by its curve from age 0 at every
/// slot, the last standing for every second from 128 s on. Catches a curve held below what its
/// class's runs use, and a test of fewer slots than the curve has (a burst that falls past them
/// would meet another).
#[test]
fn at_a_slack_of_one_the_wave_never_puts_a_hosts_summed_curve_over_its_cores() {
    let shown = wave(0);
    assert!(shown.done_s.is_some(), "{shown:?}");
    let placed: usize = shown.placed.values().sum();
    assert_eq!(placed, WAVE);
    for on in HOSTS.map(host) {
        let predicted = shown.predicted[&on];
        let simulated = shown.simulated[&on];
        assert!(predicted <= CORES, "{on}: predicted {predicted}");
        assert!(simulated <= CORES, "{on}: simulated {simulated}");
    }
}
