//! The mean memory charge in shadow (`docs/design/memory-host-charge.md`, section 6, step B):
//! what each live job adds to its host's charge `H` by the mean charge, and what the walk counts
//! and logs of the placements it would have made. Every walk is a whole walk over open hosts at a
//! farm time the test sets, two half-lives after the store's clock starts; a run that ends within
//! a few minutes before the walk weighs 1, and one that ended a half-life before weighs a half.
//! The tests give a row of charges as runs of slots by `row`.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, Needs};
use js_sizing::{HALF_LIFE_MS, MEMORY_SLOTS};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources};

use super::super::Engine;
use super::super::curve_room::LiveJob;
use super::super::memory_room::HostCharge;
use super::MeanPass;
use crate::curves::{CurveSettings, MemoryCurveHosts};
use crate::engine::Settings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::room::Room;
use crate::sizes::curve_rig::{
    booking, capture_targets, memory_run_at, peak_run, queued_of, run_booking,
};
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

/// Walks `queued` over `open` at `now_ms`, its room holding `booked` (host and booking of each):
/// each placement as `job@host`, in the order the walk made them.
fn walk(
    engine: &mut Engine,
    queued: &[JobRecord],
    (open, booked): (&BTreeMap<HostId, OpenHost>, &[(&str, Booked)]),
    now_ms: u64,
) -> Vec<String> {
    let mut room = Room::of(open, &[]);
    booked
        .iter()
        .for_each(|(on, booked)| room.add(&host(on), *booked));
    engine.set_room(room);
    let (decided, _) = engine.walk_jobs(queued, open, at(now_ms));
    let placed = decided.into_iter();
    placed
        .map(|(job, on, _, _)| format!("{job}@{on}"))
        .collect()
}

/// Walks no job over `a` and `b` at [`NOW_MS`], to build their charges: what `on`'s live jobs add
/// to its mean charge at each slot ahead (`S(k)` of `H`).
fn jobs_of(engine: &mut Engine, on: &str) -> Vec<u64> {
    walk(engine, &[], (&open(&["a", "b"]), &[]), NOW_MS);
    mean_of(engine, on).unwrap().jobs
}

/// The mean charge of host `on` as the last walk left it.
fn mean_of(engine: &Engine, on: &str) -> Option<HostCharge> {
    engine.memory.mean.charges.get(&host(on)).cloned()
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

/// The lines of the mean charge among `lines`.
fn mean_lines(lines: Vec<String>) -> Vec<String> {
    let ours = |line: &String| line.contains("mean memory charge");
    lines.into_iter().filter(ours).collect()
}

/// The line a walk logs of what it counted of the mean charge.
fn pass_line(pass: MeanPass) -> String {
    format!(
        " INFO js_sched_placer::sizes::profile: placement curves: what the mean memory charge would have placed in this pass sooner={} sooner_ms={} later={} same={} would_place={} would_place_mib={}",
        pass.sooner,
        pass.sooner_ms,
        pass.later,
        pass.same,
        pass.would_place,
        pass.would_place_bytes / MIB
    )
}

/// Asserts a job is charged exactly its mean row, with no margin: four runs of `rise` hold
/// 1000 MiB for 10 s and then 3000 MiB for 10 s, and a job of the class that started at the walk
/// is charged 1000 MiB for five slots, 3000 MiB for five and nothing after. Catches the margin of
/// today's charge (`x1.2 + 128 MiB`: 1328 MiB and then 3728 MiB) and a charge kept after its runs
/// ended.
#[test]
fn a_job_is_charged_exactly_its_mean_row() {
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
/// old runs on `b` and reports holding 50 GiB. The job on `a` is charged its mean row, 1 GiB for
/// five slots and nothing after. Catches the class live floor of today's charge, which charges the
/// job on `a` the 50 GiB from the slot it turns 128 s old.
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

/// Asserts a job above its mean row is charged its report at slot 0: four runs of `flat` hold
/// 1000 MiB for 60 s, and a job of it 10 s old reports holding 1100 MiB. It is charged 1100 MiB
/// while every run still ran, to its 60th second, and nothing after. Catches a report not taken
/// (1000 MiB) and today's margin, which charges it 1328 MiB at slot 0 whatever it reports.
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
/// above their mean row of 512 MiB) until the last run's end, and nothing from there. Catches
/// today's report at every slot (3 GiB for half an hour) and a report not lowered as runs end.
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
/// the class that started at the walk is charged (4000 / 2 + 1000) / 1.5 = 2000 MiB for ten slots and nothing after. Catches today's
/// 90th percentile (the larger run, with the margin) and runs counted alike whatever their age
/// (2500 MiB).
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

/// Asserts the population of a job's mean row: two runs of `ends` hold 1200 MiB for 10 s and two
/// for 40 s. A job that started at the walk (on `a`) is charged 1200 MiB for five slots, then
/// 600 MiB until 40 s, as the two runs that had ended count 0, and nothing after; a job 20 s old
/// (on `b`), which the short runs did not reach, is charged the long runs' 1200 MiB until they end
/// and nothing after. Catches today's 90th percentile (1200 MiB with the margin from 10 s), an
/// ended run left out of the mean, and a run short of the job's age counted in it (600 MiB on `b`).
#[test]
fn an_ended_run_counts_0_and_a_run_short_of_the_job_s_age_is_left_out() {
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
    let young = row(&[(5, 1200 * MIB), (15, 600 * MIB)]);
    assert_eq!(jobs_of(&mut engine, "a"), young);
    let older = mean_of(&engine, "b").unwrap().jobs;
    assert_eq!(older, row(&[(10, 1200 * MIB)]));
}

/// Asserts a slot that covers several ages takes their mean: four runs of `step` hold 1000 MiB for
/// 10 s and then 3000 MiB for 10 s, and a job of it 1 s old spans two slots of its age at every
/// slot ahead. It is charged 1000 MiB for four slots, 2000 MiB where it crosses into the high part,
/// 3000 MiB for four slots, 1500 MiB where it crosses past the runs' end, and nothing after.
/// Catches today's largest of the ages a slot covers (3000 MiB with the margin at the fifth slot
/// and the tenth).
#[test]
fn a_slot_that_covers_several_ages_takes_their_mean() {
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
    let expected = row(&[
        (4, 1000 * MIB),
        (1, 2000 * MIB),
        (4, 3000 * MIB),
        (1, 1500 * MIB),
    ]);
    assert_eq!(jobs_of(&mut engine, "a"), expected);
}

/// Asserts a flat figure is the mean of the ring: the class `plain` records no memory series, so
/// it keeps no memory run, and its three runs peaked at 1, 2 and 6 GiB. A job of it is charged
/// their mean, 3 GiB, at every slot. Catches today's flat booking, 7.5 GiB (the 95th percentile of
/// the peaks with the margin, rounded up), which the job booked.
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
/// reports holding 10 GiB. Catches today's class live floor (10 GiB from the slot the job turns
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

/// Asserts the placements the mean charge would have made: on `a` (held to 20 GiB), a job of
/// `short` 50 s old books 12 GiB flat and reports holding 1 GiB, and the reading shows 3 GiB, so
/// the mean charge `H` is 3 GiB at every slot. A queued job naming 10 GiB is refused by the flat
/// booking (12 + 10 GiB) and fits `H` (3 + 10 GiB): the walk places nothing, counts it as one the
/// mean charge would have placed, with its 10 GiB, and logs it; a queued job naming 30 GiB fits
/// neither and is not counted. Ten seconds on, the running job has ended, the flat booking places
/// the first job, and it is counted sooner by 10 000 ms and logged. A walk that judges no job logs
/// nothing. Catches a job the mean charge fits left uncounted, a job it does not fit counted, a
/// sooner placement counted the same, and a time not kept from the first walk.
#[test]
fn a_job_only_the_mean_charge_fits_is_counted_and_then_placed_sooner() {
    let (mut engine, tables) = world(Curves::Shadow);
    teach_all(&mut engine, &tables, "short", &vec![held(20, 1024); 4]);
    let model = queued_of(&tables, "short-model", "short");
    let booked = live(&mut engine, ("a", "big"), (Some(&model), 12 * GIB), 50_000);
    report(&mut engine, "a", &[("big", GIB)]);
    hear(&mut engine, "a", 3 * GIB, NOW_MS - 1_000);
    let waiting = named(&tables, "waiting", 10 * GIB);
    let huge = named(&tables, "huge", 30 * GIB);
    let only_a = open(&["a"]);
    let (lines, _guard) = capture_targets();
    let queue = [waiting.clone(), huge.clone()];
    let first = walk(&mut engine, &queue, (&only_a, &[("a", booked)]), NOW_MS);
    assert_eq!(first, Vec::<String>::new());
    let counted = MeanPass {
        would_place: 1,
        would_place_bytes: 10 * GIB,
        ..MeanPass::default()
    };
    assert_eq!(engine.memory.mean.pass, counted);
    assert_eq!(mean_of(&engine, "a").unwrap().jobs, vec![GIB; MEMORY_SLOTS]);
    engine.job_failed(&JobId::parse("big").unwrap());
    engine.book.live.clear();
    hear(&mut engine, "a", 3 * GIB, NOW_MS + 9_000);
    let second = walk(&mut engine, &[waiting], (&only_a, &[]), NOW_MS + 10_000);
    assert_eq!(second, ["waiting@a"]);
    let sooner = MeanPass {
        sooner: 1,
        sooner_ms: 10_000,
        ..MeanPass::default()
    };
    assert_eq!(engine.memory.mean.pass, sooner);
    assert_eq!(
        mean_of(&engine, "a").unwrap().jobs,
        vec![10 * GIB; MEMORY_SLOTS]
    );
    walk(&mut engine, &[], (&only_a, &[]), NOW_MS + 20_000);
    let said = mean_lines(lines.taken());
    assert_eq!(said, [pass_line(counted), pass_line(sooner)]);
}

/// Asserts the placements the mean charge would not have made, and those it would have made the
/// same: on `a`, a job that named 4 GiB started a minute before the walk and the reading shows
/// 15 GiB, so `H` is 15 GiB at every slot (4 GiB of the job, 11 GiB beyond it); a queued job
/// naming 10 GiB fits the flat booking (4 + 10 GiB of 20 GiB) and is placed there, over `H`
/// (15 + 10 GiB): counted later, and added to `H`. A job placed on `b`, which has no fresh
/// reading and so no mean charge, is counted the same. Catches a reading left out of the mean
/// charge, a placement over it counted the same, and a host with no charge judged.
#[test]
fn a_placement_over_the_mean_charge_is_later_and_one_on_a_host_with_no_charge_the_same() {
    let (mut engine, tables) = world(Curves::Shadow);
    let booked = live(&mut engine, ("a", "named"), (None, 4 * GIB), 60_000);
    hear(&mut engine, "a", 15 * GIB, NOW_MS - 1_000);
    let (lines, _guard) = capture_targets();
    let waiting = named(&tables, "waiting", 10 * GIB);
    let placed = walk(
        &mut engine,
        &[waiting],
        (&open(&["a"]), &[("a", booked)]),
        NOW_MS,
    );
    assert_eq!(placed, ["waiting@a"]);
    let later = MeanPass {
        later: 1,
        ..MeanPass::default()
    };
    assert_eq!(engine.memory.mean.pass, later);
    let charge = mean_of(&engine, "a").unwrap();
    assert_eq!(charge.jobs, vec![14 * GIB; MEMORY_SLOTS]);
    assert_eq!(charge.residual, 11 * GIB);
    let other = named(&tables, "other", 10 * GIB);
    let placed = walk(&mut engine, &[other], (&open(&["b"]), &[]), NOW_MS + 30_000);
    assert_eq!(placed, ["other@b"]);
    let same = MeanPass {
        same: 1,
        ..MeanPass::default()
    };
    assert_eq!(engine.memory.mean.pass, same);
    assert_eq!(mean_of(&engine, "b"), None);
    assert_eq!(
        mean_lines(lines.taken()),
        [pass_line(later), pass_line(same)]
    );
}

/// Asserts that on a host whose memory the walk judges by the memory charge (`a`, named, under
/// `on`), today's refusal is that charge's: nothing was taught, a job of the class `burst` 200 s
/// old on `b` reports holding 18 GiB, and `a`'s reading shows 3 GiB. A queued job of `burst` is
/// charged by the memory charge the class's live floor, 18 GiB, from 128 s ahead, so `a` refuses
/// it (3 + 18 GiB of 20 GiB); the mean charge charges it the cold memory, 4 GiB, and fits it
/// (3 + 4 GiB): the walk places nothing and counts it as one the mean charge would have placed.
/// Catches a judged host's refusal by the memory charge not read as today's refusal.
#[test]
fn a_job_the_memory_charge_refuses_on_a_judged_host_and_the_mean_fits_is_counted() {
    let (mut engine, tables) = world(Curves::On);
    let model = queued_of(&tables, "burst-model", "burst");
    live(
        &mut engine,
        ("b", "burst-old"),
        (Some(&model), 4 * GIB),
        200_000,
    );
    report(&mut engine, "b", &[("burst-old", 18 * GIB)]);
    hear(&mut engine, "a", 3 * GIB, NOW_MS - 1_000);
    let queued = queued_of(&tables, "burst-next", "burst");
    let placed = walk(&mut engine, &[queued], (&open(&["a"]), &[]), NOW_MS);
    assert_eq!(placed, Vec::<String>::new());
    assert!(engine.judges_memory(&host("a")));
    let counted = MeanPass {
        would_place: 1,
        would_place_bytes: 4 * GIB,
        ..MeanPass::default()
    };
    assert_eq!(engine.memory.mean.pass, counted);
}
