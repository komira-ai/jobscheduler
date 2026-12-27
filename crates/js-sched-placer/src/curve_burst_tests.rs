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

/// The limit of a curve host of the tests: its cores.
const LIMIT: u64 = CORES;

/// A host `a` of three jobs of no class, a minute old, and four that started `fresh_ms` before
/// [`NOW_MS`], each booked flat at 10 000 m (70 000 m in all, predicted for 62 s), all held
/// since before the reading at `NOW_MS - 5 s` (idle) and the one at `NOW_MS`, which reads 80 000 m
/// busy: the newest reading's window opened at `NOW_MS - 5 s`.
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

/// Asserts that a job that started after the newest reading's window opened is subtracted from
/// the reading by the share of the window it ran. Seven jobs booked flat at 10 000 m each (70 000
/// m, charged for their life) under a reading of 80 000 m: when four of them started a second before
/// the reading, inside its 5 s window, the reading holds the use of the three that ran it whole
/// (30 000 m) and a fifth of each of the four (2000 m each), 38 000 m, so 42 000 m is above what it
/// holds and the sum is 112 000 m now, 101 920 m at 2 s (70 000 m and 42 000 m faded to 760
/// thousandths), 90 160 m at 6 s, 76 300 m at 20 s, 70 840 m at 60 s and 70 000 m from 62 s, where the
/// correction is gone and the jobs are still charged; a job that names 8000 m is refused as `cpu-curve` with 112 000 m counted at offset 0
/// and the correction of +42 000 m. When the four started when the window opened (5 s before the
/// reading, the boundary) or before it (6 s), the reading holds all seven, 10 000 m is above their
/// terms, the sum is 80 000 m now, 77 600 m at 2 s, 74 800 m at 6 s, 71 500 m at 20 s, 70 200 m at 60 s
/// and 70 000 m from 62 s, and the job of 8000 m fills the host to its 88 000 m and is placed. A reading
/// that subtracted every started job whole would show the four jobs a second old as 40 000 m of
/// it, and place the job on a host whose newest jobs no reading showed yet. Catches a reading
/// netted against the jobs that started inside or after its window as if it held them whole.
#[test]
fn jobs_that_started_after_the_newest_window_opened_are_subtracted_by_their_share() {
    let cases = [
        (
            1_000,
            (42_000, 112_000),
            [112_000, 101_920, 90_160, 76_300, 70_840, 70_000],
        ),
        (
            5_000,
            (10_000, 80_000),
            [80_000, 77_600, 74_800, 71_500, 70_200, 70_000],
        ),
        (
            6_000,
            (10_000, 80_000),
            [80_000, 77_600, 74_800, 71_500, 70_200, 70_000],
        ),
    ];
    for (fresh_ms, (correction, counted_now), loads) in cases {
        let mut engine = read_after_starts(fresh_ms);
        walk(&mut engine, &[], (&["a"], NOW_MS));
        let table = engine.book.tables[&host("a")].clone();
        let offsets = [0, 2_000, 6_000, 20_000, 60_000, 62_000];
        let found: Vec<u64> = offsets.iter().map(|at| table.total_at(*at)).collect();
        assert_eq!(found, loads, "{fresh_ms}");
        assert_eq!(table.correction_at(0), correction, "{fresh_ms}");

        let tables = Tables::new();
        let mut engine = read_after_starts(fresh_ms);
        let needs = Needs::Shape(Resources::new(8_000, MIB, 0, None).unwrap());
        let job = tables.submit_with("named", needs, 600);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        let fits = counted_now == 80_000;
        assert_eq!(placed.contains_key(&job.id), fits, "{fresh_ms}");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!fits).then(|| ("named".to_owned(), counted_now, 8_000, LIMIT));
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

/// What the burst showed: per host, the most its sum reached at any offset after any pass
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
        memory_key: None,
        mean_keys: None,
        started_ms: Some(start_ms),
        ended: None,
        cpu_keys: Some(JobSizes::mean_keys_of(record)),
    };
    engine.book.live.insert(job.clone(), held);
}

/// Holds on `on` a job of nothing that started a minute before [`NOW_MS`]: it books no CPU or
/// memory and has no class, so it is charged 0 for its life, and it ran in every reading of the
/// host after it, which therefore counts in full as the host's use beyond its jobs.
pub(super) fn keeper(engine: &mut Engine, on: &str) {
    let name = format!("keeper-{on}");
    let mut bits = [0u8; 16];
    let bytes = name.as_bytes();
    bits[..bytes.len().min(16)].copy_from_slice(&bytes[..bytes.len().min(16)]);
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: host(on),
        flat_millis: 0,
        memory_bytes: 0,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - 60_000),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(JobId::parse(&name).unwrap(), held);
}

/// Places a burst of [`BURST`] jobs of a class that uses four cores for [`RUN_S`] seconds (taught
/// so: its curve is what its jobs use) over the [`HOSTS`], at a CPU slack of `slack_permille` above 1.0,
/// second by second from [`NOW_MS`]: each second the jobs that ran their time end, every
/// [`READ_EVERY_S`] seconds each host reads what it demanded over the window before (as the demand
/// figure counts it, busy cores and the CPU that waited for them, so above the cores when the
/// host is), then one pass walks the queue and each job it places starts at once, and each host
/// uses its jobs' CPU and [`BESIDE_MILLIS`] beside them, from before the burst on. Each host holds
/// a job of nothing from before the first reading ([`keeper`]), so a job ran in every reading and
/// the use beside the jobs counts in full, as it does on a host that has been running jobs.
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
    for on in HOSTS {
        keeper(&mut engine, on);
    }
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
            let charges = engine.book.tables[on].peak().total;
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
/// load every 5 s. At either CPU slack (1.0 and the default 1.1, which a curve host does not apply)
/// no host's sum, with the 40 000 m beside the jobs the reading adds, reaches more than its 88 000
/// m at any offset after any pass (the predicted load) and no host uses more than its 88 000 m in
/// any second (the simulated load); each host holds a job of nothing that ran in every reading
/// ([`keeper`]), so the 40 000 m beside the jobs counts in full from the first pass. Every job is
/// placed and has ended within the horizon, and the hosts are filled: the fullest second of the
/// fullest host comes within one job's four cores of the limit. Catches a pass that does not count
/// the jobs it or the passes before it placed since the newest reading (each pass between two
/// readings then places jobs into room the reading's excess over the older jobs holds, and a host
/// takes jobs past its cores), and a rule that keeps hosts well short of full.
#[test]
fn a_burst_of_short_jobs_over_five_hosts_keeps_every_host_within_its_cores() {
    for (slack_permille, limit) in [(0, CORES), (100, CORES)] {
        let shown = burst(slack_permille);
        assert!(shown.done_s.is_some(), "{slack_permille}: {shown:?}");
        let placed: usize = shown.placed.values().sum();
        assert_eq!(placed, BURST, "{slack_permille}");
        for on in HOSTS.map(host) {
            let predicted = shown.predicted[&on];
            let simulated = shown.simulated[&on];
            assert!(
                predicted <= limit,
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
