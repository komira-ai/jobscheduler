//! What a walk predicts of each job it places (`js_types::Prediction`), read from the placements
//! it decides over host `a` of 88 cores (88 000 m, the limit of a curve host) at [`NOW_MS`]. The
//! class `steady` is taught 24 runs of a burst of 64 sixteenths for the first 100 s, which is
//! what a class needs to pass its four checks (a curve it has from its first run); `short` is
//! taught a memory series.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, NewJob};
use js_sizing::JobCurve;
use js_types::sched::usage::NodeLoad;
use js_types::{
    CpuBasis, CurveMode, HostId, HostProjection, MemoryBasis, Prediction, Shape, Slots,
};

use super::LiveJob;
use super::tests::{live as live_leased, reading};
use crate::curves::{CurveHosts, CurveSettings};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host, hosts};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{
    busy_until, capture_targets, queued_falling_back, queued_of, run_booking, spec_of_class, teach,
    teach_memory, without_series,
};
use crate::sizes::{CurveCache, Curves, JobSizes, KindCurves, Resource, prediction_slots};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the room holds host `a` to when it holds it to one.
const ROOM: u64 = 20 * GIB;

/// A host of 88 cores and 256 GiB.
fn shape() -> Shape {
    capped_shape(88_000, 256 * GIB)
}

/// An engine in mode `curves` over host `a`, booking by curve on the hosts `named` names (every
/// host when it names none), in the default kind mode.
fn engine_in(curves: Curves, named: &[&str]) -> Engine {
    engine_with_kinds(curves, named, KindCurves::default())
}

/// [`engine_in`] in the kind mode `kinds`.
fn engine_with_kinds(curves: Curves, named: &[&str], kinds: KindCurves) -> Engine {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let curve = CurveSettings {
        hosts: CurveHosts::new(hosts(named)),
        kinds,
        ..CurveSettings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(curve);
    engine.host_up(&host("a"), &shape(), at(0));
    engine
}

/// Host `a` as the walks offer it, held to [`ROOM`] of memory when `held` says so, else to no
/// capacity.
fn open(held: bool) -> BTreeMap<HostId, OpenHost> {
    let capacity = held.then_some(Capacity {
        cpu_millis: 88_000,
        memory_bytes: ROOM,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    });
    let offer = OpenHost {
        capacity,
        ..OpenHost::default()
    };
    BTreeMap::from([(host("a"), offer)])
}

/// A live job `name` on `a` that books `flat_millis` and `memory_bytes` flat, as the engine holds
/// it after a pass read it.
fn live(engine: &mut Engine, name: &str, (flat_millis, memory_bytes): (u64, u64)) {
    let held = LiveJob {
        allocation: AllocationId::from_bits([7; 16]),
        host: host("a"),
        flat_millis,
        memory_bytes,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - 10_000),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(JobId::parse(name).unwrap(), held);
}

/// What a walk decided for a job: what it books (millicores, bytes) and its prediction.
#[derive(Debug)]
struct Decision {
    cpu_millis: u64,
    memory_bytes: u64,
    prediction: Option<Prediction>,
}

/// A reading of `a` numbered `seq` that shows `used` bytes of memory in use.
fn memory_load(seq: u64, used: u64) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    }
}

/// Walks `queued` over `a` at [`NOW_MS`], its room holding it to a memory capacity when `held`:
/// what each placed job books and was predicted, by job. The host has no reading.
fn walk(engine: &mut Engine, queued: &[JobRecord], held: bool) -> BTreeMap<JobId, Decision> {
    walk_read(engine, queued, held, None)
}

/// [`walk`] with `a`'s last reading, when `read` names one, heard `age_ms` before the walk and
/// showing the bytes it names in use.
fn walk_read(
    engine: &mut Engine,
    queued: &[JobRecord],
    held: bool,
    read: Option<(u64, u64)>,
) -> BTreeMap<JobId, Decision> {
    let open = open(held);
    engine.set_room(Room::of(&open, &[]));
    if let Some((age_ms, used)) = read {
        let load = memory_load(1, used);
        engine.heard(&host("a"), Some(&load), at(NOW_MS - age_ms));
    }
    engine.heard(&host("a"), None, at(NOW_MS));
    let (decided, _) = engine.walk_jobs(queued, &open, at(NOW_MS));
    let decision = |(job, _, booked, placement): (JobId, HostId, Booked, js_jobs::Placement)| {
        let Booked::Shape {
            cpu_millis,
            memory_bytes,
            ..
        } = booked
        else {
            unreachable!("a walk places shares")
        };
        let prediction = placement.prediction;
        (
            job,
            Decision {
                cpu_millis,
                memory_bytes,
                prediction,
            },
        )
    };
    decided.into_iter().map(decision).collect()
}

/// The prediction the walk made of `job`.
fn predicted(decided: &BTreeMap<JobId, Decision>, job: &str) -> Prediction {
    let decision = &decided[&JobId::parse(job).unwrap()];
    decision.prediction.clone().unwrap()
}

/// The queued job `id` of `class` that names `cpu_millis` and `memory_bytes`.
fn named_of(
    tables: &Tables,
    id: &str,
    class: &str,
    (cpu_millis, memory_bytes): (u64, u64),
) -> JobRecord {
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec: spec_of_class(class, cpu_millis, memory_bytes),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap().record
}

/// What `engine`'s history says of the CPU of `job`'s class for a job of age `age_ms`: the curve it
/// reads there (`None` for a class with none or a job past its runs), whether the class has a run
/// and the flat figure it charges a job it has no curve for.
fn ahead(engine: &mut Engine, job: &JobRecord, age_ms: u64) -> (Option<JobCurve>, bool, u64) {
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    let keys = JobSizes::mean_keys_of(job);
    let mut cache = CurveCache::default();
    let at = (age_ms, at(NOW_MS));
    let ahead = engine
        .sizes()
        .ahead_of(&keys, Resource::Cpu, at, &mut cache)
        .unwrap();
    (ahead.curve, ahead.has_run, ahead.flat)
}

/// The slots of a stored prediction of the CPU curve `engine` reads for a new job of `job`'s class:
/// its largest figure in each of 64 windows of 2 s and in the rest of its life.
fn curve_slots(engine: &mut Engine, job: &JobRecord) -> Vec<u64> {
    let curve = ahead(engine, job, 0).0.unwrap();
    prediction_slots(&curve).unwrap().as_slice().to_vec()
}

/// The 65 slots of a table of `figure` for the first `windows` windows of 2 s and 0 after.
fn held_for(figure: u64, windows: usize) -> Vec<u64> {
    let mut slots = vec![figure; windows];
    slots.resize(65, 0);
    slots
}

/// Teaches `engine` the class `steady` as a class that passes its four checks.
fn teach_steady(engine: &mut Engine, tables: &Tables) {
    teach(
        engine.sizes(),
        tables,
        ("steady", 24),
        &busy_until(100, 64, 140),
    );
}

/// Asserts that nothing is predicted under `off`: a job placed is committed with no prediction.
/// Catches a prediction made by a mode that learns nothing.
#[test]
fn off_predicts_nothing() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Off, &[]);
    let next = queued_of(&tables, "next", "steady");
    let decided = walk(&mut engine, &[next], true);
    assert_eq!(decided.len(), 1);
    assert_eq!(decided[&JobId::parse("next").unwrap()].prediction, None);
}

/// Asserts the prediction of a job of a class that passes its checks, placed under `on` on a
/// curve host that holds one live job of 3000 m flat and 12 GiB (and 1 byte): the walk's time,
/// the mode, the job's flat CPU as it books it, its CPU basis the class's curve slot by slot,
/// booked by curve, and the host's CPU as the table had it before the job
/// was added (the live job's 3000 m, whose record is unread, for its life: all 65 windows of 2 s, no leases beyond it,
/// 88 000 m of limit). The class's slots are 4000 m for the 50 windows of its first 100 s and 250
/// m for the 15 that follow. Catches a prediction that misses the curve, the host's table or the
/// mode, and one made after the job was added to the table.
#[test]
fn on_predicts_the_curve_and_the_host_table_before_the_job_is_added() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &["a"]);
    teach_steady(&mut engine, &tables);
    live(&mut engine, "old", (3_000, 12 * GIB + 1));
    let next = queued_of(&tables, "next", "steady");
    let decided = walk(&mut engine, std::slice::from_ref(&next), true);
    let got = predicted(&decided, "next");
    let flat = decided[&next.id].cpu_millis;
    assert_eq!((got.at_ms, got.mode), (NOW_MS, CurveMode::On));
    assert_eq!(got.cpu.flat_millis, flat);
    let slots = curve_slots(&mut engine, &next);
    let mut steady = vec![4_000; 50];
    steady.resize(65, 250);
    assert_eq!(slots, steady);
    let CpuBasis::Curve(curve) = &got.cpu.basis else {
        panic!("{:?}", got.cpu.basis)
    };
    assert_eq!(curve.as_slice(), slots.as_slice());
    assert!(got.cpu.booked_by_curve);
    let table = got.host_cpu.clone().unwrap();
    assert_eq!(table.charged.as_slice(), held_for(3_000, 65).as_slice());
    assert_eq!((table.residual, table.limit), (0, 88_000));
    assert_eq!(got.cpu_at(3), 4_000);
}

/// Asserts that under `shadow` the same class and host are predicted as under `on` but judged
/// flat: the mode is shadow, the curve is still the basis, the host's table is still kept, and
/// the job is not booked by curve. Catches a shadow prediction that claims a curve booking.
#[test]
fn shadow_predicts_the_curve_but_books_flat() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Shadow, &[]);
    teach_steady(&mut engine, &tables);
    live(&mut engine, "old", (3_000, GIB));
    let next = queued_of(&tables, "next", "steady");
    let decided = walk(&mut engine, &[next], true);
    let got = predicted(&decided, "next");
    assert_eq!(got.mode, CurveMode::Shadow);
    assert!(matches!(got.cpu.basis, CpuBasis::Curve(_)));
    assert!(!got.cpu.booked_by_curve);
    assert!(got.host_cpu.is_some());
}

/// Asserts that a job that named its CPU and its memory is predicted at what it named: its CPU
/// basis and its memory basis are Named, its flat numbers are 2000 m and 64 MiB, and it is not
/// booked by curve though its class passes its checks. Catches a named job predicted by its
/// class's curve.
#[test]
fn a_job_that_named_its_cpu_and_memory_is_predicted_at_what_it_named() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &[]);
    teach_steady(&mut engine, &tables);
    let named = named_of(&tables, "named", "steady", (2_000, 64 * MIB));
    let decided = walk(&mut engine, &[named], false);
    let got = predicted(&decided, "named");
    assert_eq!(got.cpu.basis, CpuBasis::Named);
    assert_eq!(got.cpu.flat_millis, 2_000);
    assert!(!got.cpu.booked_by_curve);
    assert_eq!(got.memory.basis, MemoryBasis::Named);
    assert_eq!(got.memory.flat_mib, 64);
    assert_eq!((got.cpu_at(9), got.memory_at(9)), (2_000, 64));
}

/// Asserts the basis of a class with a profile but no curve, of a young class, and of one with
/// no profile: a class whose 8 runs recorded no CPU series is Gated, with its `scored` check
/// false, and booked flat; a class taught 8 runs with a series (it scores none and fails its
/// `scored` check) has its curve as its basis and is booked by it; a class never taught is
/// NoProfile for its CPU and its memory. Catches a class with no CPU run predicted by a curve,
/// a curve the checks still gate, and an unknown class reported as gated.
#[test]
fn a_gated_class_names_the_checks_it_failed_and_an_unknown_class_has_no_profile() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &[]);
    for at in 0..8 {
        let run = without_series(&tables, &format!("gated-{at}"), "gated");
        assert!(engine.sizes().observe(&run, run_booking()));
    }
    teach(
        engine.sizes(),
        &tables,
        ("young", 8),
        &busy_until(100, 64, 140),
    );
    let gated = queued_of(&tables, "gated-next", "gated");
    let young = queued_of(&tables, "young-next", "young");
    let unknown = queued_of(&tables, "unknown-next", "unknown");
    let decided = walk(&mut engine, &[gated, young, unknown], false);
    let got = predicted(&decided, "young-next");
    assert!(
        matches!(got.cpu.basis, CpuBasis::Curve(_)),
        "{:?}",
        got.cpu.basis
    );
    assert!(got.cpu.booked_by_curve);
    let got = predicted(&decided, "gated-next");
    let CpuBasis::Gated(checks) = got.cpu.basis else {
        panic!("{:?}", got.cpu.basis)
    };
    assert!(!checks.scored);
    assert!(checks.failed().contains(&"scored"));
    assert!(!got.cpu.booked_by_curve);
    assert_ne!(got.memory.basis, MemoryBasis::NoProfile);
    let got = predicted(&decided, "unknown-next");
    assert_eq!(got.cpu.basis, CpuBasis::NoProfile);
    assert_eq!(got.memory.basis, MemoryBasis::NoProfile);
}

/// Asserts a host the settings do not book by curve: with the settings naming host `z`, a job of
/// a class that passes its checks placed on `a` has its curve as its basis but no host CPU table
/// and is not booked by curve. Catches a table invented for a host that has none, and a job
/// claimed booked by curve on a plain host.
#[test]
fn a_host_the_settings_do_not_name_has_no_cpu_table_and_books_flat() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &["z"]);
    teach_steady(&mut engine, &tables);
    let next = queued_of(&tables, "next", "steady");
    let decided = walk(&mut engine, &[next], false);
    let got = predicted(&decided, "next");
    assert!(matches!(got.cpu.basis, CpuBasis::Curve(_)));
    assert_eq!(got.host_cpu, None);
    assert!(!got.cpu.booked_by_curve);
}

/// Asserts that a job placed after another on the same host in the same walk sees the first's
/// charges: two jobs naming 2000 m, placed on `a` that holds one live job of 3000 m, are
/// predicted a host table of 3000 m for its life for the first and 5000 m for the second (a job that
/// names its CPU is charged it for its life).
/// Catches a table read after the walk, or one that does not follow the walk's own placements.
#[test]
fn a_second_job_of_a_walk_sees_the_first_ones_charges() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Shadow, &[]);
    live(&mut engine, "old", (3_000, GIB));
    let first = named_of(&tables, "first", "any", (2_000, 64 * MIB));
    let second = named_of(&tables, "second", "any", (2_000, 64 * MIB));
    let decided = walk(&mut engine, &[first, second], false);
    let host_cpu = |job: &str| predicted(&decided, job).host_cpu.unwrap();
    let first = host_cpu("first");
    assert_eq!(first.charged.as_slice(), held_for(3_000, 65).as_slice());
    let second = host_cpu("second");
    assert_eq!(second.charged.as_slice(), held_for(5_000, 65).as_slice());
}

/// Asserts the memory of a prediction: a class with a memory curve is predicted by it in MiB
/// rounded up slot by slot (its runs' 2 GiB with the margin for the ten slots they reached, and
/// its flat booking at every slot after, which no run reached), and one whose memory profile
/// scored too few runs is Unscored with its flat booking in MiB rounded up. The host's memory is
/// the walk's memory sum before the job was added, in MiB rounded up, the largest total over each
/// slot: a live job of 12 GiB and 1 byte (named, so charged that for its life) read by a fresh
/// reading of 14 GiB leaves 2 GiB less 1 byte beyond it, the host term, which fades over 62 s, so
/// the first job reads 14 336 MiB at the first slot, falling through the fade to 12 289 MiB from the
/// slot at 62 s, with no residual (the scheduler's leases are 0) and the 20 480 MiB the room holds;
/// the second job, walked after the first was placed, reads the first's 2 GiB (its class's runs
/// held that for ten slots) added to the ten first slots. Catches a memory curve in bytes, a
/// rounding down, a slot no run reached predicted at 0, a host term left out of the host's memory
/// or not faded, and a placement not added to the sum the next job's prediction reads.
#[test]
fn the_memory_is_predicted_by_curve_or_flat_and_the_host_memory_in_mib_rounded_up() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &[]);
    teach_memory(engine.sizes(), &tables, ("short", 24), &[2048; 20]);
    teach_memory(engine.sizes(), &tables, ("few", 8), &[2048; 20]);
    live(&mut engine, "old", (3_000, 12 * GIB + 1));
    let short = queued_of(&tables, "short-next", "short");
    let few = queued_of(&tables, "few-next", "few");
    let queued = [short.clone(), few];
    let decided = walk_read(&mut engine, &queued, true, Some((1_000, 14 * GIB)));
    let got = predicted(&decided, "short-next");
    let flat = decided[&short.id].memory_bytes;
    assert_eq!(got.memory.flat_mib, flat.div_ceil(MIB));
    let held = 2_048 * MIB;
    let margined = (held + held.div_ceil(5) + 128 * MIB).min(flat);
    let mib = [
        vec![margined.div_ceil(MIB); 10],
        vec![flat.div_ceil(MIB); 55],
    ]
    .concat();
    let MemoryBasis::Curve(slots) = &got.memory.basis else {
        panic!("{:?}", got.memory.basis)
    };
    assert_eq!(slots.as_slice(), mib.as_slice());
    assert!(mib[0] > 0);
    let host_memory = got.host_memory.clone().unwrap();
    let beyond = i64::try_from(2 * GIB - 1).unwrap();
    let sum: Vec<u64> = (0..65)
        .map(|slot| {
            let host_term = u64::try_from(js_sizing::faded(beyond, slot * 2_000)).unwrap();
            (12 * GIB + 1 + host_term).div_ceil(MIB)
        })
        .collect();
    assert_eq!(
        (sum[0], sum[1], sum[31], sum[64]),
        (14_336, 13_845, 12_289, 12_289)
    );
    let expected = HostProjection {
        charged: Slots::new(sum.clone()).unwrap(),
        residual: 0,
        limit: 20_480,
    };
    assert_eq!(host_memory, expected);
    let got = predicted(&decided, "few-next");
    assert_eq!(got.memory.basis, MemoryBasis::Unscored);
    let after = got.host_memory.unwrap();
    let two: Vec<u64> = sum
        .iter()
        .zip(0..)
        .map(|(mib, slot)| mib + if slot < 10 { 2_048 } else { 0 })
        .collect();
    assert_eq!(after.charged.as_slice(), two.as_slice());
    assert_eq!((after.residual, after.limit), (0, 20_480));
}

/// Asserts which hosts have host memory in their prediction: a host the room holds to no capacity
/// though its reading is fresh places the job with its memory basis and no host memory, while a
/// host the room holds to a memory capacity has one, whether it has no reading yet (its sum is its
/// jobs' terms, with no host term, so no residual), or a reading exactly 15 s old, or 16 s old
/// (past the 15 s a reading is fresh for: the walk judges the host's memory, so its last reading
/// stands), of 1 GiB, which the job placed beside it fits. Catches a judged host left out of the
/// sum until its first reading, a host term made up for a host with no reading, a judged host's
/// late reading left out, and a charge kept for a host with no memory capacity.
#[test]
fn a_host_with_no_reading_or_no_memory_capacity_predicts_no_host_memory() {
    let cases = [
        (true, None, true),
        (true, Some((16_000, GIB)), true),
        (false, Some((1_000, GIB)), false),
        (true, Some((15_000, GIB)), true),
    ];
    for (held, read, has) in cases {
        // Each case records its own runs: a job id is recorded once per table.
        let tables = Tables::new();
        let mut engine = engine_in(Curves::On, &[]);
        teach_memory(engine.sizes(), &tables, ("short", 24), &[2048; 20]);
        live(&mut engine, "old", (3_000, 12 * GIB + 1));
        let next = queued_of(&tables, "next", "short");
        let decided = walk_read(&mut engine, &[next], held, read);
        let got = predicted(&decided, "next");
        assert!(matches!(got.memory.basis, MemoryBasis::Curve(_)));
        assert_eq!(got.host_memory.is_some(), has, "{held} {read:?}");
        if read.is_none() {
            assert_eq!(got.host_memory.map(|memory| memory.residual), Some(0));
        }
    }
}

/// Asserts the bases of a class that has a profile only while the engine keeps profiles and
/// knows the hosts' bounds: before any walk (no bounds) a taught class's CPU is NoProfile, and
/// under `off` (no profiles) its memory is NoProfile. Catches a basis read from profiles that
/// are not kept or bounds that are not known.
#[test]
fn a_class_has_no_basis_without_profiles_or_bounds() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &[]);
    teach_steady(&mut engine, &tables);
    let job = queued_of(&tables, "next", "steady");
    let key = JobSizes::key_of(&job);
    assert_eq!(engine.sizes().cpu_basis(&key, None), CpuBasis::NoProfile);
    let mut off = engine_in(Curves::Off, &[]);
    assert_eq!(
        off.sizes().memory_basis(&key, GIB, at(NOW_MS)),
        MemoryBasis::NoProfile
    );
}

/// Asserts that the placements of a walk take their predictions: a job placed is predicted at
/// the walk's time and the engine holds no prediction once the walk has handed the placements
/// over. Catches a prediction left behind for the next walk.
#[test]
fn the_placements_of_a_walk_take_their_predictions() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Shadow, &[]);
    let next = queued_of(&tables, "next", "steady");
    let decided = walk(&mut engine, &[next], false);
    assert_eq!(predicted(&decided, "next").at_ms, NOW_MS);
    assert!(engine.book.predictions.is_empty());
}

/// Asserts the prediction of a job of the class `cold`, which has no run, whose kind `steady`
/// passes its checks, placed under `on` on a curve host: with `--placement-kind-curves on` its
/// basis is the kind's curve slot by slot, it is booked by curve and its kind curve is that
/// curve; with `shadow` its basis says its class has no profile, it is booked flat, and its kind
/// curve is still recorded; with `off` nothing of the kind is recorded. Each placement with a
/// kind curve logs one line naming its class, its kind, the kind mode and whether its host
/// booked it by curve. Catches a
/// thin class that books flat though its kind passes, a shadow that books the kind's curve, and
/// a placement that records nothing of the curve its kind would book.
#[test]
fn a_thin_class_with_a_passing_kind_is_booked_or_recorded_by_the_kind_mode() {
    for (kinds, booked, recorded) in [
        (KindCurves::On, true, true),
        (KindCurves::Shadow, false, true),
        (KindCurves::Off, false, false),
    ] {
        let tables = Tables::new();
        let cold = queued_falling_back(&tables, "next", ("cold", "steady"));
        let mut engine = engine_with_kinds(Curves::On, &["a"], kinds);
        teach_steady(&mut engine, &tables);
        let model = queued_of(&tables, "model", "steady");
        let (lines, guard) = capture_targets();
        let decided = walk(&mut engine, std::slice::from_ref(&cold), true);
        drop(guard);
        let got = predicted(&decided, "next");
        let kind = curve_slots(&mut engine, &model);
        let kind = Slots::new(kind).unwrap();
        assert_eq!(got.cpu.booked_by_curve, booked, "{kinds:?}");
        assert_eq!(got.cpu.kind_curve.is_some(), recorded, "{kinds:?}");
        if recorded {
            assert_eq!(got.cpu.kind_curve.as_ref(), Some(&kind), "{kinds:?}");
        }
        let basis = if booked {
            CpuBasis::Curve(kind)
        } else {
            CpuBasis::NoProfile
        };
        assert_eq!(got.cpu.basis, basis, "{kinds:?}");
        let logged: Vec<String> = lines
            .taken()
            .into_iter()
            .filter(|line| line.contains("has its kind's curve"))
            .collect();
        assert_eq!(logged.len(), usize::from(recorded), "{kinds:?}: {logged:?}");
        for line in logged {
            let fields = format!(
                "job=next class=cold kind=steady host=a kind_mode={} booked_by_curve={booked}",
                kinds.as_str()
            );
            assert!(line.contains(&fields), "{line}");
        }
    }
}

/// Asserts what a live job of the class `cold` whose kind `steady` passes is charged on its curve
/// host, as the next placement's prediction of the host shows it: its kind's curve at its age
/// (10 s, so 4000 m for the 90 s of the burst left, then 250 m to the 130 s that the kind's runs
/// reach) under `--placement-kind-curves on`, its class's flat figure (the kind's mean, 2928 m) for
/// 62 s under `shadow`. Catches a table that charges a job booked by its kind's curve its flat
/// number, and a shadow that charges by the kind's curve.
#[test]
fn a_live_job_of_a_thin_class_is_charged_its_kinds_curve_only_under_on() {
    for (kinds, by_kind) in [(KindCurves::On, true), (KindCurves::Shadow, false)] {
        let tables = Tables::new();
        let cold = queued_falling_back(&tables, "old", ("cold", "steady"));
        let mut engine = engine_with_kinds(Curves::On, &["a"], kinds);
        teach_steady(&mut engine, &tables);
        live(&mut engine, "old", (3_000, GIB));
        let held = engine.book.live.get_mut(&cold.id).unwrap();
        held.cpu_keys = Some(JobSizes::mean_keys_of(&cold));
        let next = named_of(&tables, "next", "x", (1_000, MIB));
        let decided = walk(&mut engine, std::slice::from_ref(&next), false);
        let got = predicted(&decided, "next");
        let charged = got.host_cpu.unwrap().charged;
        let (_, _, flat) = ahead(&mut engine, &cold, 10_000);
        let expected: Vec<u64> = if by_kind {
            let mut curve = vec![4_000; 45];
            curve.resize(65, 250);
            curve
        } else {
            held_for(flat, 31)
        };
        assert_eq!(charged.as_slice(), expected.as_slice(), "{kinds:?}");
        if !by_kind {
            assert_eq!(flat, 2_928);
        }
    }
}

/// Asserts what a live job that left its CPU to its class's history is charged by the table the
/// next placement's prediction records, each job 10 s old: a class with a profile that has kept no
/// CPU run (`bare`, 8 runs with no series) has no curve, so its job is charged the flat figure its
/// runs' mean gives for 62 s (31 windows of 2 s); a class taught 8 runs of 60 s (4 cores for 20 s,
/// then a quarter core) charges its curve from the job's age, 4000 m for the 5 windows of the
/// burst left, 250 m for the 20 after it to the end of its runs and 0 m from the 25th window, which
/// no run reached; a job whose record is not read is charged the 3000 m it books for its life. Catches
/// a job charged by a curve its class has no runs for, a class with runs charged flat, and a job
/// that is not read charged by a class.
#[test]
fn a_live_job_of_a_class_with_a_profile_is_charged_its_curve_from_its_age() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &["a"]);
    for at in 0..8 {
        let run = without_series(&tables, &format!("bare-{at}"), "bare");
        assert!(engine.sizes().observe(&run, run_booking()));
    }
    teach(
        engine.sizes(),
        &tables,
        ("young", 8),
        &busy_until(20, 64, 60),
    );
    let mut young = vec![4_000; 5];
    young.resize(25, 250);
    young.resize(65, 0);
    let bare = queued_of(&tables, "bare-probe", "bare");
    let (curve, has_run, flat) = ahead(&mut engine, &bare, 10_000);
    assert_eq!((curve, has_run), (None, false), "a profile with no CPU run");
    for (class, expected) in [
        ("bare", held_for(flat, 31)),
        ("young", young),
        ("unread", held_for(3_000, 65)),
    ] {
        let model = queued_of(&tables, &format!("{class}-model"), class);
        live(&mut engine, "old", (3_000, GIB));
        let held = engine
            .book
            .live
            .get_mut(&JobId::parse("old").unwrap())
            .unwrap();
        held.cpu_keys = (class != "unread").then(|| JobSizes::mean_keys_of(&model));
        let next = named_of(&tables, &format!("{class}-next"), "x", (1_000, MIB));
        let decided = walk(&mut engine, std::slice::from_ref(&next), false);
        let charged = predicted(&decided, &format!("{class}-next"))
            .host_cpu
            .unwrap()
            .charged;
        assert_eq!(charged.as_slice(), expected.as_slice(), "{class}");
    }
}

/// Asserts the host table a prediction records when a reading shows the host above its jobs: a
/// host with a job booked 1000 m that started a minute ago and one of 30 000 m placed and not
/// started, read at 40 000 m, has 39 000 m beyond its started job (the placed one is in no
/// reading) and nothing booked beyond its jobs (the scheduler books their 31 000 m). The
/// projection records, in each window of 2 s, the largest total less what the scheduler books
/// beyond the jobs, which it keeps as its residual (0 m here): the 31 000 m of the jobs for 62 s
/// plus the reading's 39 000 m faded to the window, 70 000 m in window 0, 60 640 m in window 1
/// (39 000 x 760 / 1000), 31 780 m in window 30 and 31 000 m from window 31 on, where the reading is gone and the jobs,
/// whose records are unread, are held for their life. Catches a projection that carries the reading to every window, one that takes the
/// reading in the scheduler's charge for what it books beyond the jobs, and a residual that is not
/// the booked excess.
#[test]
fn the_host_table_of_a_prediction_follows_the_reading_as_it_fades() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &["a"]);
    live_leased(&mut engine, "a", ("hot", 1_000), (None, Some(60_000)));
    live_leased(&mut engine, "a", ("fresh", 30_000), (None, None));
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 40_000)), at(NOW_MS));
    let next = named_of(&tables, "next", "any", (1_000, MIB));
    let decided = walk(&mut engine, std::slice::from_ref(&next), false);
    let table = predicted(&decided, "next").host_cpu.unwrap();
    assert_eq!(table.residual, 0);
    let expected = [
        (0, 70_000),
        (1, 60_640),
        (30, 31_780),
        (31, 31_000),
        (64, 31_000),
    ];
    for (slot, charged) in expected {
        assert_eq!(table.charged.as_slice()[slot], charged, "slot {slot}");
    }
}

/// Asserts that the prediction keeps what the scheduler books beyond the jobs as its residual, and
/// the load beyond it as its charges: a host with a job of 1000 m that started a minute ago and a
/// lease of 20 000 m that no live job accounts for, read at 40 000 m, has 20 000 m booked beyond
/// its job and 19 000 m above what the job and the lease account for. The sum is the job's 1000 m
/// for 62 s, the 20 000 m booked and the reading's 19 000 m faded to the window (40 000 m, 35 440
/// m, 32 210 m and 30 120 m in windows 0 to 3), so the projection records a residual of 20 000 m
/// and charges of 20 000 m, 15 440 m, 12 210 m and 10 120 m in windows 0 to 3, 1380 m in window 30
/// and 1000 m from window 31 on, where the fade is gone and the job, whose record is unread, is held
/// for its life. Catches a residual
/// that is the reading and not the scheduler's booking, and a projection that counts the booked
/// excess in the charges as well as in the residual.
#[test]
fn the_host_table_of_a_prediction_keeps_what_the_scheduler_books_beyond_the_jobs_as_its_residual() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::On, &["a"]);
    live_leased(&mut engine, "a", ("hot", 1_000), (None, Some(60_000)));
    live_leased(&mut engine, "a", ("lease", 20_000), (None, None));
    engine.book.live.remove(&JobId::parse("lease").unwrap());
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 40_000)), at(NOW_MS));
    let next = named_of(&tables, "next", "any", (1_000, MIB));
    let decided = walk(&mut engine, std::slice::from_ref(&next), false);
    let table = predicted(&decided, "next").host_cpu.unwrap();
    assert_eq!(table.residual, 20_000);
    let expected = [
        (0, 20_000),
        (1, 15_440),
        (2, 12_210),
        (3, 10_120),
        (30, 1_380),
        (31, 1_000),
    ];
    for (slot, charged) in expected {
        assert_eq!(table.charged.as_slice()[slot], charged, "slot {slot}");
    }
    assert_eq!(table.charged.as_slice()[64], 1_000);
}
