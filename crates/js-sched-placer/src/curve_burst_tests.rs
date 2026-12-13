//! What the reading nets on a host whose jobs start between two readings, and a burst of short
//! jobs placed over five hosts pass after pass while their readings come every 5 s. Hosts of 88
//! cores, walked at farm times the test sets.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, JobId, JobRecord, Needs};
use js_sched::{LoadConfig, RefusalKind};
use js_types::{HostId, Resources};

use super::LiveJob;
use super::tests::{NOW_MS, engine_in, live, mode, reading, refusal, walk};
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, host};
use crate::engine::{Engine, Settings};
use crate::sizes::curve_rig::{busy_until, queued_of, teach};
use crate::sizes::{Curves, JobSizes};

const MIB: u64 = 1 << 20;

/// The cores of a host of the tests, in millicores.
const CORES: u64 = 88_000;

/// The cores of a host of the tests times the default slack: 96 800 m.
const LIMIT: u64 = 96_800;

/// A host `a` of three jobs of no class, a minute old, and four that started `fresh_ms` before
/// [`NOW_MS`], each booked flat at 10 000 m (70 000 m in all, charged at every slot), all held
/// since before the reading at `NOW_MS - 5 s` (idle) and the one at `NOW_MS`, which reads 80 000 m
/// busy: the newest reading covers all seven leases, and its window opened at `NOW_MS - 5 s`.
fn read_after_starts(fresh_ms: u64) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    for at in 0..3 {
        let job = (&format!("old-{at}")[..], 10_000);
        live(&mut engine, "a", job, (None, Some(60_000)));
    }
    for at in 0..4 {
        let job = (&format!("new-{at}")[..], 10_000);
        live(&mut engine, "a", job, (None, Some(fresh_ms)));
    }
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 80_000)), at(NOW_MS));
    engine
}

/// Asserts that a job that started after the newest reading's window opened is charged in full
/// beside the reading, not netted from it. Seven jobs booked flat at 10 000 m each (70 000 m)
/// under a reading of 80 000 m: when four of them started a second before the reading, inside its
/// window, the reading holds the use of the three that ran it whole (30 000 m) and only part of
/// theirs, so 50 000 m is above the charges it covers and the load is 120 000 m at slot 0, 108 000
/// m at slot 1 (70 000 m and 50 000 m faded to 760 thousandths), 94 000 m at slot 3, 77 500 m at
/// slot 10, 71 000 m at slot 30 and the jobs' 70 000 m from slot 31 on; a job that names 16 800 m
/// is refused as `cpu-curve` at slot 0 with 120 000 m counted. When the four started when the
/// window opened (5 s before the reading, the boundary) or before it (6 s), the reading holds all
/// seven, 10 000 m is above their charges, the load is 80 000 m at slot 0 and the job of 16 800 m
/// fills the host to its 96 800 m and is placed. The rule before netted every started job from the
/// reading: four jobs a second old were 40 000 m of it, the load was 80 000 m at slot 0 and the
/// job of 16 800 m was placed on a host whose newest jobs no reading showed yet. Catches a reading
/// netted against the charges of jobs that started inside or after its window, which hides them
/// from every pass until the next reading.
#[test]
fn jobs_that_started_after_the_newest_window_opened_are_charged_beside_the_reading() {
    let cases = [
        (
            1_000,
            (30_000, 50_000),
            [120_000, 108_000, 94_000, 77_500, 71_000, 70_000],
        ),
        (
            5_000,
            (70_000, 10_000),
            [80_000, 77_600, 74_800, 71_500, 70_200, 70_000],
        ),
        (
            6_000,
            (70_000, 10_000),
            [80_000, 77_600, 74_800, 71_500, 70_200, 70_000],
        ),
    ];
    for (fresh_ms, (seen, above), loads) in cases {
        let mut engine = read_after_starts(fresh_ms);
        walk(&mut engine, &[], (&["a"], NOW_MS));
        let table = engine.book.tables[&host("a")].clone();
        assert_eq!(
            (table.booked, table.above, table.below),
            (0, above, 0),
            "{fresh_ms}"
        );
        assert_eq!(
            (table.seen[0], table.charges[0]),
            (seen, 70_000),
            "{fresh_ms}"
        );
        let slots = [0usize, 1, 3, 10, 30, 31];
        let found: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
        assert_eq!(found, loads, "{fresh_ms}");

        let tables = Tables::new();
        let mut engine = read_after_starts(fresh_ms);
        let needs = Needs::Shape(Resources::new(16_800, MIB, 0, None).unwrap());
        let job = tables.submit_with("named", needs, 600);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        let fits = loads[0] == 80_000;
        assert_eq!(placed.contains_key(&job.id), fits, "{fresh_ms}");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!fits).then(|| ("named".to_owned(), loads[0], 16_800, LIMIT));
        assert_eq!(refused, counted, "{fresh_ms}");
    }
}

/// The hosts of the burst.
const HOSTS: [&str; 5] = ["a", "b", "c", "d", "e"];

/// The jobs of the burst.
const BURST: usize = 200;

/// How long a job of the burst runs, in seconds: four cores all the while.
const RUN_S: u64 = 30;

/// What a job of the burst uses while it runs, in millicores.
const JOB_MILLIS: u64 = 4_000;

/// What each host uses beside its jobs, in millicores: work no job accounts for (the agent, the
/// host's own services, what ended jobs leave behind), which only the reading shows. Below half
/// the cores, so a host holding no job does not read as implausibly busy.
const BESIDE_MILLIS: u64 = 40_000;

/// Seconds between two readings of a host.
const READ_EVERY_S: u64 = 5;

/// The most seconds the burst is given to place and run every job.
const HORIZON_S: u64 = 600;

/// What the burst showed: per host, the most its jobs' curves booked at any slot after any pass
/// (the predicted load), the most it used in any second (the simulated load), and the jobs placed
/// on it; and the second the last job ended, when all ended.
#[derive(Debug, Default)]
struct Burst {
    predicted: BTreeMap<HostId, u64>,
    simulated: BTreeMap<HostId, u64>,
    placed: BTreeMap<HostId, usize>,
    done_s: Option<u64>,
}

/// The settings of the curve mode with a CPU slack of `slack_permille` thousandths of the cores
/// above them (0: 1.0x, 100: 1.1x).
pub(super) fn slack(slack_permille: u32) -> Settings {
    let load = LoadConfig {
        s_cpu_permille: slack_permille,
        ..LoadConfig::default()
    };
    Settings {
        load,
        ..mode(Curves::On)
    }
}

/// Holds `job` of `record`, placed on `on` with `booked` at `start_ms`, as the pass after its
/// placement reads it from the job table: of its class, started at once.
pub(super) fn started(
    engine: &mut Engine,
    (job, record): (&JobId, &JobRecord),
    on: &HostId,
    booked: Booked,
    start_ms: u64,
) {
    let Booked::Shape {
        cpu_millis,
        memory_bytes,
        ..
    } = booked
    else {
        panic!("a job of the burst books a share");
    };
    let mut bits = [0u8; 16];
    let bytes = job.as_str().as_bytes();
    bits[..bytes.len()].copy_from_slice(bytes);
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: on.clone(),
        flat_millis: cpu_millis,
        memory_bytes,
        key: Some(JobSizes::key_of(record)),
        kind: None,
        memory_key: None,
        memory_class: None,
        mean_keys: None,
        started_ms: Some(start_ms),
    };
    engine.book.live.insert(job.clone(), held);
}

/// Places a burst of [`BURST`] jobs of a class that uses four cores for [`RUN_S`] seconds (taught
/// so: its curve is what its jobs use) over the [`HOSTS`], at a CPU slack of `slack_permille` above 1.0,
/// second by second from [`NOW_MS`]: each second the jobs that ran their time end, every
/// [`READ_EVERY_S`] seconds each host reads what it demanded over the window before (as the demand
/// figure counts it, busy cores and the CPU that waited for them, so above the cores when the
/// host is), then one pass walks the queue and each job it places starts at once, and each host
/// uses its jobs' CPU and [`BESIDE_MILLIS`] beside them, from before the burst on.
fn burst(slack_permille: u32) -> Burst {
    let tables = Tables::new();
    let mut engine = engine_in(slack(slack_permille), CurveSettings::default(), &HOSTS);
    teach(
        engine.sizes(),
        &tables,
        ("short", 24),
        &busy_until(RUN_S as usize, 64, RUN_S as usize),
    );
    let mut queue: Vec<JobRecord> = (0..BURST)
        .map(|at| queued_of(&tables, &format!("burst-{at:03}"), "short"))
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
    let mut running: BTreeMap<JobId, (HostId, u64)> = BTreeMap::new();
    let mut used: BTreeMap<HostId, u64> = hosts.iter().map(|on| (on.clone(), 0)).collect();
    // The window before the burst: each host used what it uses beside its jobs.
    let beside = BESIDE_MILLIS * READ_EVERY_S;
    let mut window: BTreeMap<HostId, u64> = hosts.iter().map(|on| (on.clone(), beside)).collect();
    let mut shown = Burst::default();
    let first_s = NOW_MS / 1000;
    let mut seq = 1;
    for on in &hosts {
        engine.heard(on, Some(&reading(seq, 0)), at(NOW_MS - READ_EVERY_S * 1000));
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
            seq += 1;
            for on in &hosts {
                let busy = used.get_mut(on).unwrap();
                *busy += window[on] / READ_EVERY_S;
                window.insert(on.clone(), 0);
                engine.heard(on, Some(&reading(seq, *busy)), at(now_ms));
            }
        }
        for on in &hosts {
            engine.heard(on, None, at(now_ms));
        }
        let (decided, _) = engine.walk_jobs(&queue, &open, at(now_ms));
        for (job, on, booked, _) in decided {
            started(&mut engine, (&job, &records[&job]), &on, booked, now_ms);
            *shown.placed.entry(on.clone()).or_default() += 1;
            running.insert(job, (on, now_s));
        }
        queue.retain(|job| !running.contains_key(&job.id));
        for on in &hosts {
            let charges = engine.book.tables[on]
                .charges
                .iter()
                .copied()
                .max()
                .unwrap_or(0);
            let jobs = running.values().filter(|(at, _)| at == on).count() as u64;
            let uses = BESIDE_MILLIS + jobs * JOB_MILLIS;
            let predicted = shown.predicted.entry(on.clone()).or_default();
            *predicted = (*predicted).max(charges);
            let simulated = shown.simulated.entry(on.clone()).or_default();
            *simulated = (*simulated).max(uses);
            *window.get_mut(on).unwrap() += uses;
        }
    }
    shown
}

/// Asserts the burst: 200 jobs of four cores, queued at once over five hosts of 88 cores that each
/// use 40 000 m beside their jobs, placed pass after pass a second apart while each host reads its
/// load every 5 s. At a slack of 1.0 no host's jobs' curves, with the 40 000 m beside them, book
/// more than its 88 000 m at any slot after any pass (the predicted load) and no host uses more
/// than its 88 000 m in any second (the simulated load); at the default 1.1, none more than its
/// 96 800 m. Every job is placed and has ended within the horizon, and the hosts are filled: the
/// fullest second of the fullest host comes within one job's four cores of the limit. Catches a
/// pass that does not count the jobs it or the passes before it placed since the newest reading
/// (each pass between two readings then places jobs into room the reading's excess over the older
/// jobs holds, and a host takes jobs past its cores), and a rule that keeps hosts well short of
/// full.
#[test]
fn a_burst_of_short_jobs_over_five_hosts_keeps_every_host_within_its_cores() {
    for (slack_permille, limit) in [(0, CORES), (100, LIMIT)] {
        let shown = burst(slack_permille);
        assert!(shown.done_s.is_some(), "{slack_permille}: {shown:?}");
        let placed: usize = shown.placed.values().sum();
        assert_eq!(placed, BURST, "{slack_permille}");
        for on in HOSTS.map(host) {
            let predicted = shown.predicted[&on];
            let simulated = shown.simulated[&on];
            assert!(
                predicted + BESIDE_MILLIS <= limit,
                "{slack_permille} {on}: predicted {predicted}"
            );
            assert!(
                simulated <= limit,
                "{slack_permille} {on}: simulated {simulated}"
            );
        }
        let fullest = shown.simulated.values().copied().max().unwrap_or(0);
        assert!(fullest + JOB_MILLIS > limit, "{slack_permille}: {fullest}");
    }
}
