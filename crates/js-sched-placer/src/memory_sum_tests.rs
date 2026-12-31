//! The memory sum's terms (`docs/design/memory-host-charge.md`): what each live job adds to its
//! host's sum (its class's curve read from the age it is at, or its flat figure for as long as it
//! runs when its classes have kept no run or it has outlived every run, held at least at its own
//! fresh report until its curve ends), what
//! the host's reading adds beside them, and what a queued job is tested by from age 0
//! ([`Engine::queued_memory`]). They are read from the sum a walk keeps of a host with a fresh
//! reading (the rig's capped hosts). Every walk is a whole walk over open hosts at a farm time the
//! test sets, two half-lives after the store's clock starts; a run that ends within a few minutes
//! before the walk weighs 1, and one that ended a half-life before weighs a half. A class's runs
//! are one second a point of memory in MiB, so a term is exact to the second.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, Needs};
use js_sched::RefusalKind;
use js_sizing::{HALF_LIFE_MS, JobCurve, faded};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources};

use super::super::Engine;
use super::super::curve_room::LiveJob;
use super::super::memory_room::{FOR_LIFE_MS, HostCharge};
use crate::curves::{CurveSettings, MemoryCurveHosts};
use crate::engine::Settings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::room::Room;
use crate::sizes::curve_rig::{booking, memory_run_at, peak_run, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes, MeanKeys};

/// The farm time of the walks, in milliseconds: two half-lives.
pub(super) const NOW_MS: u64 = 2 * HALF_LIFE_MS;

const MIB: u64 = 1 << 20;
pub(super) const GIB: u64 = 1 << 30;

/// The memory of the scheduler's hosts: enough for every booking of the tests.
const BIG: u64 = 256 * GIB;

/// The memory the room holds each open host to.
const ROOM: u64 = 20 * GIB;

/// An engine in mode `curves` over hosts `a` and `b` of [`BIG`] each, whose agents report it as
/// their jobs' cap, with host `a` named for memory.
pub(super) fn world(curves: Curves) -> (Engine, Tables) {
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
/// `every` seconds a point, ending at `end_ms` on the clock of the history (the run is made in a
/// store of its own, so that its end is exactly `end_ms` whatever the runs before it did). The
/// shared store `tables` is moved on to `end_ms`.
pub(super) fn teach(
    engine: &mut Engine,
    tables: &Tables,
    (id, class): (&str, &str),
    (every, points): (u32, &[u32]),
    end_ms: u64,
) {
    let secs = u64::try_from(points.len()).unwrap() * u64::from(every);
    let own = Tables::new();
    own.set_ms(end_ms - secs * 1_000);
    tables.set_ms(end_ms);
    let job = memory_run_at(&own, (id, class), (every, points));
    assert!(engine.sizes().observe(&job, run_booking()), "{id}");
}

/// Teaches `class` one run of each of `series`, a second a point, each ending a second after the
/// one before and the last a second before [`NOW_MS`]: the runs end within one step of the
/// weight's decay (a 64th of the half-life, 337.5 s), so they all weigh the same and a figure
/// that is a mean of the runs is the plain mean.
pub(super) fn teach_all(engine: &mut Engine, tables: &Tables, class: &str, series: &[Vec<u32>]) {
    let count = u64::try_from(series.len()).unwrap();
    for (n, points) in series.iter().enumerate() {
        let id = format!("{class}-{n}");
        let end_ms = NOW_MS - (count - u64::try_from(n).unwrap()) * 1_000;
        teach(engine, tables, (&id, class), (1, points), end_ms);
    }
}

/// `secs` one-second points of `mib`.
pub(super) fn held(secs: usize, mib: u32) -> Vec<u32> {
    vec![mib; secs]
}

/// The job `name` booking `flat` of memory, live on `on` as the pass holds it: of the class of
/// `class` (`None`: it named its memory) and `age_ms` old at [`NOW_MS`]. What it books.
pub(super) fn live(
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
        memory_key: class.map(JobSizes::key_of),
        mean_keys: class.map(JobSizes::mean_keys_of),
        started_ms: Some(NOW_MS - age_ms),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(job, held);
    booked
}

/// Host `on` is heard at `at_ms` with a reading that shows `used` bytes in use.
pub(super) fn hear(engine: &mut Engine, on: &str, used: u64, at_ms: u64) {
    let reading = NodeLoad {
        seq: at_ms,
        mono_usec: at_ms * 1_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    };
    engine.heard(&host(on), Some(&reading), at(at_ms));
}

/// Host `on`'s agent reports, 1 s before [`NOW_MS`], that each of `jobs` holds its bytes.
pub(super) fn report(engine: &mut Engine, on: &str, jobs: &[(&str, u64)]) {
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

/// Walks no job over `a` and `b` at [`NOW_MS`], to build their sums: the sum of host `on`.
pub(super) fn sum_of(engine: &mut Engine, on: &str) -> HostCharge {
    walk(engine, &[]);
    engine.remaining.charges.get(&host(on)).cloned().unwrap()
}

/// What `job`'s term in `charge` is at each of `offsets_ms` ahead.
pub(super) fn term_of(charge: &HostCharge, job: &str, offsets_ms: &[u64]) -> Vec<u64> {
    let job = JobId::parse(job).unwrap();
    let at = |ms: &u64| charge.job_at(&job, *ms).unwrap();
    offsets_ms.iter().map(at).collect()
}

/// `mib` MiB, in bytes.
fn mib(count: u64) -> u64 {
    count * MIB
}

/// A queued job `id` of the tables that names `memory` bytes.
fn named(tables: &Tables, id: &str, memory: u64) -> JobRecord {
    let needs = Needs::Shape(Resources::new(1_000, memory, 0, None).unwrap());
    tables.submit_with(id, needs, 600)
}

/// A walk of `queued` over host `a` alone, held to `limit`, at [`NOW_MS`]: each placement as
/// `job@host`.
pub(super) fn place(engine: &mut Engine, queued: &[JobRecord], limit: u64) -> Vec<String> {
    let offer = OpenHost {
        capacity: Some(Capacity {
            cpu_millis: 88_000,
            memory_bytes: limit,
            disk_bytes: 0,
            accelerators: 0,
            open_files: None,
        }),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(host("a"), offer)]);
    engine.set_room(Room::of(&open, &[]));
    let (decided, _) = engine.walk_jobs(queued, &open, at(NOW_MS));
    decided
        .into_iter()
        .map(|(job, on, ..)| format!("{job}@{on}"))
        .collect()
}

/// What the jobs and the leases of `charge` alone hold `ms` ahead: its total less the readings'
/// correction.
fn jobs_part(charge: &HostCharge, ms: u64) -> u64 {
    let total = i128::from(charge.total_at(ms)) - i128::from(charge.correction_at(ms));
    u64::try_from(total).unwrap()
}

/// Asserts two running jobs are summed at their own ages: four runs of `rise` hold 1000 MiB for
/// 10 s and then 3000 MiB for 10 s, a job of the class that started at the walk is charged what the
/// runs held at each age ahead, 1000 MiB for 10 s and 3000 MiB for 10, and nothing after (the growth
/// to 3000 MiB is charged at the second it is made in), and a job of it 10 s old, on the same host,
/// 3000 MiB for 10 s. The host's sum, with a reading of 3000 MiB (the older job's, which started
/// before it), is 4000 MiB for 10 s, 3000 MiB for 10 and nothing after, and the reading nets the
/// older job alone (the new one started after it). Catches a margin on a term (`x1.2 + 128 MiB`:
/// 3728 MiB), a class's later peak charged from the first second (3000 MiB for 10 s), two jobs
/// charged at one age, and a charge kept after the runs ended.
#[test]
fn two_running_jobs_are_charged_exactly_their_curves_at_their_own_ages() {
    let (mut engine, tables) = world(Curves::Shadow);
    let rise = [held(10, 1000), held(10, 3000)].concat();
    teach_all(&mut engine, &tables, "rise", &vec![rise; 4]);
    let model = queued_of(&tables, "rise-model", "rise");
    live(&mut engine, ("a", "rise-new"), (Some(&model), 8 * GIB), 0);
    live(
        &mut engine,
        ("a", "rise-ten"),
        (Some(&model), 8 * GIB),
        10_000,
    );
    hear(&mut engine, "a", mib(3000), NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let held = sum_of(&mut engine, "a");
    let at = [0, 9_999, 10_000, 19_999, 20_000];
    let new = [1000, 1000, 3000, 3000, 0].map(mib);
    assert_eq!(term_of(&held, "rise-new", &at), new);
    let ten = [3000, 3000, 0, 0, 0].map(mib);
    assert_eq!(term_of(&held, "rise-ten", &at), ten);
    let all = [4000, 4000, 3000, 3000, 0].map(mib);
    assert_eq!(at.map(|ms| held.total_at(ms)), all);
    assert_eq!(held.correction_at(0), 0);
}

/// Asserts a class-mate's higher report does not raise another job's term: the class `steady` holds
/// 1 GiB for 20 s in each of its four runs; a job of it 10 s old runs on `a`, and one 200 s old
/// (past every run) runs on `b` and reports holding 50 GiB. The job on `a` is 1 GiB for 10 s and
/// nothing after; the job on `b` is its own report, 50 GiB, now and for its life (its flat figure
/// is below the report). Catches a class live floor, which would charge the job on `a` the 50 GiB,
/// and a report of a job past every run faded away after 62 s.
#[test]
fn a_class_mate_s_higher_report_does_not_raise_another_job_s_term() {
    let (mut engine, tables) = world(Curves::Shadow);
    teach_all(&mut engine, &tables, "steady", &vec![held(20, 1024); 4]);
    let model = queued_of(&tables, "steady-model", "steady");
    live(&mut engine, ("a", "young"), (Some(&model), 2 * GIB), 10_000);
    live(&mut engine, ("b", "old"), (Some(&model), 2 * GIB), 200_000);
    report(&mut engine, "b", &[("old", 50 * GIB)]);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", 51 * GIB, NOW_MS - 1_000);
    let on_a = sum_of(&mut engine, "a");
    assert_eq!(term_of(&on_a, "young", &[0, 9_999, 10_000]), [GIB, GIB, 0]);
    let on_b = sum_of(&mut engine, "b");
    assert_eq!(
        term_of(&on_b, "old", &[0, 62_000, 10_000_000_000]),
        [50 * GIB; 3]
    );
}

/// Asserts a job's fresh report is a floor under its term until its curve ends, and never lowers
/// it: four runs of `flat` hold 1000 MiB for 60 s, and a job of it 10 s old (1000 MiB for 50 s)
/// reports 1100 MiB. Its term is 1100 MiB at every offset before its curve ends at 50 s and nothing
/// from 50 s (at 20 s, just before 50 s, at 50 s, just before 62 s and at 62 s); a report of 900
/// MiB leaves the curve, 1000 MiB for 50 s and nothing after. The host term is the reading
/// (2 GiB) less the reports, so the sum at offset 0 is the reading with the report of 1100 MiB and
/// 100 MiB more with the report of 900 MiB, whose term is its curve. Catches a report not taken
/// (1000 MiB), a report that lowers the term (900 MiB now), a report faded away over 62 s, a report
/// held past the curve's end (1100 MiB at 50 s), a report added to the curve (2100 MiB), and a
/// margin, which would charge 1328 MiB whatever it reports.
#[test]
fn a_job_s_report_is_a_floor_under_its_term_until_its_curve_ends() {
    let reported = |bytes: u64| {
        let (mut engine, tables) = world(Curves::Shadow);
        teach_all(&mut engine, &tables, "flat", &vec![held(60, 1000); 4]);
        let model = queued_of(&tables, "flat-model", "flat");
        live(&mut engine, ("a", "above"), (Some(&model), 2 * GIB), 10_000);
        report(&mut engine, "a", &[("above", bytes)]);
        hear(&mut engine, "a", 2 * GIB, NOW_MS - 1_000);
        hear(&mut engine, "b", GIB, NOW_MS - 1_000);
        let held = sum_of(&mut engine, "a");
        let at = [0, 2_000, 20_000, 49_999, 50_000, 61_999, 62_000];
        (term_of(&held, "above", &at), held.total_at(0))
    };
    let (terms, total) = reported(mib(1100));
    assert_eq!(terms, [1100, 1100, 1100, 1100, 0, 0, 0].map(mib));
    assert_eq!(total, 2 * GIB);
    let (terms, total) = reported(mib(900));
    assert_eq!(terms, [1000, 1000, 1000, 1000, 0, 0, 0].map(mib));
    assert_eq!(total, 2 * GIB + mib(100));
}

/// Asserts a report is held for the whole of the curve's run and is not added to the curve: two
/// runs of `mixed` hold 1 GiB for 20 s and two for 60 s, and a job of it 10 s old reports 3 GiB. Its
/// term is the 3 GiB at every offset up to its curve's end at 50 s (the runs still running hold
/// 1 GiB at every point, to the last run's end at its age 60 s) and nothing from 50 s. Catches a
/// report faded toward the curve (3 GiB falling to 1 GiB), a report added to the curve (4 GiB), a
/// report held past the curve's end, and a curve diluted by the ended runs once the 20 s runs end
/// (512 MiB, under the report).
#[test]
fn a_report_above_the_curve_is_held_to_the_curve_s_end_not_added_to_it() {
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
    let held = sum_of(&mut engine, "a");
    let at = [0, 9_999, 10_000, 49_999, 50_000, 62_000];
    let expected = [3 * GIB, 3 * GIB, 3 * GIB, 3 * GIB, 0, 0];
    assert_eq!(term_of(&held, "holder", &at), expected);
}

/// Asserts a class with two kept runs is charged their weighted mean, not the larger: one run of
/// `pair` held 4000 MiB for 20 s and ended a half-life and a few seconds before the walk, so it
/// weighs a half (a weight steps by a 64th of a half-life, so ending exactly a half-life before
/// could weigh a little more); the other held 1000 MiB for 20 s and ended at the walk. A job of
/// the class that started at the walk is charged (4000 / 2 + 1000) / 1.5 = 2000 MiB for 20 s and
/// nothing after. Catches a percentile of the runs (the larger one) and runs counted alike
/// whatever their age (2500 MiB).
#[test]
fn a_class_with_two_kept_runs_is_charged_their_weighted_mean_not_the_larger() {
    let (mut engine, tables) = world(Curves::Shadow);
    let (old, new) = (held(20, 4000), held(20, 1000));
    let end = HALF_LIFE_MS - 10_000;
    teach(&mut engine, &tables, ("pair-0", "pair"), (1, &old), end);
    teach(&mut engine, &tables, ("pair-1", "pair"), (1, &new), NOW_MS);
    let model = queued_of(&tables, "pair-model", "pair");
    live(&mut engine, ("a", "pair-new"), (Some(&model), 8 * GIB), 0);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let held = sum_of(&mut engine, "a");
    let at = [0, 19_999, 20_000];
    assert_eq!(term_of(&held, "pair-new", &at), [2000, 2000, 0].map(mib));
}

/// Asserts the population of a job's curve: two runs of `ends` hold 1200 MiB for 10 s and two for
/// 40 s. A job that started at the walk (on `a`) is charged, at each moment, the mean of the runs
/// still running then: 1200 MiB for 10 s, then the long runs' 1200 MiB to 40 s (the two that ended
/// are left out, not counted 0) and nothing after; a job 20 s old (on `b`) is charged the long
/// runs' 1200 MiB until they end, 20 s on, and nothing after. Catches an ended run counted 0 (600
/// MiB from 10 s on `a`), a charge kept after the runs ended, and a run short of the job's age
/// counted 0 in its curve (600 MiB at the start on `b`).
#[test]
fn an_ended_run_is_left_out_of_the_points_past_its_end() {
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
    let young = sum_of(&mut engine, "a");
    let at = [0, 9_999, 10_000, 39_999, 40_000];
    assert_eq!(
        term_of(&young, "ends-new", &at),
        [1200, 1200, 1200, 1200, 0].map(mib)
    );
    let older = sum_of(&mut engine, "b");
    let at = [0, 19_999, 20_000];
    assert_eq!(term_of(&older, "ends-old", &at), [1200, 1200, 0].map(mib));
}

/// Asserts a class with no kept run whose runs measured their peaks is the most they measured for
/// as long as the job runs: the class `plain` records no memory series, so it keeps no memory run,
/// and its three runs peaked at 1, 2 and 6 GiB. A job of it is charged the largest, 6 GiB, from now
/// to the end of its life (at 0, just before 62 s and at 62 s), not their mean (3 GiB), its flat
/// booking (7.5 GiB), a margin on the peak, a cold figure or nothing once 62 s have passed. Catches
/// each of those.
#[test]
fn a_class_with_no_kept_run_is_the_most_of_its_peaks_for_its_life() {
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
    let held = sum_of(&mut engine, "a");
    let at = [0, 61_999, 62_000, 10_000_000_000];
    assert_eq!(term_of(&held, "plain-run", &at), [6 * GIB; 4]);
}

/// Asserts a key never seen takes the server's cold memory for its life: nothing was taught, so the
/// class `fresh`, its client and any fallback have no sample, and a job of it 10 s old on `a`,
/// booked at the cold memory (4 GiB), is charged 4 GiB for as long as it runs, while a class-mate
/// 200 s old on `b` reports holding 10 GiB and is charged its own report, above its 4 GiB, for its
/// life. Catches a class live floor (10 GiB on `a`), a figure other than the cold memory, and a
/// report faded back to the 4 GiB after 62 s.
#[test]
fn a_key_never_seen_takes_cold_memory_bytes_for_its_life() {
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
    let on_a = sum_of(&mut engine, "a");
    let at = [0, 61_999, 62_000, 10_000_000_000];
    assert_eq!(term_of(&on_a, "fresh-young", &at), [4 * GIB; 4]);
    let on_b = sum_of(&mut engine, "b");
    assert_eq!(term_of(&on_b, "fresh-old", &at), [10 * GIB; 4]);
}

/// Asserts what the sum holds beside the jobs' curves and what a job past every kept run is
/// charged: on `a`, a job of `short` (four runs of 1 GiB for 20 s) 50 s old has outlived them and
/// reports 1536 MiB, so it is its report, above its flat figure of 1 GiB, for its life; a job that
/// named 4 GiB and started a minute before the walk is its 5 GiB report, above its 4 GiB, for its
/// life; a job of `short` that started at the walk is its curve, 1 GiB for 20 s, and is not in the
/// reading. The reading shows 10 GiB: the host term is what it shows beyond what the jobs it saw
/// are predicted to hold now (1536 MiB and 5 GiB), 3.5 GiB, and the sum at offset 0 is the reading
/// and the unseen job's 1 GiB: 11 GiB. At 62 s the reading has faded and the two reports are left
/// for good, 1536 MiB and 5 GiB (6.5 GiB). A job past every run with no report is its flat figure
/// (1 GiB) for its life on `b`. Catches a job past its runs charged nothing or only for 62 s, a
/// named job that ends, a report faded away after 62 s (5 GiB), a reading netted of a figure other
/// than what the jobs hold now, and a job started since the reading netted from it.
#[test]
fn the_sum_holds_the_host_term_and_jobs_without_a_curve() {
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
    let held = sum_of(&mut engine, "a");
    assert_eq!(held.leases(), 0);
    assert_eq!(held.limit(), ROOM);
    assert_eq!(held.total_at(0), 11 * GIB);
    let plain = i64::try_from(512 * MIB + GIB + 7 * GIB / 2).unwrap();
    assert_eq!(held.correction_at(0), plain);
    assert_eq!(term_of(&held, "past", &[0]), [1536 * MIB]);
    assert_eq!(term_of(&held, "past", &[62_000, 1 << 40]), [1536 * MIB; 2]);
    assert_eq!(term_of(&held, "named", &[0]), [5 * GIB]);
    assert_eq!(term_of(&held, "named", &[62_000, 1 << 40]), [5 * GIB; 2]);
    assert_eq!(term_of(&held, "new", &[0, 19_999, 20_000]), [GIB, GIB, 0]);
    assert_eq!(held.total_at(62_000), 13 * GIB / 2);
    assert_eq!(held.total_at(1 << 40), 13 * GIB / 2);
    let on_b = sum_of(&mut engine, "b");
    let at = [0, 61_999, 62_000, 10_000_000_000];
    assert_eq!(at.map(|ms| on_b.total_at(ms)), [GIB; 4]);
    assert_eq!(jobs_part(&on_b, 0), GIB);
}

/// Asserts what a queued job is tested by from age 0: four runs of `rise` hold 1000 MiB for 10 s
/// and then 3000 MiB for 10 s, and a queued job of `rise` is its curve from age 0 (1000 MiB for 10
/// s, 3000 MiB for 10, nothing after), a job that names 6 GiB is 6 GiB for its life, and a job of
/// the class `fresh` (no run of its own) is its client's mean peak, 3000 MiB (the client's history
/// holds the runs of `rise`), for its life rather than the 4 GiB it books; under `off`, which
/// judges no memory by curve, it is nothing. Catches a queued job charged a margin, a named memory
/// replaced by its class's curve, and a class with no run charged nothing or its booking.
#[test]
fn a_queued_job_is_tested_by_its_curve_from_age_0() {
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
    let by_class = engine.queued_memory(&waiting, 8 * GIB, now);
    let at = [0, 9_999, 10_000, 19_999, 20_000];
    assert_eq!(
        at.map(|ms| by_class.value_at(ms)),
        [1000, 1000, 3000, 3000, 0].map(mib)
    );
    assert_eq!(by_class.end_ms(), 20_000);
    let by_name = engine.queued_memory(&big, 6 * GIB, now);
    assert_eq!(by_name.value_at(0), 6 * GIB);
    assert_eq!(by_name.value_at(FOR_LIFE_MS - 1), 6 * GIB);
    let unseen = engine.queued_memory(&fresh, 4 * GIB, now);
    assert_eq!(unseen.value_at(FOR_LIFE_MS - 1), 3000 * MIB);
    assert_eq!(unseen.end_ms(), FOR_LIFE_MS);

    let (mut off, tables) = world(Curves::Off);
    let waiting = queued_of(&tables, "rise-waiting", "rise");
    assert_eq!(off.queued_memory(&waiting, 8 * GIB, now).end_ms(), 0);
}

/// Asserts the host's reading is what its actions group held when the agent sends it
/// ([`NodeLoad::jobs_memory_bytes`], swap and zswap counted once), and the non-file memory with the
/// swap in use when it does not: a reading of 3 GiB of working set and 2 GiB of swap in use, with 7
/// GiB held by the group, makes the host's sum 7 GiB at offset 0 on a host whose one job holds
/// nothing and ran in the reading (so the reading counts in full, not as the host's own memory with
/// no job), and with no group figure 5 GiB. Catches a reading that adds the swap to what the group
/// already counts (9 GiB), and one that ignores the group figure.
#[test]
fn the_reading_is_what_the_actions_group_held_and_falls_back_to_working_set_and_swap() {
    let walked = |group: Option<u64>| {
        let (mut engine, _) = world(Curves::Shadow);
        live(&mut engine, ("a", "keeper"), (None, 0), 10_000);
        let reading = NodeLoad {
            seq: 1,
            mono_usec: 1_000,
            memory_working_set_bytes: 3 * GIB,
            host_swap_used_bytes: 2 * GIB,
            jobs_memory_bytes: group,
            ..NodeLoad::default()
        };
        engine.heard(&host("a"), Some(&reading), at(NOW_MS - 1_000));
        engine.heard(&host("b"), Some(&reading), at(NOW_MS - 1_000));
        let held = sum_of(&mut engine, "a");
        (held.total_at(0), held.total_at(62_000))
    };
    assert_eq!(walked(Some(7 * GIB)), (7 * GIB, 0));
    assert_eq!(walked(None), (5 * GIB, 0));
}

/// Asserts a mixed class's curve at the placer: nine runs of `mixed` hold 1000 MiB for 10 s and one
/// holds it for 40 s. A job that started at the walk is, at each moment, the mean of the runs still
/// running then: 1000 MiB for 40 s (the ended runs are left out, not counted 0); a job 20 s old is
/// the long run, 1000 MiB for 20 s. On a host held to 2200 MiB that runs one of the older job (the
/// reading, 1000 MiB, shows it), the first queued job is placed (2000 MiB for 20 s, then 1000 to
/// 40 s: the host's sum after) and the second is refused as `memory-curve` at offset 0 with 2000 MiB
/// counted and its 1000 MiB new. Catches a young job charged a tenth of the long run after the
/// short runs end (100 MiB), which rises to the long run's 1000 MiB once the job is older than
/// them.
#[test]
fn nine_short_runs_and_one_long_run_charge_a_young_and_an_older_job_the_runs_still_running() {
    let (mut engine, tables) = world(Curves::On);
    let mut series = vec![held(10, 1000); 9];
    series.push(held(40, 1000));
    teach_all(&mut engine, &tables, "mixed", &series);
    let model = queued_of(&tables, "mixed-model", "mixed");
    live(
        &mut engine,
        ("a", "mixed-old"),
        (Some(&model), 8 * GIB),
        20_000,
    );
    hear(&mut engine, "a", mib(1000), NOW_MS - 1_000);
    let queued = [
        queued_of(&tables, "q-1", "mixed"),
        queued_of(&tables, "q-2", "mixed"),
    ];
    let placed = place(&mut engine, &queued, mib(2200));
    assert_eq!(placed, ["q-1@a"]);
    let held = engine.remaining.charges.get(&host("a")).cloned().unwrap();
    let old = term_of(&held, "mixed-old", &[0, 19_999, 20_000]);
    assert_eq!(old, [1000, 1000, 0].map(mib));
    let young = term_of(&held, "q-1", &[0, 9_999, 10_000, 39_999, 40_000]);
    assert_eq!(young[..2], [mib(1000), mib(1000)]);
    assert_eq!(young[4], 0);
    assert_eq!(young[2..4], [mib(1000), mib(1000)]);
    let at = [0, 9_999, 10_000, 19_999, 20_000, 39_999, 40_000];
    let totals = at.map(|ms| held.total_at(ms));
    assert_eq!(totals[..2], [mib(2000), mib(2000)]);
    assert_eq!(totals[2], mib(1000) + young[2]);
    assert_eq!(totals[3], totals[2]);
    assert_eq!(totals[4..], [young[2], young[2], 0]);
    let refused = engine.take_refused();
    let (job, refusal) = refused
        .latest(&host("a"), RefusalKind::MemoryCurve)
        .unwrap();
    assert_eq!(job.to_string(), "q-2");
    let figures = (refusal.counted, refusal.new, refusal.limit);
    assert_eq!(figures, (mib(2000), mib(1000), mib(2200)));
}

/// Asserts a point where the new job's term is 0 within its life is tested like any other, against
/// the host's sum there: a host held to 20 GiB, running a job of `steady` 10 s old, is read at
/// 24 GiB, so its sum is 24 GiB at offset 0 (the 23 GiB beyond the job fading over 62 s). A queued
/// job of `gap`, whose four runs hold 0 for 2 s and then 1 GiB to 20 s, is refused as
/// `memory-curve` at its first point: 24 GiB counted, nothing new, the 20 GiB limit, at offset 0
/// with the reading's 23 GiB in it, though its 1 GiB from 2 s on would fit (the host's sum is
/// 18.48 GiB at most there). Catches a fit that skips the points of 0 of a job's life, which placed
/// the job on a host over its limit.
#[test]
fn a_point_where_the_new_term_is_zero_within_its_life_is_refused_where_the_host_is_over() {
    let (mut engine, tables) = world(Curves::On);
    teach_all(&mut engine, &tables, "steady", &vec![held(20, 1024); 4]);
    let gap = [held(2, 0), held(18, 1024)].concat();
    teach_all(&mut engine, &tables, "gap", &vec![gap; 4]);
    let model = queued_of(&tables, "steady-model", "steady");
    live(
        &mut engine,
        ("a", "holder"),
        (Some(&model), 2 * GIB),
        10_000,
    );
    hear(&mut engine, "a", 24 * GIB, NOW_MS - 1_000);
    let queued = [queued_of(&tables, "gap-1", "gap")];
    let placed = place(&mut engine, &queued, 20 * GIB);
    assert_eq!(placed, Vec::<String>::new());
    let held = engine.remaining.charges.get(&host("a")).cloned().unwrap();
    assert_eq!(held.total_at(0), 24 * GIB);
    let refused = engine.take_refused();
    let (job, refusal) = refused
        .latest(&host("a"), RefusalKind::MemoryCurve)
        .unwrap();
    assert_eq!(job.to_string(), "gap-1");
    let figures = (refusal.counted, refusal.new, refusal.limit);
    assert_eq!(figures, (24 * GIB, 0, 20 * GIB));
    let terms = refusal.terms.as_ref().unwrap();
    assert_eq!(
        (terms.offset_ms, terms.correction),
        (0, i128::from(23 * GIB))
    );
}

/// Asserts what a job is before any walk has told the engine the hosts' bounds (it reads no class
/// curve until then): a job that is live is its booking for its life, and so is a queued one, whose
/// class has four runs of 1000 MiB; a job that named its memory is its booking for its life, and
/// a live one whose record is not read yet too. Catches a class's curve read before the bounds that
/// cap it are known, and a job that is nothing for want of them.
#[test]
fn before_the_hosts_bounds_are_known_a_job_is_its_booking_for_its_life() {
    let (mut engine, tables) = world(Curves::On);
    teach_all(&mut engine, &tables, "flat", &vec![held(20, 1000); 4]);
    let model = queued_of(&tables, "flat-model", "flat");
    let now = at(NOW_MS);
    let queued = engine.queued_memory(&model, 8 * GIB, now);
    assert_eq!(queued, JobCurve::held(8 * GIB, FOR_LIFE_MS));
    let live = |keys: Option<MeanKeys>| LiveJob {
        allocation: AllocationId::from_bits([7; 16]),
        host: host("a"),
        flat_millis: 1_000,
        memory_bytes: 8 * GIB,
        memory_key: None,
        mean_keys: keys,
        started_ms: Some(NOW_MS - 10_000),
        ended: None,
        cpu_keys: None,
    };
    let held_live = live(Some(JobSizes::mean_keys_of(&model)));
    let by_booking = engine.live_memory(&held_live, 10_000, now);
    assert_eq!(by_booking, JobCurve::held(8 * GIB, FOR_LIFE_MS));
    let unread = engine.live_memory(&live(None), 10_000, now);
    assert_eq!(unread, JobCurve::held(8 * GIB, FOR_LIFE_MS));
}

/// Asserts a job that names its memory on a judged host: a queued job that names 2 GiB is placed
/// on `a`, whose reading shows 1 GiB in use, and adds those 2 GiB to the host's sum for its life
/// (it has no class to charge it by, so its curve from age 0 is its booking, flat), beside the
/// host term, which fades over 62 s; `a` holds a job of nothing that ran in the reading, so the
/// reading counts in full. Catches a named memory charged by the class its job belongs
/// to, and one that ends with a curve.
#[test]
fn a_job_that_names_its_memory_is_counted_at_what_it_names_for_its_life() {
    let (mut engine, tables) = world(Curves::On);
    live(&mut engine, ("a", "keeper"), (None, 0), 10_000);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    let queued = [named(&tables, "n-1", 2 * GIB)];
    assert_eq!(place(&mut engine, &queued, ROOM), ["n-1@a"]);
    let held = engine.remaining.charges.get(&host("a")).cloned().unwrap();
    let at = [0, 61_999, 62_000, 10_000_000_000];
    let totals = at.map(|ms| held.total_at(ms));
    assert_eq!(totals[0], 3 * GIB);
    assert_eq!(
        totals[1],
        2 * GIB + u64::try_from(faded(i64::try_from(GIB).unwrap(), 61_999)).unwrap()
    );
    assert_eq!(totals[2..], [2 * GIB, 2 * GIB]);
    assert_eq!(term_of(&held, "n-1", &at), [2 * GIB; 4]);
}

/// Asserts a job whose memory is all a host's room is placed on a host with no job running whose
/// reading shows only the host's own memory: `a`, held to 20 GiB, is read at 4 GiB of the whole
/// host's non-file memory (no figure of its jobs' group, as a Mac's agent sends it) with nothing
/// on it; its sum is 0 now, with no correction, and a job that names the 20 GiB is placed there
/// with no `memory-curve` refusal. Catches an idle host's own memory counted in its sum as a
/// reading correction, which refused the job with 4 GiB counted on every pass.
#[test]
fn a_job_that_names_all_the_room_is_placed_on_a_host_whose_reading_saw_no_job() {
    let (mut engine, tables) = world(Curves::On);
    hear(&mut engine, "a", 4 * GIB, NOW_MS - 1_000);
    let idle = sum_of(&mut engine, "a");
    assert_eq!((idle.total_at(0), idle.correction_at(0)), (0, 0));
    let queued = [named(&tables, "all", ROOM)];
    assert_eq!(place(&mut engine, &queued, ROOM), ["all@a"]);
    let refused = engine.take_refused();
    assert!(
        refused
            .latest(&host("a"), RefusalKind::MemoryCurve)
            .is_none()
    );
}

/// Asserts a job's own report still raises its term when the host's reading saw no job: on `a`,
/// read at 4 GiB a second before the walk, a job that names 1 GiB started at the walk (after the
/// reading) and its agent reports it holding 3 GiB. Its term is the report, 3 GiB, now and for its
/// life, the correction now is its +2 GiB, and the sum now is those 3 GiB: the reading, which saw
/// no job, adds nothing. Catches a reading that saw no job counted on top of the jobs (7 GiB), a
/// report dropped with the host term (1 GiB), and a report faded back to the 1 GiB after 62 s.
#[test]
fn a_job_s_report_raises_its_term_when_the_reading_saw_no_job() {
    let (mut engine, _) = world(Curves::On);
    live(&mut engine, ("a", "late"), (None, GIB), 0);
    report(&mut engine, "a", &[("late", 3 * GIB)]);
    hear(&mut engine, "a", 4 * GIB, NOW_MS - 1_000);
    let held = sum_of(&mut engine, "a");
    assert_eq!(term_of(&held, "late", &[0, 62_000, 1 << 40]), [3 * GIB; 3]);
    let plus = i64::try_from(2 * GIB).unwrap();
    assert_eq!(held.correction_at(0), plus);
    assert_eq!(held.total_at(0), 3 * GIB);
}

/// Asserts a reading that saw a job keeps all it shows beyond the jobs: on `a`, a job that names
/// 1 GiB, started 10 s before the walk, is in the reading of 5 GiB a second before it, so the
/// host term is +4 GiB and the sum now is 5 GiB, and a job that names 16 GiB is refused as
/// `memory-curve` with 5 GiB counted against the room of 20 GiB, while one of 15 GiB is placed.
/// Catches the host term dropped once a job is in the reading, which would take away the sum's
/// cover for jobs that use more than they are charged.
#[test]
fn a_reading_that_saw_a_job_keeps_all_it_shows_beyond_the_jobs() {
    for (gib, fits) in [(15, true), (16, false)] {
        let (mut engine, tables) = world(Curves::On);
        live(&mut engine, ("a", "seen"), (None, GIB), 10_000);
        hear(&mut engine, "a", 5 * GIB, NOW_MS - 1_000);
        let queued = [named(&tables, "next", gib * GIB)];
        let placed = place(&mut engine, &queued, ROOM);
        assert_eq!(placed.len() == 1, fits, "{gib} GiB");
        let refused = engine.take_refused();
        let figures = refused.latest(&host("a"), RefusalKind::MemoryCurve);
        let figures = figures.map(|(_, figures)| (figures.counted, figures.new, figures.limit));
        let expected = (!fits).then_some((5 * GIB, gib * GIB, ROOM));
        assert_eq!(figures, expected, "{gib} GiB");
    }
}

/// Teaches the class `young` as the black-box placer test teaches its young class: nine runs of
/// 2 s at 1 GiB and one of 40 s at 46.5 GiB (47,616 MiB), a second a point.
fn teach_young(engine: &mut Engine, tables: &Tables) {
    let mut series = vec![held(2, 1_024); 9];
    series.push(held(40, 47_616));
    teach_all(engine, tables, "young", &series);
}

/// `running` jobs of `young` 39 s old live on `a`, which a reading shows holding their 46.5 GiB
/// each, and a queued job of `young`, walked over `a` held to `limit`: the placements.
fn young_beside(running: u64, limit: u64) -> (Engine, Vec<String>) {
    let (mut engine, tables) = world(Curves::On);
    teach_young(&mut engine, &tables);
    let model = queued_of(&tables, "young-model", "young");
    for n in 0..running {
        let name = format!("young-old-{n}");
        live(&mut engine, ("a", &name), (Some(&model), 8 * GIB), 39_000);
    }
    hear(&mut engine, "a", running * mib(47_616), NOW_MS - 1_000);
    let queued = [queued_of(&tables, "young-new", "young")];
    let placed = place(&mut engine, &queued, limit);
    (engine, placed)
}

/// Asserts a queued job of a class of nine short small runs and one long large one (the black-box
/// placer test's young class) is booked the long run's 47,616 MiB from its first second to its
/// 40th, and nothing after: the long run is the only run that reaches its later seconds. Catches
/// the mean of the ten runs at its first two seconds (5,683.2 MiB), the term that let a host hold
/// six such jobs.
#[test]
fn a_young_job_of_short_small_and_long_large_runs_is_booked_the_long_run_from_its_first_second() {
    let (mut engine, tables) = world(Curves::On);
    teach_young(&mut engine, &tables);
    hear(&mut engine, "a", GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    walk(&mut engine, &[]);
    let queued = queued_of(&tables, "young-new", "young");
    let booked = engine.queued_memory(&queued, 8 * GIB, at(NOW_MS));
    let at = [0, 999, 1_000, 1_999, 2_000, 39_999, 40_000];
    let want = [47_616, 47_616, 47_616, 47_616, 47_616, 47_616, 0].map(mib);
    assert_eq!(at.map(|ms| booked.value_at(ms)), want);
    assert_eq!(booked.end_ms(), 40_000);
}

/// Asserts a host of 256 GiB running five young jobs whose long runs end in 1 s refuses a sixth
/// as `memory-curve` at its first second, with the five jobs' 232.5 GiB counted and its 46.5 GiB
/// new: six would hold 279 GiB until the five end. Catches the young job booked the ten runs'
/// mean at its first two seconds, which fits beside the five (238 GiB) and places it.
#[test]
fn a_host_running_five_young_jobs_that_end_in_a_second_refuses_a_sixth() {
    let (mut engine, placed) = young_beside(5, 256 * GIB);
    assert!(placed.is_empty(), "{placed:?}");
    let refused = engine.take_refused();
    let (job, refusal) = refused
        .latest(&host("a"), RefusalKind::MemoryCurve)
        .unwrap();
    assert_eq!(job.to_string(), "young-new");
    let figures = (refusal.counted, refusal.new, refusal.limit);
    assert_eq!(figures, (5 * mib(47_616), mib(47_616), 256 * GIB));
}

/// Asserts a young job is placed beside four on a host held to five long runs exactly (5 x 47,616
/// MiB) and refused on one held to a MiB less: its booking is the long run's figure, with
/// nothing added and nothing taken off. Catches a margin on the booking (refused at the exact
/// limit) and a booking below the long run (placed a MiB under it).
#[test]
fn a_young_job_is_placed_where_the_long_runs_fit_exactly_and_refused_a_mib_short() {
    let (_, placed) = young_beside(4, 5 * mib(47_616));
    assert_eq!(placed, ["young-new@a"]);
    let (_, placed) = young_beside(4, 5 * mib(47_616) - MIB);
    assert!(placed.is_empty(), "{placed:?}");
}
