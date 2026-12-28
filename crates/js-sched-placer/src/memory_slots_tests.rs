//! The memory sum judged over the offsets ahead under `--placement-curves on`: a job fits a memory
//! curve host when, at every point of its own curve from age 0, the largest the host's sum is over
//! the point (each of the host's jobs at its own age: the mean over its class's kept runs still
//! running at the age it will be there of what each held then, a run that ended left out, no
//! margin; and the reading, faded over 62 s) and the point's figure are within the host's
//! schedulable memory. A job the walk places is then in the sum by the curve it was tested by. Each
//! walk is over host `a`, 88 cores and 256 GiB held to a room the test names, read once 1 s before
//! the walk with [`USED`] in use (a fresh memory reading, and no CPU window, so the CPU is judged
//! by the jobs' curves alone). The host also holds [`KEEPER`], a job of nothing that started long
//! before the reading, so the reading saw a job and counts in full as the host's own memory beside
//! the jobs (a reading no job ran in is no job's and is never above 0 in the sum).
//!
//! The classes are taught 24 runs each, memory only:
//! - `compile` holds 1 GiB for 40 s, then 15 GiB for 20 s: its peak comes late;
//! - `short` holds 8 GiB for 10 s;
//! - `long` holds 8 GiB for 60 s.
//!
//! The runs of each of these classes are alike, so a curve is the same whatever the runs' weights:
//! what its runs held at that age (`compile`: 1 GiB for its first 40 s, 15 GiB for the 20 after),
//! and no run of these classes ends before the others, so the runs still running at each age are
//! all of them.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord};
use js_sched::RefusalKind;
use js_types::HostId;
use js_types::sched::usage::NodeLoad;

use super::super::curve_room::LiveJob;
use super::HostCharge;
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{memory_run, queued_of, run_booking, teach_memory};
use crate::sizes::{Curves, JobSizes};
use js_sizing::faded;

const GIB: u64 = 1 << 30;

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

/// What host `a` reads in use before the walk beside its jobs: 1 GiB, which no job accounts for.
const USED: u64 = GIB;

/// What a job of `compile` is charged at its peak, from its 40th second to its 60th.
const PEAK: u64 = 15 * GIB;

/// What a job of `short` or `long` is charged while its runs held memory.
const EIGHT: u64 = 8 * GIB;

/// The job of nothing host `a` holds: it books no memory and no cores, has no class, and started
/// 100 s before [`NOW_MS`], so the reading saw it and counts in full beside the jobs.
const KEEPER: &str = "keeper";

/// What a running job books flat: the mean charge does not read it.
const BOOKED: u64 = 16 * GIB;

/// `secs` seconds as the parts `(seconds, MiB)` in order, a point a second.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect()
}

/// Host `a` under `--placement-curves on`, held to `room` of memory, taught the three classes and
/// read once with `used` in use, and holding [`KEEPER`]: the engine, its job tables and the host as
/// the walk offers it.
fn host_a(room: u64, used: u64) -> (Engine, Tables, BTreeMap<HostId, OpenHost>) {
    let settings = Settings {
        curves: Curves::On,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    let shape = capped_shape(88_000, 256 * GIB);
    engine.host_up(&host("a"), &shape, at(0));
    let tables = Tables::new();
    let compile = series(&[(40, 1024), (20, 15 * 1024)]);
    teach_memory(engine.sizes(), &tables, ("compile", 24), &compile);
    teach_memory(
        engine.sizes(),
        &tables,
        ("short", 24),
        &series(&[(10, 8192)]),
    );
    teach_memory(
        engine.sizes(),
        &tables,
        ("long", 24),
        &series(&[(60, 8192)]),
    );
    let reading = NodeLoad {
        seq: 1,
        mono_usec: 5_000_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    };
    engine.heard(&host("a"), Some(&reading), at(NOW_MS - 1_000));
    keeper(&mut engine);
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
    (engine, tables, BTreeMap::from([(host("a"), offer)]))
}

/// [`KEEPER`] on host `a`: a live job booking nothing, charged 0, started before the reading.
fn keeper(engine: &mut Engine) {
    let job = JobId::parse(KEEPER).unwrap();
    let booked = Booked::Shape {
        cpu_millis: 0,
        memory_bytes: 0,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &host("a"), booked, Vec::new(), false);
    let mut bits = [0u8; 16];
    bits[..KEEPER.len()].copy_from_slice(KEEPER.as_bytes());
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: host("a"),
        flat_millis: 0,
        memory_bytes: 0,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - 100_000),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(job, held);
}

/// A job of `class` on host `a`, started `age_ms` before [`NOW_MS`] and booking [`BOOKED`] flat, as
/// the pass holds it once its record is read.
fn running(engine: &mut Engine, tables: &Tables, (name, class): (&str, &str), age_ms: u64) {
    let record = queued_of(tables, name, class);
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: BOOKED,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&record.id, &host("a"), booked, Vec::new(), false);
    let mut bits = [0u8; 16];
    bits[..name.len()].copy_from_slice(name.as_bytes());
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: host("a"),
        flat_millis: 1_000,
        memory_bytes: BOOKED,
        memory_key: Some(JobSizes::key_of(&record)),
        mean_keys: Some(JobSizes::mean_keys_of(&record)),
        started_ms: Some(NOW_MS - age_ms),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(record.id, held);
}

/// What one walk of `queued` over `open` showed: the jobs it placed, in order, and the latest
/// `memory-curve` refusal of host `a` (the job, what the host counted at the first point over, what
/// the job added there and the limit), with the offset in milliseconds it was found at and how many
/// there were.
struct Walked {
    placed: Vec<String>,
    refused: Option<(String, u64, u64, u64)>,
    at_ms: Option<u64>,
    refusals: u64,
}

/// Walks `queued` over `open` at [`NOW_MS`].
fn walk(engine: &mut Engine, open: &BTreeMap<HostId, OpenHost>, queued: &[JobRecord]) -> Walked {
    engine.set_room(Room::of(open, &[]));
    engine.heard(&host("a"), None, at(NOW_MS));
    let (decided, _) = engine.walk_jobs(queued, open, at(NOW_MS));
    let refused = engine.take_refused();
    let latest = refused.latest(&host("a"), RefusalKind::MemoryCurve);
    let at_ms = latest.and_then(|(_, refusal)| refusal.terms.as_ref().map(|t| t.offset_ms));
    let latest = latest.map(|(job, refusal)| {
        let (counted, new, limit) = (refusal.counted, refusal.new, refusal.limit);
        (job.to_string(), counted, new, limit)
    });
    Walked {
        placed: decided
            .into_iter()
            .map(|(job, ..)| job.to_string())
            .collect(),
        refused: latest,
        at_ms,
        refusals: refused.count(&host("a"), RefusalKind::MemoryCurve),
    }
}

/// The queued jobs `names`, each `(id, class)`.
fn queued(tables: &Tables, names: &[(&str, &str)]) -> Vec<JobRecord> {
    let of = |(id, class): &(&str, &str)| queued_of(tables, id, class);
    names.iter().map(of).collect()
}

/// What the reading's 1 GiB adds at `ms` ahead, faded.
fn reading_at(ms: u64) -> u64 {
    u64::try_from(faded(i64::try_from(USED).unwrap(), ms)).unwrap()
}

/// The sum of host `a` as the last walk left it.
fn sum(engine: &Engine) -> HostCharge {
    engine.remaining.charges[&host("a")].clone()
}

/// What `charge`'s jobs alone hold `ms` ahead: its total less the readings' correction.
fn jobs_at(charge: &HostCharge, ms: u64) -> u64 {
    u64::try_from(i128::from(charge.total_at(ms)) - i128::from(charge.correction_at(ms))).unwrap()
}

/// Asserts that five compiles queued together, whose peaks come late, are in the sum at their peak
/// where they reach it once placed, so a short job fits beside them before it and a long one that
/// would meet it does not. Host `a` is held to 80 GiB and reads 1 GiB in use. Each compile is tested
/// by its curve and added by it once placed, 1 GiB for 40 s and 15 GiB for the 20 after, so the walk
/// places all five: the fifth is tested against four compiles' 60 GiB and the reading's 0.1 GiB left
/// at 40 s, and its 15 GiB at their peak, 75.1 GiB, within 80. The short job behind them (8 GiB for
/// 10 s) is placed: the compiles hold 5 GiB and the reading 1 GiB over its 10 s. The long job (8 GiB
/// for 60 s) is refused as `memory-curve` at offset 40 000 ms, where the five compiles' 75 GiB and the
/// reading's 0.1 GiB beside them are counted, its 8 GiB new, the 80 GiB limit. The jobs' part of the
/// host's sum is 13 GiB for 10 s, 5 GiB to 40 s, 75 GiB for the 20 s after and nothing after. Catches
/// the compiles' peak charged from their first second (75 GiB at offset 0, refusing the short job
/// there), and a peak not charged where they reach it together, which placed the long job into it.
#[test]
fn compiles_with_late_peaks_leave_room_before_their_peak_and_none_at_it() {
    let room = 80 * GIB;
    let (mut engine, tables, open) = host_a(room, USED);
    let names = [
        ("c0", "compile"),
        ("c1", "compile"),
        ("c2", "compile"),
        ("c3", "compile"),
        ("c4", "compile"),
        ("short-0", "short"),
        ("long-0", "long"),
    ];
    let walked = walk(&mut engine, &open, &queued(&tables, &names));
    assert_eq!(walked.placed, ["c0", "c1", "c2", "c3", "c4", "short-0"]);
    let at_peak = 5 * PEAK + reading_at(40_000);
    // The long job is refused at offset 40 000 ms, where the compiles' peak is counted and its
    // 8 GiB does not fit beside it.
    let refused = ("long-0".to_owned(), at_peak, EIGHT, room);
    assert_eq!(walked.refused, Some(refused));
    assert_eq!(walked.at_ms, Some(40_000));
    assert_eq!(walked.refusals, 1);
    assert!(at_peak + EIGHT > room);
    let charge = sum(&engine);
    let ms = [0, 9_999, 10_000, 39_999, 40_000, 59_999, 60_000];
    let expected = [13, 13, 5, 5, 75, 75, 0].map(|gib| gib * GIB);
    assert_eq!(ms.map(|ms| jobs_at(&charge, ms)), expected);
    assert_eq!(charge.total_at(0), 5 * GIB + EIGHT + USED);
}

/// Asserts that two compiles whose peaks would meet are never placed together past the host's
/// memory, and that two whose peaks fall apart are. Host `a` is held to 30 GiB, less than two
/// compiles' peaks (30 GiB) with the reading's 0.1 GiB left at 40 s, and more than one's with it.
/// - Two compiles queued at once: the first is placed, the second is refused as `memory-curve` at
///   offset 40 000 ms, where both would peak, with the first's 15 GiB and the reading's 0.1 GiB
///   beside it counted and its own 15 GiB new.
/// - A compile 4 s old on the host (1 GiB for its next 36 s and its 15 GiB peak for the 20 after)
///   refuses a new one (its peak 40 to 60 s ahead) the same way, with the old one's 15 GiB and the
///   reading's 0.1 GiB counted where both peak.
/// - A compile 30 s old (1 GiB for its next 30 s, then it ends) leaves room for a new one, whose
///   peak comes after it ended.
///
/// Catches a test of memory at one point alone (now, or the new job's peak by itself), which
/// either places two peaks that meet, as when a host swapped and a job was left 1 GiB, or keeps
/// a host from a job whose peak comes after the running one's.
#[test]
fn two_compiles_whose_peaks_would_meet_are_never_placed_together_past_memory() {
    let room = 30 * GIB;
    let meeting = PEAK + reading_at(40_000);
    assert!(meeting + PEAK > room);

    let (mut engine, tables, open) = host_a(room, USED);
    let walked = walk(
        &mut engine,
        &open,
        &queued(&tables, &[("c0", "compile"), ("c1", "compile")]),
    );
    assert_eq!(walked.placed, ["c0"]);
    let refused = ("c1".to_owned(), meeting, PEAK, room);
    assert_eq!(walked.refused, Some(refused));
    assert_eq!(walked.at_ms, Some(40_000));

    for (age_ms, placed) in [(4_000, false), (30_000, true)] {
        // The host reads 2 GiB: the running compile's 1 GiB now and 1 GiB beside it.
        let used = USED + GIB;
        let (mut engine, tables, open) = host_a(room, used);
        running(&mut engine, &tables, ("old", "compile"), age_ms);
        let walked = walk(&mut engine, &open, &queued(&tables, &[("new", "compile")]));
        let expected: Vec<&str> = if placed { vec!["new"] } else { Vec::new() };
        assert_eq!(walked.placed, expected, "beside a compile {age_ms} ms old");
        let figures = walked
            .refused
            .map(|(job, counted, new, limit)| (job, counted + new > limit, new, limit));
        let refused = (!placed).then(|| ("new".to_owned(), true, PEAK, room));
        assert_eq!(figures, refused, "beside a compile {age_ms} ms old");
    }
}

/// Asserts the edges of a running job's term against the reading. A job of `compile` exactly 38 s
/// old is 1 GiB for its next 2 s, its 15 GiB peak for the 20 s after and nothing after, as its runs
/// ended. One 39 s old is 1 GiB for 1 s and 15 GiB for 20, to the second its runs ended in (a term
/// is exact to the second, not to a slot of two). And a job of `short` started 500 ms ago, after the
/// reading, is not netted from it: a reading of 3 GiB is carried in full beside the job's own 8
/// GiB. Catches a point that charges a job the larger or the mean of the ages it covers, and a
/// reading netted of a job it never saw, which hides what the host holds.
#[test]
fn a_job_partway_into_a_point_is_charged_exactly_and_a_late_one_is_not_netted() {
    for (age_ms, edge) in [(38_000, 2_000), (39_000, 1_000)] {
        let (mut engine, tables, open) = host_a(96 * GIB, USED);
        running(&mut engine, &tables, ("run-1", "compile"), age_ms);
        assert!(walk(&mut engine, &open, &[]).placed.is_empty());
        let charge = sum(&engine);
        let job = JobId::parse("run-1").unwrap();
        let at = |ms: u64| charge.job_at(&job, ms).unwrap();
        let end = edge + 20_000;
        let found = [0, edge - 1, edge, end - 1, end].map(at);
        assert_eq!(found, [GIB, GIB, PEAK, PEAK, 0], "{age_ms}");
    }
    let (mut engine, tables, open) = host_a(96 * GIB, 3 * GIB);
    running(&mut engine, &tables, ("run-1", "short"), 500);
    assert!(walk(&mut engine, &open, &[]).placed.is_empty());
    assert_eq!(sum(&engine).total_at(0), EIGHT + 3 * GIB);
}

/// Teaches host `a`'s engine the class `build`: ten runs in order, the `long` ones (by position)
/// holding 2 GiB for 20 s and then 50 GiB until their 120th second, the rest 2 GiB for 20 s.
fn teach_build(engine: &mut Engine, long: &[usize]) {
    let short = series(&[(20, 2048)]);
    let long_run = series(&[(20, 2048), (100, 50 * 1024)]);
    for at in 0..10u64 {
        let points = if long.contains(&usize::try_from(at).unwrap()) {
            &long_run
        } else {
            &short
        };
        // Each run is made in a store of its own and ends a second after the one before, the last a
        // second before the walk: they end within one step of the weight's decay, so they weigh
        // the same and the mean of the runs is the plain mean.
        let end_ms = NOW_MS - (10 - at) * 1_000;
        let own = Tables::new();
        own.set_ms(end_ms - u64::try_from(points.len()).unwrap() * 1_000);
        let run = memory_run(&own, (&format!("build-run-{at}"), "build"), points);
        assert!(engine.sizes().observe(&run, run_booking()), "{}", run.id);
    }
}

/// The `count` queued jobs `b00`, `b01`, ... of `build`.
fn builds(tables: &Tables, count: usize) -> Vec<JobRecord> {
    let names: Vec<String> = (0..count).map(|at| format!("b{at:02}")).collect();
    let names: Vec<(&str, &str)> = names.iter().map(|name| (name.as_str(), "build")).collect();
    queued(tables, &names)
}

/// Asserts that jobs of a class whose runs are half short and half long and large are each charged,
/// once past the short runs' end, what the runs still running then hold, so a walk places no more
/// of them on a host than fit if every one of them runs long. The class `build` keeps five runs
/// that hold 2 GiB for 20 s and five, the newest, that then hold 50 GiB until their 120th second. A
/// queued job is tested by the curve it is added by once placed: 2 GiB for 20 s and 50 GiB (the
/// long runs, the only ones still running) for the 100 s after. Host `a` is held to 101 GiB and
/// reads 1 GiB; of thirty queued jobs exactly two are placed (the 2nd is tested at 20 s against
/// 50 GiB, the reading's 0.15 GiB left there and its own 50 GiB, which fit; the 3rd against
/// 2 x 50 GiB, which do not), the 3rd is refused as `memory-curve` at offset 20 000 ms with its own 50 GiB
/// there and holds the host, and the jobs' part of the host's sum is 4 GiB for 20 s, 100 GiB to the
/// 120th second and nothing after. A job that ends at 20 s, as half in ten do, leaves the host at
/// the next walk with its curve, so the jobs behind wait the 20 s it takes to tell a short job from
/// a long one. Catches the short runs that ended counted 0 (each job 25 GiB from 20 s: four placed,
/// which count 200 GiB once they outlive the short runs) and the long runs' peak charged from the
/// first second.
#[test]
fn jobs_of_a_class_with_half_its_runs_long_are_charged_the_long_runs_past_the_short_ones_end() {
    let room = 101 * GIB;
    let (mut engine, tables, open) = host_a(room, USED);
    teach_build(&mut engine, &[5, 6, 7, 8, 9]);
    let walked = walk(&mut engine, &open, &builds(&tables, 30));
    let charge = sum(&engine);
    let ms = [0, 19_999, 20_000, 119_999, 120_000];
    let jobs = ms.map(|ms| jobs_at(&charge, ms));
    assert_eq!(walked.placed.len(), 2);
    assert_eq!(jobs[..2], [4 * GIB, 4 * GIB]);
    assert_eq!(jobs[2..4], [100 * GIB, 100 * GIB]);
    assert_eq!(jobs[4], 0);
    assert_eq!(charge.total_at(0), 4 * GIB + USED);
    let (job, counted, new, limit) = walked
        .refused
        .expect("the next job is refused as memory-curve");
    assert_eq!((job.as_str(), limit), ("b02", room));
    assert_eq!(counted, jobs[2] + reading_at(20_000));
    assert_eq!(new, 50 * GIB);
    assert_eq!(walked.at_ms, Some(20_000));
    assert!(counted + new > room);
    assert!(charge.peak().total <= room);
}

/// Asserts how many runs are long does not dilute what a job is charged past the short runs' end:
/// with nine short runs and one long one taught, a queued job of the class is tested, as it is
/// added once placed, by 2 GiB for 20 s and the long run's 50 GiB for the 100 s after (the one run
/// still running there), as with five long runs in ten. Host `a` is held to 101 GiB and reads
/// 1 GiB; of fifteen queued jobs two are placed and the 3rd is refused as `memory-curve` at offset
/// 20 000 ms with its own 50 GiB; the jobs' part of the sum is 4 GiB for 20 s, 100 GiB to the 120th
/// second and nothing after. Catches the long run's figure diluted by the nine short runs that
/// ended (a tenth of it, 5 GiB, so all fifteen placed and none refused), and a long run ignored
/// (2 GiB for the job's life).
#[test]
fn a_job_of_a_class_with_one_long_run_in_ten_is_charged_the_long_run_past_the_short_ones_end() {
    let room = 101 * GIB;
    let (mut engine, tables, open) = host_a(room, USED);
    teach_build(&mut engine, &[0]);
    let walked = walk(&mut engine, &open, &builds(&tables, 15));
    let charge = sum(&engine);
    let ms = [0, 19_999, 20_000, 119_999, 120_000];
    let jobs = ms.map(|ms| jobs_at(&charge, ms));
    assert_eq!(walked.placed.len(), 2);
    assert_eq!(jobs[..2], [4 * GIB, 4 * GIB]);
    assert_eq!(jobs[2..4], [100 * GIB, 100 * GIB]);
    assert_eq!(jobs[4], 0);
    let (job, counted, new, limit) = walked
        .refused
        .expect("the next job is refused as memory-curve");
    assert_eq!((job.as_str(), limit), ("b02", room));
    assert_eq!(counted, jobs[2] + reading_at(20_000));
    assert_eq!(new, 50 * GIB);
    assert_eq!(walked.at_ms, Some(20_000));
}
