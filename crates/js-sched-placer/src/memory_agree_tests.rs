//! The memory shadow against the memory charge under `--placement-curves on`: both charge a job of
//! a class by one rule (`docs/design/memory-over-time.md`, sections 2, 3 and 5), so on host `a`
//! (88 cores and 256 GiB, held to a room each test names, read at the walk's time) the shadow's
//! projection of the host is its charge at every slot (a job that reports holding more than its
//! row, and a queued job of a class whose running jobs in their tail report more, included), the
//! shadow fits a host the jobs the charge places, and a placement the charge admits and the
//! shadow refuses is counted apart.
//!
//! The class `sdk` is the shape the two last disagreed on: 64 runs, two holding 1 GiB for 64 s
//! and then 10 GiB until their 152nd second (8 s a point), eighteen holding 1 GiB for a minute
//! and then 3 GiB until their 140th second (2 s a point), twelve short ones of 50 s holding
//! 1 GiB with a 10 GiB spike of 4 s, two at each of six ages from 10 s to 30 s, and thirty-two
//! holding 1 GiB for 10 s and then 2 to 3 GiB for 10 to 85 s (1 s a point). One run in five
//! peaks at 10 GiB, so the class books 10 GiB and more flat; at each age few runs do, and they
//! carry much of the load there: a booking that weighed each run by its load would charge a job
//! the large runs' values at the spikes' slots and the tail, where the charge takes what nine
//! runs in ten held. The long runs end within the first span of the tail (128 s to 160 s), so
//! every age past 128 s that the class reaches is reached by all twenty runs that last past 128 s.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobRecord};
use js_sched::RefusalKind;
use js_sizing::{MEMORY_SLOTS, TAIL_SLOT};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources, Shape};

use super::super::curve_room::LiveJob;
use super::booking_of;
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes};

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

/// What host `a` reads in use beside its jobs before a walk: 1 GiB.
const USED: u64 = GIB;

/// `secs` seconds as the parts `(seconds, MiB)` in order, a point a second.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect()
}

/// The runs of `sdk`, each its seconds a point and its points, in the order they are taught: the
/// large ones first, so the last sixteen, which the held-out check scores, are runs within what
/// the class charged them.
fn sdk_runs() -> Vec<(u32, Vec<u32>)> {
    let mut runs = vec![(8, series(&[(8, 1_024), (11, 10_240)])); 2];
    for i in 0..12 {
        let at = 10 + (i / 2) * 4;
        runs.push((1, series(&[(at, 1_024), (4, 10_240), (46 - at, 1_024)])));
    }
    runs.extend(vec![(2, series(&[(30, 1_024), (40, 3_072)])); 18]);
    for i in (0..32).rev() {
        let peak = 2_048 + u32::try_from(i).unwrap() * 32;
        runs.push((1, series(&[(10, 1_024), (10 + (i % 6) * 15, peak)])));
    }
    runs
}

/// An engine in mode `curves` over host `a`, whose agent reports its 256 GiB as the cap of its
/// jobs (so under `on` the walk judges its memory by its jobs' charges), taught `runs` of `class`
/// (each its seconds a point and its points).
fn world(curves: Curves, class: &str, runs: &[(u32, Vec<u32>)]) -> (Engine, Tables) {
    world_of(curves, capped_shape(88_000, 256 * GIB), class, runs)
}

/// [`world`] with host `a` of `shape`.
fn world_of(
    curves: Curves,
    shape: Shape,
    class: &str,
    runs: &[(u32, Vec<u32>)],
) -> (Engine, Tables) {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    engine.host_up(&host("a"), &shape, at(0));
    let tables = Tables::new();
    for (n, (every, points)) in runs.iter().enumerate() {
        let id = format!("{class}-{n:02}");
        let job = memory_run_at(&tables, (&id, class), (*every, points));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
    (engine, tables)
}

/// Host `a` as the walk offers it, held to `room` of memory.
fn open(room: u64) -> BTreeMap<HostId, OpenHost> {
    let capacity = Capacity {
        cpu_millis: 88_000,
        memory_bytes: room,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    BTreeMap::from([(host("a"), offer)])
}

/// Host `a` is read at the walk's time with `used` in use.
fn hear(engine: &mut Engine, used: u64) {
    let reading = NodeLoad {
        seq: 1,
        mono_usec: 5_000_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    };
    engine.heard(&host("a"), Some(&reading), at(NOW_MS));
}

/// What a queued job of `class` books flat: the memory a walk in mode `off` gives it.
fn flat_of(class: &str, runs: &[(u32, Vec<u32>)]) -> u64 {
    let (mut engine, tables) = world(Curves::Off, class, runs);
    let probe = queued_of(&tables, "probe", class);
    let room = open(256 * GIB);
    engine.set_room(Room::of(&room, &[]));
    let (decided, _) = engine.walk_jobs(&[probe], &room, at(NOW_MS));
    match decided[0].2 {
        Booked::Shape { memory_bytes, .. } => memory_bytes,
        Booked::WholeHost => unreachable!("a job of a class books a shape"),
    }
}

/// The job `name` of `class` (its record `model`), booking `flat`, live on host `a` and started
/// `age_ms` before [`NOW_MS`].
fn running(engine: &mut Engine, name: &str, (model, flat): (&JobRecord, u64), age_ms: u64) {
    let job = js_jobs::JobId::parse(name).unwrap();
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: flat,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &host("a"), booked, Vec::new(), false);
    let mut bits = [0u8; 16];
    bits[..name.len()].copy_from_slice(name.as_bytes());
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: host("a"),
        flat_millis: 1_000,
        memory_bytes: flat,
        key: None,
        kind: None,
        memory_key: Some(JobSizes::key_of(model)),
        memory_class: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - age_ms),
    };
    engine.book.live.insert(job, held);
}

/// Asserts that, with fifteen jobs of `sdk` 0 to 19.6 s old on host `a` (on a slot's edge and
/// partway into one) and a reading of 200 GiB at the walk, the shadow projects the host at every
/// slot as its charge is (each job's row ahead and the reading beyond the jobs' charges now), and
/// that the tail slot charges each job at least 3 GiB, the 90th percentile of the peaks after
/// 128 s of the twenty runs that lasted past it. Catches a shadow that projects a running job by
/// the load-weighted booking of the slot it will be in (the two long runs' 10 GiB at the tail),
/// one that does not hold a job partway into a slot at the next slot's figure as the charge does,
/// and a residual measured against other figures than the charge's.
#[test]
fn the_shadow_projects_a_host_as_its_charge_at_every_slot() {
    let runs = sdk_runs();
    let flat = flat_of("sdk", &runs);
    let (mut engine, tables) = world(Curves::On, "sdk", &runs);
    let model = queued_of(&tables, "model", "sdk");
    for n in 0..15 {
        running(
            &mut engine,
            &format!("run-{n:02}"),
            (&model, flat),
            n * 1_400,
        );
    }
    hear(&mut engine, 200 * GIB);
    engine.set_room(Room::of(&open(256 * GIB), &[]));
    let (decided, _) = engine.walk_jobs(&[], &open(256 * GIB), at(NOW_MS));
    assert!(decided.is_empty());
    let charge = &engine.remaining.charges[&host("a")];
    let table = &engine.memory.tables[&host("a")];
    assert_eq!(charge.leases, 0);
    assert_eq!(table.held.len(), MEMORY_SLOTS);
    for (slot, held) in table.held.iter().enumerate() {
        assert_eq!(held + table.residual, charge.held_at(slot), "slot {slot}");
    }
    let tail = charge.jobs[TAIL_SLOT];
    assert!(tail >= 15 * 3_072 * MIB, "{tail}");
}

/// Asserts that ten queued jobs of `sdk` on host `a`, held to what six of them fit beside its
/// reading at every slot and no more (its reading and six times the class's fullest slot from age
/// 0, which the flat booking caps no slot of), are placed six by the memory charge and the other
/// four not (host `a` refused the seventh as `memory-curve`; the walk offers no job behind a
/// refused one of the same size), and that the shadow fits each of the six (counted `same`, none
/// `later`, none admitted by the charge and refused by the shadow) and would refuse a seventh:
/// both place six. Catches a shadow that books a queued job by a percentile weighted by load,
/// which fits fewer than six, and one that adds a placed job's charge by other figures than the
/// ones it booked it by.
#[test]
fn ten_jobs_of_one_class_on_a_host_that_fits_six_are_placed_six_by_both() {
    let runs = sdk_runs();
    let flat = flat_of("sdk", &runs);
    let (mut engine, tables) = world(Curves::On, "sdk", &runs);
    let queued: Vec<JobRecord> = (0..10)
        .map(|n| queued_of(&tables, &format!("new-{n:02}"), "sdk"))
        .collect();
    let key = JobSizes::key_of(&queued[0]);
    let age0 = engine.age0_charge(Some(&key), flat, at(NOW_MS));
    let fullest = age0.iter().copied().max().unwrap();
    assert!(fullest < flat, "{fullest} {flat}");
    let room = USED + 6 * fullest;
    hear(&mut engine, USED);
    engine.set_room(Room::of(&open(room), &[]));
    let (decided, _) = engine.walk_jobs(&queued, &open(room), at(NOW_MS));
    let refused = engine.take_refused();
    assert_eq!(decided.len(), 6);
    assert_eq!(refused.count(&host("a"), RefusalKind::MemoryCurve), 1);
    let view = engine.memory_shadow_view().unwrap();
    let verdicts = (view.same, view.later, view.on_admitted_shadow_refused);
    assert_eq!(verdicts, (6, 0, 0));
    let curve = engine.memory_curve(&key, flat, at(NOW_MS));
    assert!(curve.is_some());
    let booking = booking_of(curve.as_ref(), flat);
    assert_eq!(booking, age0);
    let table = &engine.memory.tables[&host("a")];
    assert!(table.first_over(&booking).is_some());
}

/// Asserts the count of placements the memory charge admitted and the shadow refused: a class of
/// eight runs (2 GiB for 20 s) has a charge from its first run but no curve in the shadow (fewer
/// than sixteen scored runs), which books it flat. Host `a` is held to its reading and the
/// charge's fullest slot with 100 MiB to spare, or to the job's flat booking where that is more:
/// room for the charge beside the reading, and for the flat booking alone, but not for the flat
/// booking beside the reading. The job is placed. Under `on` the charge judged the host and
/// admitted it and the shadow refused it: `later` and the count are 1. Under `on` on the same host
/// whose agent reports no memory cap, and under `shadow`, the room placed it by its flat test and
/// nothing judged the host's memory by the charge: `later` is 1 and the count 0. Catches a count
/// of every `later`, and a count of a placement the charge did not judge.
#[test]
fn a_job_the_charge_admits_and_the_shadow_refuses_is_counted_apart() {
    let runs = vec![(1, series(&[(20, 2_048)])); 8];
    let flat = flat_of("few", &runs);
    let uncapped = || {
        let caps = BTreeMap::from([("arch".to_owned(), "x86_64".to_owned())]);
        Shape::new(Resources::new(88_000, 256 * GIB, 0, None).unwrap(), caps)
    };
    let worlds = [
        (Curves::On, capped_shape(88_000, 256 * GIB)),
        (Curves::On, uncapped()),
        (Curves::Shadow, capped_shape(88_000, 256 * GIB)),
    ];
    let mut counts = Vec::new();
    for (curves, shape) in worlds {
        let (mut engine, tables) = world_of(curves, shape, "few", &runs);
        let job = queued_of(&tables, "few-new", "few");
        let key = JobSizes::key_of(&job);
        assert!(engine.memory_curve(&key, flat, at(NOW_MS)).is_none());
        let age0 = engine.age0_charge(Some(&key), flat, at(NOW_MS));
        let fullest = age0.iter().copied().max().unwrap();
        assert!(fullest + 100 * MIB < flat, "{fullest} {flat}");
        let room = (USED + fullest + 100 * MIB).max(flat);
        hear(&mut engine, USED);
        engine.set_room(Room::of(&open(room), &[]));
        let (decided, _) = engine.walk_jobs(&[job], &open(room), at(NOW_MS));
        assert_eq!(decided.len(), 1);
        let view = engine.memory_shadow_view().unwrap();
        counts.push((view.later, view.on_admitted_shadow_refused));
    }
    assert_eq!(counts, [(1, 1), (1, 0), (1, 0)]);
}

/// Host `a`'s agent reports at 1 s before the walk that each named job of it holds `bytes`.
fn report(engine: &mut Engine, names: &[&str], bytes: u64) {
    let memory = names
        .iter()
        .map(|name| ((*name).to_owned(), bytes))
        .collect();
    engine.jobs_memory_heard(&host("a"), &memory, at(NOW_MS - 1_000));
}

/// Asserts that, with three jobs of `sdk` on host `a` (0, 1.4 s and 30 s old) the middle one of
/// which reports holding 3686 MiB (more than its row at its young slots, less than its row at
/// the tail and than its flat booking of 3840 MiB), and a reading of 40 GiB, the shadow projects
/// the host at every slot as its charge is, the reporting job at least 3686 MiB at every slot
/// ahead in both. Catches a shadow that projects a job that reports more than its row at its row,
/// which carries the excess once in its residual and charges the slots ahead the row again.
#[test]
fn a_job_that_reports_more_than_its_row_is_projected_by_both_at_what_it_holds() {
    let runs = sdk_runs();
    let flat = flat_of("sdk", &runs);
    assert_eq!(flat, 3_840 * MIB);
    let (mut engine, tables) = world(Curves::On, "sdk", &runs);
    let model = queued_of(&tables, "model", "sdk");
    for (name, age_ms) in [("run-00", 0), ("run-01", 1_400), ("run-02", 30_000)] {
        running(&mut engine, name, (&model, flat), age_ms);
    }
    report(&mut engine, &["run-01"], 3_686 * MIB);
    hear(&mut engine, 40 * GIB);
    engine.set_room(Room::of(&open(256 * GIB), &[]));
    let (decided, _) = engine.walk_jobs(&[], &open(256 * GIB), at(NOW_MS));
    assert!(decided.is_empty());
    let charge = &engine.remaining.charges[&host("a")];
    let table = &engine.memory.tables[&host("a")];
    for (slot, held) in table.held.iter().enumerate() {
        assert_eq!(held + table.residual, charge.held_at(slot), "slot {slot}");
        assert!(*held >= 3_686 * MIB, "slot {slot}: {held}");
    }
}

/// Asserts that, with a job of `sdk` 200 s old (in its tail) on host `a` that reports holding
/// 8 GiB, a queued job of `sdk` is charged 8 GiB at its tail slot by the memory charge (the
/// report, past the flat booking of 3840 MiB and its row there, 3 GiB with the margin,
/// 3814.4 MiB) and booked the same by the shadow: the job is placed, counted `same`, and after
/// the walk the shadow's projection of the host is its charge at every slot, 16 GiB at the tail,
/// with the reading of 10 GiB netted of the 8 GiB the running job holds in both. Catches a shadow
/// that books a queued job at its class's row at its tail when the class's running jobs report
/// holding more there, and one that nets its reading by other figures than the charge's.
#[test]
fn a_class_whose_tail_job_reports_more_books_its_next_job_at_that_in_both() {
    let runs = sdk_runs();
    let flat = flat_of("sdk", &runs);
    let (mut engine, tables) = world(Curves::On, "sdk", &runs);
    let model = queued_of(&tables, "model", "sdk");
    running(&mut engine, "run-00", (&model, flat), 200_000);
    report(&mut engine, &["run-00"], 8 * GIB);
    let queued = queued_of(&tables, "new-00", "sdk");
    let key = JobSizes::key_of(&queued);
    hear(&mut engine, 10 * GIB);
    engine.set_room(Room::of(&open(256 * GIB), &[]));
    let (decided, _) = engine.walk_jobs(&[queued], &open(256 * GIB), at(NOW_MS));
    assert_eq!(decided.len(), 1);
    let age0 = engine.age0_charge(Some(&key), flat, at(NOW_MS));
    assert!(age0[TAIL_SLOT - 1] < flat);
    assert_eq!(age0[TAIL_SLOT], 8 * GIB);
    let view = engine.memory_shadow_view().unwrap();
    assert_eq!((view.same, view.later), (1, 0));
    let charge = &engine.remaining.charges[&host("a")];
    let table = &engine.memory.tables[&host("a")];
    for (slot, held) in table.held.iter().enumerate() {
        assert_eq!(held + table.residual, charge.held_at(slot), "slot {slot}");
    }
    assert_eq!(table.held[TAIL_SLOT], 16 * GIB);
    assert_eq!((table.residual, charge.residual), (2 * GIB, 2 * GIB));
}
