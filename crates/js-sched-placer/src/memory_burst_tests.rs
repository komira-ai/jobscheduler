//! A burst of build actions whose memory is not yet known, under `--placement-curves on`, on a host
//! judged by the memory sum (`memory_room`, `docs/design/placement-profiles-live.md`): a running
//! job whose class has no memory curve with a point at its age keeps a term for as long as it runs,
//! from the nearest history that has one: its class's curve, its target class's, its kind's (the
//! class its `size-fallback` label names, under `--placement-kind-curves on`, the default), and
//! else its flat figure, for its life. A history of another class than the job's own is read at
//! its 90th percentile, nearest rank (the flat figure; a curve's points as `stand_in_at` reads
//! them), with no margin.
//!
//! The rig is the farm's case: Mojo coverage compiles of one library, `so`, each of a history key
//! that has never run and of a target class (`so`'s coverage compiles) that has kept no run, so
//! the kind is the nearest history with a curve. The kind's last 32 runs are eight coverage
//! compiles of another library, `big`, whose memory grows over 5 minutes to 20 GiB and holds there
//! to their end at 1,024 s, and 24 library compiles of `json` of 1,536 MiB for 64 s. So the kind's
//! curve is 20 GiB from a job's 296th second to its 1,024th, and its flat figure, the 90th
//! percentile of its last 32 peaks (the 29th smallest, one of the eight of 20 GiB), is 20,480 MiB:
//! ten compiles hold 200 GiB at their fullest, on a host that books 213 GiB, and eleven do not fit.

use js_jobs::{Booked, JobId, JobRecord};

use super::super::Engine;
use super::tests::{
    Refused, charge, hear, memory_of, memory_refusal_at, naming, open_of, placed_on, running, walk,
    world,
};
use crate::engine::rig::{Tables, at};
use crate::sizes::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};
use crate::sizes::{CurveCache, Curves, JobSizes, KindCurves, Resource};

/// The memory charge's tests' time: [`running`] dates a job's start by its age at it.
const NOW_MS: u64 = 5_000_000;

/// The farm time of the first walk of a burst, before [`NOW_MS`], so each job a walk places
/// can be held by [`running`] at its own start.
const START_MS: u64 = 4_000_000;

/// The milliseconds between two walks.
const EVERY_WALK_MS: u64 = 2_000;

/// How many walks a burst runs: five minutes of them.
const WALKS: u64 = 151;

/// How many compiles of `so` the burst queues.
const BURST: usize = 30;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books: the schedulable memory of the farm's 213 GiB build host.
const ROOM: u64 = 228_646_187_008;

/// The seconds of a point of the runs' memory series.
const EVERY: u32 = 8;

/// What a coverage compile of `big` holds at its fullest, in MiB.
const FULL_MIB: u64 = 20_480;

/// The flat figure of a compile of `so`: the 90th percentile, nearest rank, of the kind's last 32
/// peaks, the 29th smallest of 24 of 1,536 MiB and 8 of 20,480 MiB: 20,480 MiB.
const FLAT: u64 = 20_480 * MIB;

/// The `size-class` label of `so`'s coverage compiles: its target and kind and `cov`.
const SO: &str = "so.mojo-compile.cov.build";

/// The `size-class` label of `big`'s coverage compiles.
const BIG_CLASS: &str = "big.mojo-compile.cov.build";

/// The `size-class` label of `json`'s library compiles.
const JSON: &str = "json.mojo-compile.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// A coverage compile of `big`, 8 s a point over 1,024 s: its memory grows by a 38th of
/// [`FULL_MIB`] a point to its 38th point (its 296th second), then holds there.
fn ramp() -> Vec<u32> {
    let full = u32::try_from(FULL_MIB).unwrap();
    (0..128u32).map(|k| full * (k + 1).min(38) / 38).collect()
}

/// What a compile that grows as [`ramp`] holds at `age_ms`, in bytes (0 before its start).
fn ramp_at(age_ms: i64) -> u64 {
    let Ok(age_ms) = u64::try_from(age_ms) else {
        return 0;
    };
    let point = usize::try_from(age_ms / (u64::from(EVERY) * 1_000)).unwrap();
    ramp().get(point).map_or(0, |mib| u64::from(*mib) * MIB)
}

/// A run of `spec`, recorded as `id`, of the memory series `points`, taught to the engine.
fn teach_run(
    engine: &mut Engine,
    tables: &Tables,
    (id, spec): (&str, js_jobs::JobSpec),
    points: &[u32],
) {
    let job = memory_run_of(tables, (id, spec), (EVERY, points));
    assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
}

/// Teaches the kind its last 32 runs: 24 library compiles of `json`, then eight coverage
/// compiles of `big`, each of a key of its own.
fn teach_kind(engine: &mut Engine, tables: &Tables) {
    for n in 0..24 {
        let key = format!("komira//src/json:json mojo_compile lib{n}/json.mojoc");
        let spec = spec_of_action(&key, (JSON, KIND));
        teach_run(engine, tables, (&format!("json-{n}"), spec), &[1_536; 8]);
    }
    for n in 0..8 {
        let key = format!("komira//src/big:big mojo_compile cov/tests/b{n}/b{n}");
        let spec = spec_of_action(&key, (BIG_CLASS, KIND));
        teach_run(engine, tables, (&format!("big-{n}"), spec), &ramp());
    }
}

/// Teaches `so`'s coverage compiles, its target class, eight runs of `points`, each of a key
/// that no job of the tests' is of.
fn teach_target(engine: &mut Engine, tables: &Tables, points: &[u32]) {
    for n in 0..8 {
        let spec = spec_of_action(&so_key(&format!("old{n}")), (SO, KIND));
        teach_run(engine, tables, (&format!("so-old-{n}"), spec), points);
    }
}

/// The history key of `so`'s coverage compile of `test`.
fn so_key(test: &str) -> String {
    format!("komira//src/so:so mojo_compile cov/tests/{test}/{test}")
}

/// An engine over host `a`, its memory judged by curve, under the kind mode `kinds`, taught the
/// kind's runs.
fn farm(kinds: KindCurves) -> (Engine, Tables) {
    let mut curve = naming(&["a"]);
    curve.kinds = kinds;
    let (mut engine, tables) = world((Curves::On, curve), &["a"], BIG);
    teach_kind(&mut engine, &tables);
    (engine, tables)
}

/// The queued coverage compile `id` of `so`'s `test`, whose key has never run.
fn queued(tables: &Tables, id: &str) -> JobRecord {
    queued_spec(tables, id, spec_of_action(&so_key(id), (SO, KIND)))
}

/// The age at `now_ms` of a job placed at `at_ms`, in milliseconds: below 0 before it.
fn age(now_ms: u64, at_ms: u64) -> i64 {
    i64::try_from(now_ms).unwrap() - i64::try_from(at_ms).unwrap()
}

/// What a burst did: each job placed, with the farm time of the walk that placed it.
struct Burst {
    placed: Vec<(String, u64)>,
}

impl Burst {
    /// The most the placed jobs hold together at any second, each holding `holds` at its age.
    fn fullest(&self, holds: fn(i64) -> u64) -> u64 {
        let last = START_MS + WALKS * EVERY_WALK_MS + 1_100_000;
        let seconds = (START_MS..last).step_by(1_000);
        let total = |now: u64| -> u64 {
            let ages = self.placed.iter().map(|(_, at)| age(now, *at));
            ages.map(holds).sum()
        };
        seconds.map(total).max().unwrap_or(0)
    }

    /// How many jobs each walk that placed any placed, with its farm time.
    fn waves(&self) -> Vec<(u64, usize)> {
        let mut waves: Vec<(u64, usize)> = Vec::new();
        for (_, at) in &self.placed {
            match waves.last_mut() {
                Some((last, count)) if last == at => *count += 1,
                _ => waves.push((*at, 1)),
            }
        }
        waves
    }
}

/// Queues [`BURST`] compiles of `so` and walks them over host `a`, which books [`ROOM`], every
/// [`EVERY_WALK_MS`] for [`WALKS`] walks from [`START_MS`]. Each job a walk places runs from
/// then on, and holds `holds` at its age; 1 s before each walk the host is read, its reading
/// what the jobs placed hold then. A job of nothing runs on `a` from before the first reading,
/// so every reading counts in full.
fn burst(engine: &mut Engine, tables: &Tables, holds: fn(i64) -> u64) -> Burst {
    running(
        engine,
        ("a", "keeper"),
        (None, 0),
        Some(NOW_MS - START_MS + 10_000),
    );
    let mut queue: Vec<JobRecord> = (0..BURST)
        .map(|n| queued(tables, &format!("so-{n}")))
        .collect();
    let mut booked: Vec<(String, Booked)> = Vec::new();
    let mut placed: Vec<(String, u64)> = Vec::new();
    let open = open_of(&[("a", Some(ROOM))]);
    for step in 0..WALKS {
        let now = START_MS + step * EVERY_WALK_MS;
        let read_at = now - 1_000;
        let ages = placed.iter().map(|(_, at)| age(read_at, *at));
        let used: u64 = ages.map(holds).sum();
        hear(engine, "a", (step + 1, used), read_at);
        let room: Vec<(&str, Booked)> = booked.iter().map(|(_, b)| ("a", *b)).collect();
        let decided = walk(engine, &queue, &open, &room, now);
        for (job, _, booking) in decided {
            let record = queue.iter().position(|queued| queued.id == job).unwrap();
            let record = queue.remove(record);
            let age = NOW_MS - now;
            let held = (Some(&record), memory_of(booking));
            let booking = running(engine, ("a", job.as_str()), held, Some(age));
            booked.push((job.to_string(), booking));
            placed.push((job.to_string(), now));
        }
    }
    Burst { placed }
}

/// What a compile of `so` holds in the bursts here: what the kind's long runs held, a minute
/// late (the reading lags the curve).
fn lagging(age_ms: i64) -> u64 {
    ramp_at(age_ms - 60_000)
}

/// Asserts the rig: the kind has a memory curve that holds 20 GiB from a job's 296th second to its
/// 1,024th; `so`'s compiles have no curve of their own or of their target class's; their flat
/// figure, as a walk reads it, is the kind's 90th percentile, 20,480 MiB; ten compiles at their
/// fullest hold 200 GiB, within the 213 GiB the host books, and eleven 220 GiB, past it. Catches
/// a rig whose numbers are not the ones the tests here reason from, and a flat figure read as the
/// kind's mean (6,272 MiB) and not its 90th percentile.
#[test]
fn ten_compiles_fit_the_host_at_their_fullest_and_eleven_do_not() {
    assert_eq!(ramp()[37], 20_480);
    assert_eq!(ramp()[36], 19_941);
    assert_eq!(ramp_at(296_000), FULL_MIB * MIB);
    assert_eq!(ramp_at(1_024_000), 0);
    const { assert!(10 * FULL_MIB * MIB <= ROOM) };
    const { assert!(11 * FULL_MIB * MIB > ROOM) };
    let (mut engine, tables) = farm(KindCurves::On);
    let probe = queued(&tables, "probe");
    let keys = JobSizes::mean_keys_of(&probe);
    let now = at(START_MS);
    // A walk tells the history the hosts' bounds, which it reads a flat figure under.
    let open = open_of(&[("a", Some(ROOM))]);
    let no_jobs: [(&str, Booked); 0] = [];
    walk(&mut engine, &[], &open, &no_jobs, START_MS);
    let sizes = engine.sizes();
    let target = keys.target.as_ref().unwrap();
    let kind = keys.fallback.as_ref().unwrap();
    for key in [&keys.own, target] {
        assert!(sizes.memory_charge_of(key, FLAT, now).is_none());
    }
    assert!(sizes.memory_charge_of(kind, FLAT, now).is_some());
    let mut cache = CurveCache::default();
    let ahead = sizes.ahead_of(&keys, Resource::Memory, (0, now), &mut cache);
    assert_eq!(ahead.map(|ahead| ahead.flat), Some(FLAT));
}

/// Asserts a burst of 30 compiles of a class with no kept memory run, on a host with room, never
/// holds more than the host books at any second: walked every 2 s for five minutes while the
/// readings lag the kind's curve by a minute, the host takes ten of them in its first walk, the
/// ten fill it at their fullest (200 GiB, from their 296th second to their 1,024th) and no later
/// walk adds one. Catches a job charged for 62 s and nothing after, which lets a later walk add
/// jobs to the ten at their fullest, past the host.
#[test]
fn a_burst_of_a_class_with_no_kept_memory_run_never_overfills_the_host() {
    let (mut engine, tables) = farm(KindCurves::On);
    let burst = burst(&mut engine, &tables, lagging);
    let fullest = burst.fullest(lagging);
    assert!(fullest <= ROOM, "{fullest} > {ROOM}");
    assert_eq!(burst.waves(), [(START_MS, 10)]);
    assert_eq!(fullest, 10 * FULL_MIB * MIB);
}

/// What a compile of `so` holds when its target class has kept the run [`flat_15`]: 15 GiB from
/// its start to its 1,024th second.
fn holds_15(age_ms: i64) -> u64 {
    let running = (0..1_024_000).contains(&age_ms);
    if running { 15 * GIB } else { 0 }
}

/// The runs `so`'s target class keeps in [`a_burst_of_a_class_with_a_curve_is_placed_by_it`]:
/// 15,360 MiB from the start to the 1,024th second.
fn flat_15() -> Vec<u32> {
    vec![15_360; 128]
}

/// Asserts a burst of 30 compiles whose target class has a curve (15 GiB for 1,024 s) is placed
/// by that curve, as before: the host takes fourteen in its first walk (210 GiB, within the
/// 213 GiB it books; fifteen would hold 225 GiB) and no later walk adds one, though the kind's
/// curve, 20 GiB at its fullest, would have taken ten. Catches the kind's curve read ahead of the
/// target class's.
#[test]
fn a_burst_of_a_class_with_a_curve_is_placed_by_it() {
    let (mut engine, tables) = farm(KindCurves::On);
    teach_target(&mut engine, &tables, &flat_15());
    let burst = burst(&mut engine, &tables, holds_15);
    assert_eq!(burst.waves(), [(START_MS, 14)]);
    assert!(burst.fullest(holds_15) <= ROOM);
}

/// `count` compiles of `so`, `age_ms` old, live on `a` and booking `FLAT`, as jobs that have run
/// that long.
fn live_on_a(
    engine: &mut Engine,
    tables: &Tables,
    count: usize,
    age_ms: u64,
) -> Vec<(&'static str, Booked)> {
    (0..count)
        .map(|n| {
            let record = queued(tables, &format!("old-{n}"));
            let booked = running(
                engine,
                ("a", &format!("old-{n}")),
                (Some(&record), FLAT),
                Some(age_ms),
            );
            ("a", booked)
        })
        .collect()
}

/// Walks one queued compile of `so` over `a`, which books [`ROOM`] and runs `count` compiles of
/// `so` 1,100 s old (past the kind's every run, which end at 1,024 s): where it is placed and
/// `a`'s refusal of it.
fn beside_outlived(count: usize) -> (Vec<String>, Refused, Engine) {
    let (mut engine, tables) = farm(KindCurves::On);
    let booked = live_on_a(&mut engine, &tables, count, 1_100_000);
    let queued = [queued(&tables, "new")];
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut engine, &queued, &open, &booked, NOW_MS);
    let refused = memory_refusal_at(&mut engine, "a");
    (placed_on(&decided), refused, engine)
}

/// Asserts a running compile that has outlived every run its classes kept (1,100 s old, the kind's
/// runs ending at 1,024 s) is charged its flat figure, 20,480 MiB, now, a minute on and an hour on:
/// its term lasts as long as it runs. Catches the term that ended 62 s ahead, which left nothing of
/// the job in the sum past its next minute.
#[test]
fn a_job_that_has_outlived_every_kept_run_keeps_its_flat_figure_while_it_runs() {
    let (_, _, engine) = beside_outlived(1);
    let held = charge(&engine, "a").unwrap();
    let job = JobId::parse("old-0").unwrap();
    let at = [0, 61_999, 62_000, 3_600_000];
    assert_eq!(at.map(|ms| held.job_at(&job, ms).unwrap()), [FLAT; 4]);
}

/// Asserts a queued compile, whose kind's curve reaches 13,473 MiB at its 192nd second, is refused
/// beside 10 compiles that have outlived every kept run (10 x 20,480 MiB, 200 GiB, for as long as
/// they run): at its 25th point, with 204,800 MiB counted, 13,473 MiB new and the 213 GiB the host
/// books; and that it is placed beside 9 of them, which leave room for its fullest 20 GiB.
/// Catches outlived jobs dropped from the sum 62 s ahead, which placed it beside 10 and the 20 GiB
/// it then grew to.
#[test]
fn a_job_is_refused_where_outlived_jobs_and_its_growth_meet_and_placed_where_they_fit() {
    let (placed, refused, _) = beside_outlived(10);
    assert!(placed.is_empty());
    let figures = ("new".to_owned(), 10 * FLAT, 13_473 * MIB, ROOM);
    assert_eq!(refused, Some((figures, (192_000, 0))));

    let (placed, refused, _) = beside_outlived(9);
    assert_eq!(placed, ["new@a"]);
    assert_eq!(refused, None);
}

/// Asserts a running compile that has outlived its target class's runs (4,096 MiB for 128 s) at
/// 200 s old is charged its kind's curve at its age: 14,012 MiB now (the kind's 26th point,
/// 20,480 x 26 / 38 MiB) and 20 GiB from its 296th second. Catches a job past its target class's
/// curve charged its flat figure for 62 s.
#[test]
fn a_job_past_its_target_class_curve_is_charged_its_kinds_curve_at_its_age() {
    let (mut engine, tables) = farm(KindCurves::On);
    teach_target(&mut engine, &tables, &[4_096; 16]);
    let booked = live_on_a(&mut engine, &tables, 1, 200_000);
    let open = open_of(&[("a", Some(ROOM))]);
    walk(&mut engine, &[], &open, &booked, NOW_MS);
    let held = charge(&engine, "a").unwrap();
    let job = JobId::parse("old-0").unwrap();
    let at = [0, 96_000, 823_999, 824_000];
    let terms = at.map(|ms| held.job_at(&job, ms).unwrap());
    assert_eq!(terms, [14_012 * MIB, FULL_MIB * MIB, FULL_MIB * MIB, 0]);
}

/// Asserts under `--placement-kind-curves shadow` a compile whose classes have no memory curve is
/// charged its flat figure, 20,480 MiB, for as long as it runs, and not its kind's curve, which
/// that mode only records. Catches the kind's memory curve read in a mode that books nothing by
/// a kind.
#[test]
fn under_kind_shadow_a_job_with_no_curve_is_charged_its_flat_figure_while_it_runs() {
    let (mut engine, tables) = farm(KindCurves::Shadow);
    let booked = live_on_a(&mut engine, &tables, 1, 200_000);
    let open = open_of(&[("a", Some(ROOM))]);
    walk(&mut engine, &[], &open, &booked, NOW_MS);
    let held = charge(&engine, "a").unwrap();
    let job = JobId::parse("old-0").unwrap();
    let at = [0, 62_000, 3_600_000];
    assert_eq!(at.map(|ms| held.job_at(&job, ms).unwrap()), [FLAT; 3]);
}

/// The sizes, in GiB, of the burst's compiles, each its class's fullest: one target class each.
const SIZES_GIB: [u64; 4] = [15, 20, 30, 50];

/// The `size-fallback` label of the burst's compiles: a kind of their own, so the runs taught to
/// them leave the flat figure of `so`'s compiles, the 90th percentile of [`KIND`]'s last 32 peaks,
/// as it is.
const SIZED_KIND: &str = "mojo-compile.sized.build.kind";

/// The `size-class` label of the coverage compiles of a target whose compiles grow to `gib` GiB.
fn sized_class(gib: u64) -> String {
    format!("lib{gib}.mojo-compile.cov.build")
}

/// The memory series of a compile that grows to `gib` GiB as [`ramp`] grows to 20 GiB: by a 38th
/// of it a point of 8 s to its 296th second, then held to its end at 1,024 s.
fn ramp_to(gib: u64) -> Vec<u32> {
    let full = u32::try_from(gib * 1_024).unwrap();
    (0..128u32).map(|k| full * (k + 1).min(38) / 38).collect()
}

/// What a compile that grows to `gib` GiB holds at `age_ms`, in bytes (0 before its start and
/// from its end).
fn ramp_to_at(gib: u64, age_ms: i64) -> u64 {
    let Ok(age_ms) = u64::try_from(age_ms) else {
        return 0;
    };
    let point = usize::try_from(age_ms / (u64::from(EVERY) * 1_000)).unwrap();
    ramp_to(gib)
        .get(point)
        .map_or(0, |mib| u64::from(*mib) * MIB)
}

/// Asserts a burst of 34 compiles of 15 to 50 GiB each (955 GiB at their fullest together, more
/// than four times the host), on the host that books 228,646,187,008 B and runs three compiles
/// whose classes have no history left at their age (1,100 s old, each its flat figure,
/// 20,480 MiB, 60 GiB for the three, for as long as it runs), is admitted only while the sum of
/// every job's curve at its own age, time-aligned, stays within the host at every second ahead;
/// and that admission stops there: each compile left queued would put that sum past the host at
/// some second. The compiles' target classes have kept runs, all alike, so their 90th percentile
/// is the run: each grows to its size over 296 s and holds it to 1,024 s.
/// Catches a running job of no history dropped from the sum 62 s ahead (their 60 GiB taken again
/// by the burst) and a burst judged by its first minute alone.
#[test]
fn a_burst_of_compiles_of_15_to_50_gib_stops_where_their_sum_passes_the_host() {
    let (mut engine, tables) = farm(KindCurves::On);
    for gib in SIZES_GIB {
        for n in 0..8 {
            let key = format!("komira//src/lib{gib}:lib{gib} mojo_compile cov/tests/old{n}/t");
            let spec = spec_of_action(&key, (&sized_class(gib), SIZED_KIND));
            teach_run(
                &mut engine,
                &tables,
                (&format!("lib{gib}-old-{n}"), spec),
                &ramp_to(gib),
            );
        }
    }
    let booked = live_on_a(&mut engine, &tables, 3, 1_100_000);
    hear(&mut engine, "a", (1, 3 * FLAT), NOW_MS - 1_000);
    let sizes: Vec<u64> = (0..34).map(|n| SIZES_GIB[n % SIZES_GIB.len()]).collect();
    let flat_gib: u64 = sizes.iter().sum();
    assert_eq!(flat_gib, 955);
    let queue: Vec<JobRecord> = sizes
        .iter()
        .enumerate()
        .map(|(n, gib)| {
            let key = format!("komira//src/lib{gib}:lib{gib} mojo_compile cov/tests/b{n}/t");
            queued_spec(
                &tables,
                &format!("burst-{n}"),
                spec_of_action(&key, (&sized_class(*gib), SIZED_KIND)),
            )
        })
        .collect();
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut engine, &queue, &open, &booked, NOW_MS);
    let size_of = |job: &JobId| {
        let n: usize = job.as_str().trim_start_matches("burst-").parse().unwrap();
        sizes[n]
    };
    let placed: Vec<u64> = decided.iter().map(|(job, _, _)| size_of(job)).collect();
    // The sum, second by second over the next 1,100 s, of the jobs placed (each at its age from
    // now, its class's curve) and the three of no history (their flat figure while they run).
    let sum_at = |extra: Option<u64>, s: i64| -> u64 {
        let burst = placed.iter().chain(extra.as_ref());
        3 * FLAT + burst.map(|gib| ramp_to_at(*gib, s * 1_000)).sum::<u64>()
    };
    let fullest = |extra: Option<u64>| (0..1_100).map(|s| sum_at(extra, s)).max().unwrap();
    assert!(!placed.is_empty());
    assert!(fullest(None) <= ROOM, "{} > {ROOM}", fullest(None));
    let left: Vec<u64> = queue
        .iter()
        .filter(|job| !decided.iter().any(|(placed, _, _)| *placed == job.id))
        .map(|job| size_of(&job.id))
        .collect();
    assert!(!left.is_empty());
    for gib in left {
        assert!(
            fullest(Some(gib)) > ROOM,
            "a {gib} GiB compile was left with room for it"
        );
    }
}
