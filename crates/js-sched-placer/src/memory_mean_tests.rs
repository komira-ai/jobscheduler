//! The mean memory charge (`docs/design/memory-host-charge.md`, section 1): what each live job
//! adds to its host's charge `H` over the rest of its life (its remaining row) and what a queued
//! job is tested by from age 0 (the same row), read from the charge
//! a walk keeps of a swap-backed host with a fresh reading (the rig's capped hosts) and from
//! [`Engine::remaining_age0`]. Every walk is a whole walk over open hosts at a farm time the test
//! sets, two half-lives after the store's clock starts; a run that ends within a few minutes
//! before the walk weighs 1, and one that ended a half-life before weighs a half. The tests give
//! a row of charges as runs of slots by `row`.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, Needs};
use js_sizing::{HALF_LIFE_MS, MEMORY_SLOTS};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources};

use super::super::Engine;
use super::super::curve_room::LiveJob;
use super::super::memory_room::HostCharge;
use crate::curves::{CurveSettings, MemoryCurveHosts};
use crate::engine::Settings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::room::Room;
use crate::sizes::curve_rig::{booking, memory_run_at, peak_run, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes, class_name};

/// The farm time of the walks, in milliseconds: two half-lives.
const NOW_MS: u64 = 2 * HALF_LIFE_MS;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory of the scheduler's hosts: enough for every booking of the tests.
const BIG: u64 = 256 * GIB;

/// The memory the room holds each open host to.
const ROOM: u64 = 20 * GIB;

/// An engine in mode `curves` over hosts `a` and `b` of [`BIG`] each, whose agents report it as
/// their jobs' cap, with host `a` named for memory.
fn world(curves: Curves) -> (Engine, Tables) {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let curve = CurveSettings {
        memory_hosts: MemoryCurveHosts::new(BTreeSet::from([host("a")])),
        ..CurveSettings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(curve);
    for name in ["a", "b"] {
        engine.host_up(&host(name), &capped_shape(88_000, BIG), at(0));
    }
    (engine, Tables::new())
}

/// Teaches the engine's history a run `id` of `class` whose memory series is `points` MiB,
/// `every` seconds a point, ending at `end_ms` on the store's clock.
fn teach(
    engine: &mut Engine,
    tables: &Tables,
    (id, class): (&str, &str),
    (every, points): (u32, &[u32]),
    end_ms: u64,
) {
    let secs = u64::try_from(points.len()).unwrap() * u64::from(every);
    tables.set_ms(end_ms - secs * 1_000);
    let job = memory_run_at(tables, (id, class), (every, points));
    assert!(engine.sizes().observe(&job, run_booking()), "{id}");
}

/// Teaches `class` one run of each of `series`, a second a point, each ending a minute after the
/// one before and the last a minute before [`NOW_MS`]: they all weigh 1.
fn teach_all(engine: &mut Engine, tables: &Tables, class: &str, series: &[Vec<u32>]) {
    let count = u64::try_from(series.len()).unwrap();
    for (n, points) in series.iter().enumerate() {
        let id = format!("{class}-{n}");
        let end_ms = NOW_MS - (count - u64::try_from(n).unwrap()) * 60_000;
        teach(engine, tables, (&id, class), (1, points), end_ms);
    }
}

/// `secs` one-second points of `mib`.
fn held(secs: usize, mib: u32) -> Vec<u32> {
    vec![mib; secs]
}

/// The job `name` booking `flat` of memory, live on `on` as the pass holds it: of the class of
/// `class` (`None`: it named its memory) and `age_ms` old at [`NOW_MS`]. What it books.
fn live(
    engine: &mut Engine,
    (on, name): (&str, &str),
    (class, flat): (Option<&JobRecord>, u64),
    age_ms: u64,
) -> Booked {
    let (job, on) = (JobId::parse(name).unwrap(), host(on));
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: flat,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let mut bits = [0u8; 16];
    bits[..name.len()].copy_from_slice(name.as_bytes());
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: on,
        flat_millis: 1_000,
        memory_bytes: flat,
        key: None,
        kind: None,
        memory_key: class.map(JobSizes::key_of),
        memory_class: class.map(class_name),
        mean_keys: class.map(JobSizes::mean_keys_of),
        started_ms: Some(NOW_MS - age_ms),
    };
    engine.book.live.insert(job, held);
    booked
}

/// Host `on` is heard at `at_ms` with a reading that shows `used` bytes in use.
fn hear(engine: &mut Engine, on: &str, used: u64, at_ms: u64) {
    let reading = NodeLoad {
        seq: at_ms,
        mono_usec: at_ms * 1_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    };
    engine.heard(&host(on), Some(&reading), at(at_ms));
}

/// Host `on`'s agent reports, 1 s before [`NOW_MS`], that each of `jobs` holds its bytes.
fn report(engine: &mut Engine, on: &str, jobs: &[(&str, u64)]) {
    let held: BTreeMap<String, u64> = jobs
        .iter()
        .map(|(job, bytes)| ((*job).to_owned(), *bytes))
        .collect();
    engine.jobs_memory_heard(&host(on), &held, at(NOW_MS - 1_000));
}

/// The hosts `names`, each held to [`ROOM`].
fn open(names: &[&str]) -> BTreeMap<HostId, OpenHost> {
    let offer = || OpenHost {
        capacity: Some(Capacity {
            cpu_millis: 88_000,
            memory_bytes: ROOM,
            disk_bytes: 0,
            accelerators: 0,
            open_files: None,
        }),
        ..OpenHost::default()
    };
    names.iter().map(|name| (host(name), offer())).collect()
}

/// Walks `queued` over `a` and `b` at [`NOW_MS`], each held to [`ROOM`].
fn walk(engine: &mut Engine, queued: &[JobRecord]) {
    let open = open(&["a", "b"]);
    engine.set_room(Room::of(&open, &[]));
    engine.walk_jobs(queued, &open, at(NOW_MS));
}

/// Walks no job over `a` and `b` at [`NOW_MS`], to build their charges: what `on`'s live jobs add
/// to its mean charge at each slot ahead (`S(k)` of `H`).
fn jobs_of(engine: &mut Engine, on: &str) -> Vec<u64> {
    walk(engine, &[]);
    mean_of(engine, on).unwrap().jobs
}

/// The charge of host `on` as the last walk kept it: the mean charge, of a swap-backed host with
/// a fresh reading.
fn mean_of(engine: &Engine, on: &str) -> Option<HostCharge> {
    engine.remaining.charges.get(&host(on)).cloned()
}

/// A row given as runs of slots, `(slots, bytes)` each, in order, with 0 from there to the last
/// of the [`MEMORY_SLOTS`] slots.
fn row(parts: &[(usize, u64)]) -> Vec<u64> {
    let mut slots: Vec<u64> = parts
        .iter()
        .flat_map(|&(count, bytes)| std::iter::repeat_n(bytes, count))
        .collect();
    slots.resize(MEMORY_SLOTS, 0);
    slots
}

/// A queued job `id` of the tables that names `memory` bytes.
fn named(tables: &Tables, id: &str, memory: u64) -> JobRecord {
    let needs = Needs::Shape(Resources::new(1_000, memory, 0, None).unwrap());
    tables.submit_with(id, needs, 600)
}

/// Asserts a job is charged exactly its remaining row, with no margin: four runs of `rise` hold
/// 1000 MiB for 10 s and then 3000 MiB for 10 s, and a job of the class that started at the walk
/// is charged what the runs held at each age ahead, 1000 MiB for five slots and 3000 MiB for five
/// (the growth to 3000 MiB is charged at the slots it is made in), and nothing after. Catches a
/// margin on the row (`x1.2 + 128 MiB`: 3728 MiB), the runs' later peak charged from the first
/// slot (3000 MiB for ten slots) and a charge kept after its runs ended.
#[test]
fn a_job_is_charged_exactly_its_remaining_row() {
    let (mut engine, tables) = world(Curves::Shadow);
    let rise = [held(10, 1000), held(10, 3000)].concat();
    teach_all(&mut engine, &tables, "rise", &vec![rise; 4]);
    let model = queued_of(&tables, "rise-model", "rise");
    live(&mut engine, ("a", "rise-new"), (Some(&model), 8 * GIB), 0);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let expected = row(&[(5, 1000 * MIB), (5, 3000 * MIB)]);
    assert_eq!(jobs_of(&mut engine, "a"), expected);
}

/// Asserts a class-mate's higher report does not raise another job's charge: the class `steady`
/// holds 1 GiB for 20 s in each of its four runs; a job of it 10 s old runs on `a`, and one 200 s
/// old runs on `b` and reports holding 50 GiB. The job on `a` is charged its remaining row, 1 GiB for
/// five slots and nothing after. Catches a class live floor, which would charge the job on `a` the
/// 50 GiB from the slot it turns 128 s old.
#[test]
fn a_class_mate_s_higher_report_does_not_raise_another_job_s_charge() {
    let (mut engine, tables) = world(Curves::Shadow);
    teach_all(&mut engine, &tables, "steady", &vec![held(20, 1024); 4]);
    let model = queued_of(&tables, "steady-model", "steady");
    live(&mut engine, ("a", "young"), (Some(&model), 2 * GIB), 10_000);
    live(&mut engine, ("b", "old"), (Some(&model), 2 * GIB), 200_000);
    report(&mut engine, "b", &[("old", 50 * GIB)]);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", 51 * GIB, NOW_MS - 1_000);
    assert_eq!(jobs_of(&mut engine, "a"), row(&[(5, GIB)]));
}

/// Asserts a job above its remaining row is charged its report at slot 0: four runs of `flat` hold
/// 1000 MiB for 60 s, and a job of it 10 s old reports holding 1100 MiB. It is charged 1100 MiB
/// while every run still ran, to its 60th second, and nothing after. Catches a report not taken
/// (1000 MiB) and a margin, which would charge it 1328 MiB at slot 0 whatever it reports.
#[test]
fn a_job_above_its_mean_row_is_charged_its_report_at_slot_0() {
    let (mut engine, tables) = world(Curves::Shadow);
    teach_all(&mut engine, &tables, "flat", &vec![held(60, 1000); 4]);
    let model = queued_of(&tables, "flat-model", "flat");
    live(&mut engine, ("a", "above"), (Some(&model), 2 * GIB), 10_000);
    report(&mut engine, "a", &[("above", 1100 * MIB)]);
    hear(&mut engine, "a", 2 * GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let charged = jobs_of(&mut engine, "a");
    assert_eq!(charged[0], 1100 * MIB);
    assert_eq!(charged, row(&[(25, 1100 * MIB)]));
}

/// Asserts a job's report is not carried past its class's last run: two runs of `mixed` hold
/// 1 GiB for 20 s and two for 60 s, and a job of it 10 s old reports holding 3 GiB. It is charged
/// the 3 GiB while every run ran, 1.5 GiB (its report by the half of the runs still running,
/// above their remaining row of 512 MiB) until the last run's end, and nothing from there. Catches
/// a report charged at every slot (3 GiB for half an hour) and a report not lowered as runs end.
#[test]
fn a_report_is_not_carried_past_the_class_s_last_run() {
    let (mut engine, tables) = world(Curves::Shadow);
    let (short, long) = (held(20, 1024), held(60, 1024));
    let series = [short.clone(), long.clone(), short, long];
    teach_all(&mut engine, &tables, "mixed", &series);
    let model = queued_of(&tables, "mixed-model", "mixed");
    live(
        &mut engine,
        ("a", "holder"),
        (Some(&model), 2 * GIB),
        10_000,
    );
    report(&mut engine, "a", &[("holder", 3 * GIB)]);
    hear(&mut engine, "a", 3 * GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let expected = row(&[(5, 3 * GIB), (20, 3 * GIB / 2)]);
    assert_eq!(jobs_of(&mut engine, "a"), expected);
}

/// Asserts a class with two kept runs is charged their weighted mean, not the larger: one run of
/// `pair` held 4000 MiB for 20 s and ended a half-life and a few seconds before the walk, so it
/// weighs a half (a weight steps by a 64th of a half-life, so ending exactly a half-life before
/// could weigh a little more); the other held 1000 MiB for 20 s and ended at the walk. A job of
/// the class that started at the walk is charged (4000 / 2 + 1000) / 1.5 = 2000 MiB for ten
/// slots and nothing after. Catches a percentile of the runs (the larger one) and runs counted
/// alike whatever their age (2500 MiB).
#[test]
fn a_class_with_two_kept_runs_is_charged_their_weighted_mean_not_the_larger() {
    let (mut engine, tables) = world(Curves::Shadow);
    let (old, new) = (held(20, 4000), held(20, 1000));
    teach(
        &mut engine,
        &tables,
        ("pair-0", "pair"),
        (1, &old),
        HALF_LIFE_MS - 10_000,
    );
    teach(&mut engine, &tables, ("pair-1", "pair"), (1, &new), NOW_MS);
    let model = queued_of(&tables, "pair-model", "pair");
    live(&mut engine, ("a", "pair-new"), (Some(&model), 8 * GIB), 0);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    assert_eq!(jobs_of(&mut engine, "a"), row(&[(10, 2000 * MIB)]));
}

/// Asserts the population of a job's remaining row: two runs of `ends` hold 1200 MiB for 10 s and two
/// for 40 s. A job that started at the walk (on `a`) is charged 1200 MiB until 40 s, what the runs
/// still running at each age held there (the two short runs, ended at 10 s, are not counted after
/// it), and nothing after; a job 20 s old (on `b`), which the short runs did not reach, is charged
/// the long runs' 1200 MiB until they end and nothing after. Catches an ended run counted as 0
/// beside the runs still running (600 MiB from 10 s on `a`), a charge kept after the runs ended,
/// and a run short of the job's age counted in it.
#[test]
fn an_ended_run_is_left_out_and_so_is_a_run_short_of_the_job_s_age() {
    let (mut engine, tables) = world(Curves::Shadow);
    let (short, long) = (held(10, 1200), held(40, 1200));
    let series = [short.clone(), long.clone(), short, long];
    teach_all(&mut engine, &tables, "ends", &series);
    let model = queued_of(&tables, "ends-model", "ends");
    live(&mut engine, ("a", "ends-new"), (Some(&model), 8 * GIB), 0);
    live(
        &mut engine,
        ("b", "ends-old"),
        (Some(&model), 8 * GIB),
        20_000,
    );
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let young = row(&[(20, 1200 * MIB)]);
    assert_eq!(jobs_of(&mut engine, "a"), young);
    let older = mean_of(&engine, "b").unwrap().jobs;
    assert_eq!(older, row(&[(10, 1200 * MIB)]));
}

/// Asserts a slot is charged the largest of the ages it covers, not their mean: four runs of `step`
/// hold 1000 MiB for 10 s and then 3000 MiB for 10 s, and a job of it 1 s old is at the second of a
/// slot at every slot ahead, so each slot covers two of its ages. It is charged 1000 MiB for four
/// slots and 3000 MiB for six (the fifth covers its 9th and 10th seconds, the 10th in the high
/// part; the tenth its 19th and 20th, the runs holding 3000 MiB at the first) and nothing after.
/// Catches the mean of the ages a slot covers (2000 MiB at the fifth, 1500 MiB at the tenth), the
/// age it starts at alone (1000 MiB at the fifth) and a slot charged past the runs' end.
#[test]
fn a_slot_is_charged_the_largest_of_the_ages_it_covers() {
    let (mut engine, tables) = world(Curves::Shadow);
    let step = [held(10, 1000), held(10, 3000)].concat();
    teach_all(&mut engine, &tables, "step", &vec![step; 4]);
    let model = queued_of(&tables, "step-model", "step");
    live(
        &mut engine,
        ("a", "step-run"),
        (Some(&model), 8 * GIB),
        1_000,
    );
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let expected = row(&[(4, 1000 * MIB), (6, 3000 * MIB)]);
    assert_eq!(jobs_of(&mut engine, "a"), expected);
}

/// Asserts a flat figure is the mean of the ring: the class `plain` records no memory series, so
/// it keeps no memory run, and its three runs peaked at 1, 2 and 6 GiB. A job of it is charged
/// their mean, 3 GiB, at every slot. Catches the job's flat booking, 7.5 GiB, which it booked, and a
/// percentile of the peaks.
#[test]
fn a_flat_figure_is_the_mean_of_the_ring() {
    let (mut engine, tables) = world(Curves::Shadow);
    for (n, peak) in [GIB, 2 * GIB, 6 * GIB].into_iter().enumerate() {
        let job = peak_run(&tables, (&format!("plain-{n}"), "plain"), peak);
        assert!(
            engine.sizes().observe(&job, booking(2_000, 16 * GIB)),
            "{n}"
        );
    }
    let model = queued_of(&tables, "plain-model", "plain");
    let flat = 30 * 256 * MIB;
    live(
        &mut engine,
        ("a", "plain-run"),
        (Some(&model), flat),
        10_000,
    );
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    assert_eq!(jobs_of(&mut engine, "a"), vec![3 * GIB; MEMORY_SLOTS]);
}

/// Asserts a key never seen takes the server's cold memory: nothing was taught, so the class
/// `fresh`, its client and any fallback have no sample, and a job of it 10 s old on `a`, booked at
/// the cold memory (4 GiB), is charged 4 GiB at every slot, while a class-mate 200 s old on `b`
/// reports holding 10 GiB. Catches a class live floor (10 GiB from the slot the job turns
/// 128 s old) and a figure other than the cold memory.
#[test]
fn a_key_never_seen_takes_cold_memory_bytes() {
    let (mut engine, tables) = world(Curves::Shadow);
    let model = queued_of(&tables, "fresh-model", "fresh");
    live(
        &mut engine,
        ("a", "fresh-young"),
        (Some(&model), 4 * GIB),
        10_000,
    );
    live(
        &mut engine,
        ("b", "fresh-old"),
        (Some(&model), 4 * GIB),
        200_000,
    );
    report(&mut engine, "b", &[("fresh-old", 10 * GIB)]);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", 11 * GIB, NOW_MS - 1_000);
    assert_eq!(jobs_of(&mut engine, "a"), vec![4 * GIB; MEMORY_SLOTS]);
}

/// Asserts what the host's charge holds beside its jobs and what a job past every kept run is
/// charged: on `a`, a job of `short` (four runs of 1 GiB for 20 s) 50 s old has outlived them and
/// reports 1536 MiB, so it is charged its report at every slot; a job that named 4 GiB and started
/// a minute before the walk is charged it at every slot whatever it reports (5 GiB); a job of
/// `short` that started at the walk is charged its mean row and is not in the reading. The
/// reading shows 10 GiB: `R` is what it shows beyond what the jobs it saw hold, at most their
/// charge now (1536 MiB, and 4 GiB of the 5 GiB reported), 4.5 GiB. A job past every run with
/// no report is charged its flat figure, the mean of its class's peaks (1 GiB), on `b`. Catches a
/// job past its runs charged nothing, a named job charged other than what it named, a reading
/// netted of a report above the charge (`H(0)` below the reading), and a job started since the
/// reading netted from it.
#[test]
fn the_charge_holds_the_residual_and_jobs_without_a_mean_row() {
    let (mut engine, tables) = world(Curves::Shadow);
    teach_all(&mut engine, &tables, "short", &vec![held(20, 1024); 4]);
    let model = queued_of(&tables, "short-model", "short");
    live(&mut engine, ("a", "past"), (Some(&model), 2 * GIB), 50_000);
    live(&mut engine, ("a", "named"), (None, 4 * GIB), 60_000);
    live(&mut engine, ("a", "new"), (Some(&model), 2 * GIB), 0);
    live(&mut engine, ("b", "quiet"), (Some(&model), 2 * GIB), 50_000);
    report(
        &mut engine,
        "a",
        &[("past", 1536 * MIB), ("named", 5 * GIB)],
    );
    hear(&mut engine, "a", 10 * GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let jobs = jobs_of(&mut engine, "a");
    let fixed = 1536 * MIB + 4 * GIB;
    assert_eq!(jobs[..10], vec![fixed + GIB; 10]);
    assert_eq!(jobs[10..], vec![fixed; MEMORY_SLOTS - 10]);
    let charge = mean_of(&engine, "a").unwrap();
    assert_eq!((charge.leases, charge.residual), (0, 10 * GIB - fixed));
    assert_eq!(charge.limit, ROOM);
    assert_eq!(mean_of(&engine, "b").unwrap().jobs, vec![GIB; MEMORY_SLOTS]);
}

/// Asserts what a queued job is tested by from age 0: four runs of `rise` hold 1000 MiB for 10 s and
/// then 3000 MiB for 10 s, and a walk over a queued job of `rise`, one that names 6 GiB and one of
/// the class `fresh` (no run of its own) charges them, at the walk, its remaining row from age 0
/// (1000 MiB for five slots, 3000 MiB for five, nothing after: every run lasts 20 s, so its mean
/// row is the same), the 6 GiB it named at every slot, and,
/// as no run of its class gives `fresh` a row, its client's mean peak, 3000 MiB (the client's
/// history holds the runs of `rise`), at every slot rather than the 4 GiB it books. Catches a
/// queued job charged a margin, a named memory replaced by its class's row, and a class with no
/// run charged nothing or its booking.
#[test]
fn a_queued_job_is_charged_its_remaining_row_from_age_0() {
    let (mut engine, tables) = world(Curves::Shadow);
    let rise = [held(10, 1000), held(10, 3000)].concat();
    teach_all(&mut engine, &tables, "rise", &vec![rise; 4]);
    let waiting = queued_of(&tables, "rise-waiting", "rise");
    let big = named(&tables, "big", 6 * GIB);
    let fresh = queued_of(&tables, "fresh-waiting", "fresh");
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    walk(&mut engine, &[waiting.clone(), big.clone(), fresh.clone()]);
    let now = at(NOW_MS);
    let (by_class, _) = engine.remaining_age0(&waiting.id, 8 * GIB, now);
    assert_eq!(by_class, row(&[(5, 1000 * MIB), (5, 3000 * MIB)]));
    let (by_name, _) = engine.remaining_age0(&big.id, 6 * GIB, now);
    assert_eq!(by_name, vec![6 * GIB; MEMORY_SLOTS]);
    let (unseen, _) = engine.remaining_age0(&fresh.id, 4 * GIB, now);
    assert_eq!(unseen, vec![3000 * MIB; MEMORY_SLOTS]);
}
