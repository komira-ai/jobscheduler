//! What the engine decides under `--placement-curves on` ([`Engine::by_curve`] and the tables
//! under it): hosts of 88 cores (88 000 m, the limit of a curve host) whose live jobs are summed
//! by the classes' curves at their own ages, walked at a farm time the test sets. A class `early`
//! bursts to 22 cores (a quarter of the host) from its 20th second for 4 s, `late` from its 60th,
//! and idles at a quarter core otherwise, over runs of 140 s read at 2 s a point; each is taught
//! 24 runs, which is what it takes to pass the checks.

use std::collections::BTreeMap;

use js_agent_wire::{NetworkCeiling, PortRange};
use js_jobs::{
    AllocationId, Booked, Capacity, DeclaredPort, JobId, JobRecord, JobSpec, NetworkPolicy,
};
use js_sched::{LoadConfig, RefusalKind};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, JobNetwork, Resources, Shape};

use super::{LiveJob, leaves_cpu, leaves_memory};
use crate::curves::{CurveHosts, CurveSettings};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{
    burst_at, busy_until, queued_of, run_booking, teach, without_series,
};

#[path = "curve_idle_cores_tests.rs"]
mod idle_cores;
#[path = "curve_oldest_tests.rs"]
mod oldest;
#[path = "curve_own_short_tests.rs"]
mod own_short;
#[path = "curve_own_use_tests.rs"]
mod own_use;
#[path = "recorder_cpu_tests.rs"]
mod recorder;
#[path = "curve_room_sum_tests.rs"]
mod sum;
#[path = "curve_target_tests.rs"]
mod target;
/// The farm time of the walks, in milliseconds.
pub(super) const NOW_MS: u64 = 5_000_000;

pub(super) const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The cores a host of the tests has, the limit of a curve host: 88 000 m.
pub(super) const LIMIT: u64 = 88_000;

/// A host of 88 cores and 256 GiB.
pub(super) fn shape() -> Shape {
    capped_shape(88_000, 256 * GIB)
}

/// An engine in mode `curves` that books by curve as `curve` says, over the hosts `names`.
pub(super) fn engine_in(settings: Settings, curve: CurveSettings, names: &[&str]) -> Engine {
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(curve);
    for name in names {
        engine.host_up(&host(name), &shape(), at(0));
    }
    engine
}

/// The settings of mode `curves`.
pub(super) fn mode(curves: Curves) -> Settings {
    Settings {
        curves,
        ..Settings::default()
    }
}

/// Teaches the engine's history the classes `early` and `late` (24 runs each).
pub(super) fn teach_bursts(engine: &mut Engine, tables: &Tables) {
    teach(
        engine.sizes(),
        tables,
        ("early", 24),
        &burst_at(20, 352, 140),
    );
    teach(
        engine.sizes(),
        tables,
        ("late", 24),
        &burst_at(60, 352, 140),
    );
}

/// The live allocation `name` of `flat` millicores on `on`, as the pass holds it: of the class of
/// `class` (`None`: its record is not read) and `age_ms` old at [`NOW_MS`] (`None`: not started).
pub(super) fn live(
    engine: &mut Engine,
    on: &str,
    (name, flat): (&str, u64),
    (class, age_ms): (Option<&JobRecord>, Option<u64>),
) {
    let (job, on) = (JobId::parse(name).unwrap(), host(on));
    let booked = Booked::Shape {
        cpu_millis: flat,
        memory_bytes: 64 * MIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let mut bits = [0u8; 16];
    let bytes = name.as_bytes();
    bits[..bytes.len().min(16)].copy_from_slice(&bytes[..bytes.len().min(16)]);
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: on,
        flat_millis: flat,
        memory_bytes: 64 * MIB,
        memory_key: None,
        mean_keys: None,
        started_ms: age_ms.map(|age| NOW_MS - age),
        ended: None,
        cpu_keys: class.map(crate::sizes::JobSizes::mean_keys_of),
    };
    engine.book.live.insert(job, held);
}

/// A job on `on` that books nothing and holds host port `port`, so a job that declares the port
/// has no room on `on` while it runs.
pub(super) fn port_held(engine: &mut Engine, on: &str, port: u16) {
    let job = JobId::parse(&format!("port-{port}-{on}")).unwrap();
    let booked = Booked::Shape {
        cpu_millis: 0,
        memory_bytes: 0,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &host(on), booked, vec![port], false);
}

/// `spec`, declaring host port `port` (the open network a host port is forwarded on).
pub(super) fn declaring(mut spec: JobSpec, port: u16) -> JobSpec {
    spec.network = NetworkPolicy::Open;
    spec.ports = vec![DeclaredPort {
        host: port,
        container: port,
    }];
    spec
}

/// A host as the walk offers it with `capacity`, whose ceiling forwards host port `port` on the
/// open network, so a job of [`declaring`] that port may run there.
pub(super) fn forwarding(port: u16, capacity: Option<Capacity>) -> OpenHost {
    let ceiling = NetworkCeiling {
        level: JobNetwork::Open,
        ports: PortRange::new(port, port).into_iter().collect(),
    };
    OpenHost {
        ceiling,
        capacity,
        ..OpenHost::default()
    }
}

/// A reading numbered `seq` of a host that has used `used` millicore-windows since its agent
/// started (the difference of two readings is the cores busy over their window, in millicores).
pub(super) fn reading(seq: u64, used: u64) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        cpu_usage_usec: used * 5_000,
        memory_working_set_bytes: GIB,
        ..NodeLoad::default()
    }
}

/// Walks `queued` over the hosts `names`, all open and each heard from at `now_ms` first: where
/// each job was placed and the jobs that were not, with whether a host could run them.
pub(super) fn walk(
    engine: &mut Engine,
    queued: &[JobRecord],
    (names, now_ms): (&[&str], u64),
) -> (BTreeMap<JobId, HostId>, Vec<(JobId, bool)>) {
    for name in names {
        engine.heard(&host(name), None, at(now_ms));
    }
    let open = names
        .iter()
        .map(|name| (host(name), OpenHost::default()))
        .collect();
    let (decided, waiting) = engine.walk_jobs(queued, &open, at(now_ms));
    let placed = decided.into_iter().map(|(job, host, _, _)| (job, host));
    (placed.collect(), waiting)
}

/// The refusal of `kind` the last walk booked for `on`: the job, what the host counted, what the
/// job added and the limit.
pub(super) fn refusal(
    engine: &mut Engine,
    on: &str,
    kind: RefusalKind,
) -> Option<(String, u64, u64, u64)> {
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host(on), kind)?;
    Some((job.to_string(), figures.counted, figures.new, figures.limit))
}

/// Each host of `names`, with three running jobs of 20 000 m with no class (60 000 m) and a job
/// of `early` a second old; `early` and `late` taught. A job of either, flat, is 1000 m.
pub(super) fn bursts(
    settings: Settings,
    curve: CurveSettings,
    names: &[&str],
    tables: &Tables,
) -> Engine {
    let mut engine = engine_in(settings, curve, names);
    teach_bursts(&mut engine, tables);
    let early = queued_of(tables, "model", "early");
    for name in names {
        for at in 0..3 {
            let fill = (&format!("{name}-fill-{at}")[..], 20_000);
            live(&mut engine, name, fill, (None, Some(60_000)));
        }
        let running = (&format!("{name}-running")[..], 1_000);
        live(&mut engine, name, running, (Some(&early), Some(1_000)));
    }
    engine
}

/// Asserts the packing rule: on a host with 60 000 m of jobs and a job of `early` a second old
/// (whose burst of 22 cores comes at 20 s), a second job of `early` is refused as `cpu-curve`
/// (its burst would meet the other's at 20 s: 82 000 m counted, 22 000 m new, over the 88 000 m
/// limit, the offset of the refusal 20 000 ms) and takes no host, while a job of `late` (whose burst comes at 60 s) is placed;
/// and the flat numbers would take both (the same host in shadow places the job of `early`:
/// 62 000 m of flat bookings with it). The first point over is the one the figures name, with the
/// offset at which the sum is largest over it. Catches a packing that sums flat numbers, a refusal
/// at the wrong point or with another kind, and bursts of one class that are not kept apart.
#[test]
fn a_host_refuses_a_second_job_whose_burst_would_meet_the_first_and_takes_one_whose_burst_is_later()
{
    let tables = Tables::new();
    let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
    let early = queued_of(&tables, "new-early", "early");
    let (placed, waiting) = walk(&mut engine, &[early], (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    assert_eq!(waiting, vec![(JobId::parse("new-early").unwrap(), true)]);
    let refused = engine.take_refused();
    let (_, figures) = refused.latest(&host("a"), RefusalKind::CpuCurve).unwrap();
    assert_eq!(
        (figures.counted, figures.new, figures.limit),
        (82_000, 22_000, LIMIT)
    );
    let terms = figures.terms.as_ref().unwrap();
    assert_eq!((terms.offset_ms, terms.correction), (20_000, 0));
    assert_eq!(engine.curve_view().unwrap().host_peaks[&host("a")], 82_000);

    let late = queued_of(&tables, "new-late", "late");
    let (placed, waiting) = walk(&mut engine, &[late], (&["a"], NOW_MS));
    assert_eq!(
        placed,
        BTreeMap::from([(JobId::parse("new-late").unwrap(), host("a"))])
    );
    assert_eq!(waiting, Vec::new());
    assert_eq!(
        engine
            .take_refused()
            .count(&host("a"), RefusalKind::CpuCurve),
        0
    );
    assert_eq!(engine.curve_view().unwrap().host_peaks[&host("a")], 82_250);

    for curves in [Curves::Off, Curves::Shadow] {
        let tables = Tables::new();
        let mut flat = bursts(mode(curves), CurveSettings::default(), &["a"], &tables);
        let early = queued_of(&tables, "flat-early", "early");
        let (placed, _) = walk(&mut flat, std::slice::from_ref(&early), (&["a"], NOW_MS));
        assert_eq!(
            placed,
            BTreeMap::from([(early.id, host("a"))]),
            "{curves:?}"
        );
    }
}

/// Asserts the canary: with the curve hosts naming `a` alone, `a` refuses a job of `early` by its
/// curve (`cpu-curve`, 82 000 m counted) and `b`, identical to it, judges the job as today (its
/// flat 1000 m beside 63 000 m of jobs) and takes it, with no `cpu-curve` refusal of its own.
/// Catches a curve rule applied to a host the settings do not name.
#[test]
fn only_the_hosts_the_settings_name_are_judged_by_curve() {
    let tables = Tables::new();
    let curve = CurveSettings {
        hosts: CurveHosts::new([host("a")].into_iter().collect()),
        ..CurveSettings::default()
    };
    let mut engine = bursts(mode(Curves::On), curve, &["a", "b"], &tables);
    let early = queued_of(&tables, "new-early", "early");
    let (placed, waiting) = walk(
        &mut engine,
        std::slice::from_ref(&early),
        (&["a", "b"], NOW_MS),
    );
    assert_eq!(placed, BTreeMap::from([(early.id, host("b"))]));
    assert_eq!(waiting, Vec::new());
    let figures = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    assert_eq!(
        figures,
        Some(("new-early".to_owned(), 82_000, 22_000, LIMIT))
    );
    assert_eq!(
        engine
            .take_refused()
            .count(&host("b"), RefusalKind::CpuCurve),
        0
    );
    let peaks = engine.curve_view().unwrap().host_peaks;
    assert_eq!(peaks.keys().collect::<Vec<_>>(), [&host("a")]);
}

/// A class `steady` that uses 4 cores for its first 100 s and a quarter core after, over runs of
/// 140 s: 3000 m flat, and a quarter core booked once a job is 100 s old.
pub(super) fn steady(engine: &mut Engine, tables: &Tables) -> JobRecord {
    teach(
        engine.sizes(),
        tables,
        ("steady", 24),
        &busy_until(100, 64, 140),
    );
    queued_of(tables, "model-steady", "steady")
}

/// Thirty-two jobs of `steady` of 3000 m each, 110 s old, on `names`.
pub(super) fn old_steady(engine: &mut Engine, names: &[&str], model: &JobRecord) {
    for name in names {
        for at in 0..32 {
            let job = (&format!("{name}-old-{at:02}")[..], 3_000);
            live(engine, name, job, (Some(model), Some(110_000)));
        }
    }
}

/// Asserts that the curve uses what a past burst frees: a host holding 32 jobs of `steady` of 3000
/// m (96 000 m flat) that are past their first 100 s (a quarter core each from their age 110 s to
/// the end of their class's runs at 140 s) takes
/// another of 3000 m, whose curve (4000 m for 100 s) fits at every point beside 8000 m, although the
/// flat numbers with it are 99 000 m, over the 96 800 m limit; in shadow the same host refuses it
/// by the scheduler's own `cpu` test, and a host the curve hosts do not name refuses it the same
/// way though the curve would fit. Catches a rule that keeps the flat sum beside the curve, and
/// one that judges by curve a host the settings leave out.
#[test]
fn a_job_whose_curve_fits_every_point_is_placed_past_the_flat_sum_on_a_curve_host() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    let model = steady(&mut engine, &tables);
    old_steady(&mut engine, &["a"], &model);
    let next = queued_of(&tables, "next", "steady");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&next), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(next.id.clone(), host("a"))]));
    assert_eq!(
        engine.curve_view().unwrap().host_peaks[&host("a")],
        8_000 + 4_000
    );

    let outside = CurveSettings {
        hosts: CurveHosts::new([host("z")].into_iter().collect()),
        ..CurveSettings::default()
    };
    for (settings, curve) in [
        (mode(Curves::Shadow), CurveSettings::default()),
        (mode(Curves::On), outside),
    ] {
        let tables = Tables::new();
        let mut engine = engine_in(settings, curve, &["a"]);
        let model = steady(&mut engine, &tables);
        old_steady(&mut engine, &["a"], &model);
        let next = queued_of(&tables, "next", "steady");
        let (placed, waiting) = walk(&mut engine, std::slice::from_ref(&next), (&["a"], NOW_MS));
        assert_eq!(placed, BTreeMap::new());
        assert_eq!(waiting, vec![(next.id, true)]);
        let refused = engine.take_refused();
        assert_eq!(refused.count(&host("a"), RefusalKind::Cpu), 1);
        assert_eq!(refused.count(&host("a"), RefusalKind::CpuCurve), 0);
    }
}

/// Asserts that check 4 gates nothing in the placer, on its boundary: a class whose last 16 runs
/// held 12 usable series (the burst class after 4 runs with none) is booked by its curve (a
/// second job of it is refused beside the running one: the bursts meet), and so is the same
/// class at 11 (a fifth run with none), where the gate booked it flat and placed the job on
/// 62 000 m of flat numbers. Catches a check 4 that still turns the class flat.
#[test]
fn a_class_with_11_usable_series_books_its_curve_as_with_12() {
    for (runs_without, placed) in [(4, false), (5, false)] {
        let tables = Tables::new();
        let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
        for at in 0..runs_without {
            let run = without_series(&tables, &format!("early-none-{at}"), "early");
            assert!(engine.sizes().observe(&run, run_booking()));
        }
        let early = queued_of(&tables, "new-early", "early");
        let (done, _) = walk(&mut engine, std::slice::from_ref(&early), (&["a"], NOW_MS));
        assert_eq!(
            done.contains_key(&early.id),
            placed,
            "{runs_without} runs with no series"
        );
    }
}

/// The lease `name` of `flat` millicores on `on` that no live job accounts for: what the
/// scheduler books beyond the jobs.
pub(super) fn leased(engine: &mut Engine, on: &str, (name, flat): (&str, u64)) {
    live(engine, on, (name, flat), (None, Some(60_000)));
    engine.book.live.remove(&JobId::parse(name).unwrap());
}

/// Asserts the limit of a curve host and of a host the scheduler judges: a curve host is held to its
/// cores (88 000 m) whatever the CPU slack says, at the default 1.1 and at 1.0, and the limit of a
/// host judged by the scheduler's own test ([`Engine::limit_of`]) is its cores times the slack
/// (96 800 m and 88 000 m). Catches a curve limit that applies the slack, and a slack setting
/// that stops reaching the hosts that are not judged by curve.
#[test]
fn the_limit_of_a_curve_host_is_its_cores_whatever_the_cpu_slack_says() {
    for (permille, slacked) in [(100, 96_800), (0, 88_000)] {
        let load = LoadConfig {
            s_cpu_permille: permille,
            ..LoadConfig::default()
        };
        let settings = Settings {
            load,
            ..mode(Curves::On)
        };
        let mut engine = engine_in(settings, CurveSettings::default(), &["a"]);
        let table = engine.table_of(&host("a"), at(NOW_MS));
        assert_eq!(table.limit(), 88_000, "slack {permille}");
        let worker = crate::map::worker(&host("a"));
        assert_eq!(
            engine.limit_of(&worker),
            (88_000, slacked),
            "slack {permille}"
        );
    }
}

/// Asserts the table of a host the scheduler does not know (a name no host registered under): no
/// cores (limit 0), no leases, a sum of 0 at every offset and no reading to correct it, and the
/// host's limits (0 and 0). Catches a table of an unknown host that borrows another host's cores or
/// reading, or one that fails the walk instead of being empty.
#[test]
fn the_table_of_a_host_the_scheduler_does_not_know_is_empty() {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    let ghost = host("ghost");
    let table = engine.table_of(&ghost, at(NOW_MS));
    assert_eq!(table.limit(), 0);
    assert_eq!(table.leases(), 0);
    assert_eq!(table.peak().total, 0);
    assert_eq!(table.projected(), vec![0; js_types::PREDICTION_SLOTS]);
    assert_eq!(engine.limit_of(&crate::map::worker(&ghost)), (0, 0));
}

/// A host `a` with 69 000 m of jobs placed and not started, each predicted for 62 s, and `early`
/// taught: a job of `early` (1000 m flat) fits flat (70 000 m of 96 800) and not by curve (91 000 m at
/// its burst, over the 88 000 m of the host's cores).
fn packed(tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, tables);
    for at in 0..3 {
        live(
            &mut engine,
            "a",
            (&format!("fill-{at}"), 23_000),
            (None, None),
        );
    }
    engine
}

/// Asserts that a job whose curve fits no host is tested by its curve at every walk, however long
/// it has waited: on the packed host, the job of `early` is placed by no walk at once, 29.999 s,
/// 30 s, 31 s or an hour later, and each walk refuses it as `cpu-curve` with its burst of 22 000 m
/// as its new figure (69 000 m counted, the limit the host's 88 000 m), never its flat 1000 m; a
/// walk after the running jobs left places it. Catches a job tested with its flat number after a
/// wait.
#[test]
fn a_job_whose_curve_fits_no_host_is_tested_by_its_curve_however_long_it_waits() {
    let tables = Tables::new();
    let mut engine = packed(&tables);
    let early = queued_of(&tables, "new-early", "early");
    let queued = std::slice::from_ref(&early);
    for waited in [0, 29_999, 30_000, 31_000, 3_600_000] {
        let (done, waiting) = walk(&mut engine, queued, (&["a"], NOW_MS + waited));
        assert_eq!(done, BTreeMap::new(), "after {waited} ms");
        assert_eq!(waiting, [(early.id.clone(), true)], "after {waited} ms");
        let figures = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let burst = Some(("new-early".to_owned(), 69_000, 22_000, LIMIT));
        assert_eq!(figures, burst, "after {waited} ms");
    }
    for at in 0..3 {
        let fill = JobId::parse(&format!("fill-{at}")).unwrap();
        engine.job_failed(&fill);
        engine.book.live.remove(&fill);
    }
    let (done, _) = walk(&mut engine, queued, (&["a"], NOW_MS + 3_601_000));
    assert_eq!(done, BTreeMap::from([(early.id.clone(), host("a"))]));
}

/// A host of 16 cores and 64 GiB: 16 000 m, below the 22 000 m burst of
/// `early`, which its runs used (22 cores, below the 88 cores of the largest host the engine knows).
fn small_shape() -> Shape {
    capped_shape(16_000, 64 * GIB)
}

/// The packed host `a` and the host `s` of [`small_shape`], with a job of no class booking
/// `held` millicores on `s` (none at 0).
fn with_small(held: u64, tables: &Tables) -> Engine {
    let mut engine = packed(tables);
    engine.host_up(&host("s"), &small_shape(), at(0));
    if held > 0 {
        live(&mut engine, "s", ("s-held", held), (None, None));
    }
    engine
}

/// Asserts what a curve whose peak is above a host's cores books there: its own peak held to the
/// host's cores, never its flat number. The burst of `early` (22 000 m) is above the 16 000 m of
/// `s`, whose limit is those 16 000 m: with `a` packed, the job is placed on an empty `s` (16 000 m
/// at its burst) and refused beside a job of 1000 m as `cpu-curve` with 1000 m counted and 16 000 m
/// new at 20 000 ms, and beside one of 2000 m with 2000 m counted; once placed, `s`'s sum has it at
/// 16 000 m over its burst and a quarter core elsewhere. Catches a curve that fits no host for
/// ever because its peak is above every host it can run on, and a held figure that is not its peak
/// (its flat number, or nothing).
#[test]
fn a_curve_above_a_hosts_cores_books_the_hosts_cores_there() {
    for (held, placed) in [(0, true), (1_000, false), (2_000, false)] {
        let tables = Tables::new();
        let mut engine = with_small(held, &tables);
        let early = queued_of(&tables, "new-early", "early");
        let queued = std::slice::from_ref(&early);
        let (done, _) = walk(&mut engine, queued, (&["a", "s"], NOW_MS));
        let expected = placed.then(|| (early.id.clone(), host("s")));
        assert_eq!(done, expected.into_iter().collect(), "beside {held} m");
        let on_s = refusal(&mut engine, "s", RefusalKind::CpuCurve);
        let refused = (!placed).then(|| ("new-early".to_owned(), held, 16_000, 16_000));
        assert_eq!(on_s, refused, "beside {held} m");
        let table = engine.book.tables[&host("s")].clone();
        let at_burst = held + if placed { 16_000 } else { 0 };
        assert_eq!(table.total_at(20_000), at_burst, "beside {held} m");
        let before = held + u64::from(placed) * 250;
        assert_eq!(table.total_at(0), before, "beside {held} m");
    }
}

/// Asserts that a running job whose curve is above its host's cores is charged the host's cores
/// at those points: a job of `early` allocated on `s` and not started is 16 000 m at its burst (20
/// to 24 s) and its quarter core elsewhere, and the sum peaks at 16 000 m at 20 000 ms. Catches a
/// charge above the host's cores, which would keep every other job off the host past what the job
/// can use.
#[test]
fn a_running_jobs_charge_is_held_to_its_hosts_cores() {
    let tables = Tables::new();
    let mut engine = with_small(0, &tables);
    let early = queued_of(&tables, "model", "early");
    live(&mut engine, "s", ("s-early", 1_000), (Some(&early), None));
    // A walk learns the hosts' bounds, which a curve is held to, and builds the tables.
    walk(&mut engine, &[], (&["a", "s"], NOW_MS));
    let table = engine.book.tables[&host("s")].clone();
    assert_eq!(
        (table.total_at(19_999), table.total_at(20_000)),
        (250, 16_000)
    );
    assert_eq!(table.total_at(24_000), 250);
    let peak = table.peak();
    assert_eq!((peak.total, peak.at_ms), (16_000, 20_000));
}

/// Asserts a running job that named its CPU, or whose record is unread, is charged its flat number
/// for its life, as a job that named its memory is, and not for 62 s only: on host `a` of 88 000 m,
/// jobs of 20 000 m (unread, 10 min old), 30 000 m (unread, not started) and 100 000 m (unread, 10
/// min old, held to the host's cores) each count at 0, at 61 999 ms, at 62 000 ms and an hour
/// ahead, the last two summing to the cores; a queued job that names 15 000 m and is placed counts
/// its 15 000 m an hour ahead too. Catches a named CPU that drops out of the sum after 62 s.
#[test]
fn a_job_that_named_its_cpu_counts_in_the_sum_for_its_life() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    live(&mut engine, "a", ("named", 20_000), (None, Some(600_000)));
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    for ahead in [0, 61_999, 62_000, 3_600_000] {
        assert_eq!(table.total_at(ahead), 20_000, "{ahead} ms ahead");
    }
    live(&mut engine, "a", ("unstarted", 30_000), (None, None));
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!(table.total_at(3_600_000), 50_000);
    live(&mut engine, "a", ("huge", 100_000), (None, Some(600_000)));
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!(table.total_at(3_600_000), 138_000);
    let needs = js_jobs::Needs::Shape(Resources::new(15_000, 0, 0, None).unwrap());
    let queued = tables.submit_with("queued-named", needs, 600);
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    let (done, _) = walk(&mut engine, std::slice::from_ref(&queued), (&["a"], NOW_MS));
    assert_eq!(done, BTreeMap::from([(queued.id.clone(), host("a"))]));
    assert_eq!(engine.book.tables[&host("a")].total_at(3_600_000), 15_000);
}

/// Asserts a table built before any walk has set the sizes' bounds (so no class can be read
/// ahead) charges a running job whose record is read its booked flat number for the first 62 s
/// and nothing after: on host `a`, jobs of 5000 m (10 s old) and 7000 m (10 min old) of the
/// taught class `early` count 12 000 m at 0 and at 61 999 ms and 0 from 62 000 ms. Catches such
/// a job charged for its life as an unread one is, or dropped from the sum at once.
#[test]
fn a_read_job_with_no_class_figure_yet_is_charged_its_flat_number_for_62_s() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, &tables);
    let early = queued_of(&tables, "of-early", "early");
    let of_early = |age_ms: u64| (Some(&early), Some(age_ms));
    live(&mut engine, "a", ("young", 5_000), of_early(10_000));
    live(&mut engine, "a", ("old", 7_000), of_early(600_000));
    let table = engine.table_of(&host("a"), at(NOW_MS));
    assert_eq!(table.total_at(0), 12_000);
    assert_eq!(table.total_at(61_999), 12_000);
    assert_eq!(table.total_at(62_000), 0);
    assert_eq!(table.total_at(3_600_000), 0);
}

/// Asserts which jobs leave their CPU at 0: one that names no CPU (sized from its class), also
/// when it names its memory; not one that names its CPU, nor one that books the whole host.
/// Catches a named CPU read as a request to be sized.
#[test]
fn a_job_leaves_its_cpu_at_0_unless_it_names_it_or_books_the_whole_host() {
    let tables = Tables::new();
    let shape = |cpu: u64, memory: u64| {
        let needs = js_jobs::Needs::Shape(Resources::new(cpu, memory, 0, None).unwrap());
        tables.submit_with(&format!("job-{cpu}-{memory}"), needs, 600)
    };
    assert!(leaves_cpu(&shape(0, 0)));
    assert!(leaves_cpu(&shape(0, MIB)));
    assert!(!leaves_cpu(&shape(1, 0)));
    assert!(!leaves_cpu(&tables.whole("whole")));
}

/// Asserts which jobs leave their memory at 0, to be charged by their class's memory history:
/// one that names no memory, also when it names its CPU; not one that names its memory, nor one
/// that books the whole host. Catches a named memory charged by its class.
#[test]
fn a_job_leaves_its_memory_at_0_unless_it_names_it_or_books_the_whole_host() {
    let tables = Tables::new();
    let shape = |cpu: u64, memory: u64| {
        let needs = js_jobs::Needs::Shape(Resources::new(cpu, memory, 0, None).unwrap());
        tables.submit_with(&format!("job-{cpu}-{memory}"), needs, 600)
    };
    assert!(leaves_memory(&shape(0, 0)));
    assert!(leaves_memory(&shape(1_000, 0)));
    assert!(!leaves_memory(&shape(0, MIB)));
    assert!(!leaves_memory(&tables.whole("whole")));
}
/// Asserts the view: the classes that book their curve (`early`, `late` and a class of 3 runs,
/// every one with a kept run) and none flat, how many pass each check (the class of 3 runs is
/// only calibrated), and the largest total of each curve host's sum as the last walk ended; and
/// that it is `None` under `off`. Host `a` is read at 70 000 m over its newest window: its sum is
/// its 60 000 m of jobs and the burst of 22 000 m of the one of `early` (82 000 m at 19 000 ms)
/// with the reading's 9950 m above its jobs faded to 175 thousandths there (1742 m, rounded up),
/// 83 742 m; `b`, unread, is 82 000 m. Catches a count that reads the checks for the curve, a
/// check counted as another, and a peak that leaves the reading out.
#[test]
fn the_view_counts_the_classes_and_names_the_peak_of_each_curve_host() {
    let tables = Tables::new();
    let mut engine = bursts(
        mode(Curves::On),
        CurveSettings::default(),
        &["a", "b"],
        &tables,
    );
    teach(
        engine.sizes(),
        &tables,
        ("young", 3),
        &burst_at(20, 352, 140),
    );
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 70_000)), at(NOW_MS));
    walk(&mut engine, &[], (&["a", "b"], NOW_MS));
    let view = engine.curve_view().unwrap();
    assert_eq!((view.curve_classes, view.flat_classes), (3, 0));
    let checks = crate::curves::ClassChecks {
        scored: 2,
        shaped: 2,
        calibrated: 3,
        usable: 2,
        all: 2,
    };
    assert_eq!(view.checks, checks);
    assert_eq!(
        view.host_peaks.values().copied().collect::<Vec<_>>(),
        [83_742, 82_000]
    );
    let off = engine_in(mode(Curves::Off), CurveSettings::default(), &["a"]);
    assert_eq!(off.curve_view(), None);
}

/// Asserts the view under `shadow`: the same class counts as under `on` for the same history
/// (`early`, `late` and a class of 3 runs all have a curve), and no host peak, as
/// nothing is booked by curve. Catches a view that is
/// withheld under shadow, and a peak invented for a host that books flat.
#[test]
fn the_view_under_shadow_counts_the_classes_and_names_no_host_peak() {
    let tables = Tables::new();
    let mut engine = bursts(
        mode(Curves::Shadow),
        CurveSettings::default(),
        &["a", "b"],
        &tables,
    );
    teach(
        engine.sizes(),
        &tables,
        ("young", 3),
        &burst_at(20, 352, 140),
    );
    walk(&mut engine, &[], (&["a", "b"], NOW_MS));
    let view = engine.curve_view().unwrap();
    assert_eq!((view.curve_classes, view.flat_classes), (3, 0));
    assert!(view.host_peaks.is_empty());
}

/// Asserts that the pack limit reads the fullest point of a curve host's sum, against a plain host:
/// with the settings naming the fuller host alone as a curve host, the other booking flat, and the
/// limit at 44 000 m (half of 88 cores), a curve host holding 21 000 m and a job of `early` (a
/// burst of 22 000 m from 19 s) books 44 000 m at its fullest with a new job of 1000 m,
/// within the limit, and the job (which names its CPU, so books no curve and is offered both
/// hosts) goes to it, the fuller by its flat numbers (23 000 m against the 11 000 m of the plain
/// host); with a new job of 1001 m the host's fullest point is 44 001 m, past the limit, and the job
/// goes to the plain host. The same hosts in shadow place both jobs on the fuller one. Catches a
/// pack limit that reads the sum of the flat numbers, and one off by a millicore.
#[test]
fn the_pack_limit_reads_the_fullest_point_of_a_curve_host() {
    for (full, light) in [("a", "b"), ("b", "a")] {
        for (cpu, goes_to_full) in [(1_000, true), (1_001, false)] {
            let tables = Tables::new();
            let curve = CurveSettings {
                hosts: CurveHosts::new([host(full)].into_iter().collect()),
                ..CurveSettings::default()
            };
            let mut engine = engine_in(mode(Curves::On), curve, &["a", "b"]);
            teach_bursts(&mut engine, &tables);
            let early = queued_of(&tables, "model", "early");
            live(&mut engine, full, ("full-fill", 21_000), (None, None));
            live(
                &mut engine,
                full,
                ("full-run", 1_000),
                (Some(&early), Some(1_000)),
            );
            live(&mut engine, light, ("light-fill", 10_000), (None, None));
            let needs = js_jobs::Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
            let job = tables.submit_with("new", needs, 600);
            let (placed, _) = walk(
                &mut engine,
                std::slice::from_ref(&job),
                (&["a", "b"], NOW_MS),
            );
            let chosen = if goes_to_full { full } else { light };
            assert_eq!(
                placed,
                BTreeMap::from([(job.id.clone(), host(chosen))]),
                "{full} full, {cpu} m"
            );

            let mut shadow = engine_in(mode(Curves::Shadow), CurveSettings::default(), &["a", "b"]);
            live(&mut shadow, full, ("full-fill", 21_000), (None, None));
            live(&mut shadow, full, ("full-run", 1_000), (None, None));
            live(&mut shadow, light, ("light-fill", 10_000), (None, None));
            let (placed, _) = walk(
                &mut shadow,
                std::slice::from_ref(&job),
                (&["a", "b"], NOW_MS),
            );
            assert_eq!(
                placed,
                BTreeMap::from([(job.id, host(full))]),
                "shadow, {cpu} m"
            );
        }
    }
}

/// Asserts what a curve host keeps of the store's capacity check: its CPU is no longer held to
/// the store's figure (a host offering 1000 m of CPU takes a job of 2000 m that the curve fits)
/// while its memory still is (a job of 8 GiB is refused by a host offering 4 GiB: as
/// `memory-curve` under `on`, where the host's memory is judged by its sum from before its first
/// reading, and as `booked-memory` in shadow), and in shadow the same host refuses the job of
/// 2000 m by CPU (no `cpu-curve` and no placement). Catches a curve host that skips the whole
/// ledger, one that still holds its CPU to the store's, and a host not read yet whose memory is
/// judged by its flat bookings under `on`.
#[test]
fn a_curve_host_is_held_to_the_stores_capacity_but_for_its_cpu() {
    let capacity = js_jobs::Capacity {
        cpu_millis: 1_000,
        memory_bytes: 4 * GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    let tables = Tables::new();
    let job = |id: &str, cpu: u64, memory: u64| {
        let needs = js_jobs::Needs::Shape(Resources::new(cpu, memory, 0, None).unwrap());
        tables.submit_with(id, needs, 600)
    };
    let (small, large) = (job("small", 2_000, GIB), job("large", 500, 8 * GIB));
    let open = BTreeMap::from([(host("a"), offer)]);
    for (curves, small_placed) in [(Curves::On, true), (Curves::Shadow, false)] {
        for (queued, placed) in [(&small, small_placed), (&large, false)] {
            let mut engine = engine_in(mode(curves), CurveSettings::default(), &["a"]);
            engine.set_room(crate::room::Room::of(&open, &[]));
            engine.heard(&host("a"), None, at(NOW_MS));
            let (decided, _) = engine.walk_jobs(std::slice::from_ref(queued), &open, at(NOW_MS));
            assert_eq!(
                decided.len(),
                usize::from(placed),
                "{curves:?} {}",
                queued.id
            );
            let refused = engine.take_refused();
            let kind = match curves {
                Curves::On => RefusalKind::MemoryCurve,
                _ => RefusalKind::BookedMemory,
            };
            assert_eq!(
                refused.count(&host("a"), kind),
                u64::from(queued.id.as_str() == "large"),
                "{curves:?}"
            );
        }
    }
}
