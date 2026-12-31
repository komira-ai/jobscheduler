//! A host's jobs summed over the rest of their lives, under `--placement-curves on`
//! (`memory_room`, `docs/design/memory-host-charge.md`, section 1): each job on a host is, at each
//! offset ahead, the mean of what its class's kept runs still running at the age it will be there
//! held then (a run that has ended is left out), so the growth a compile has still to make is in
//! the sum at the offset it makes it at, and a queued job is placed only when that sum and its own
//! curve fit the host together at every point. The tests model the class in the test itself (the
//! functions [`full`], [`short`] and [`curve_half_mib`]) and compare the sum with it second by
//! second, so the sum is exact.
//!
//! The rig is the farm's: Mojo compiles of one class, `so`, on a host that books 219,119 MiB
//! and whose reading shows 16,445 MiB beyond what its jobs hold, as the job service's refusal
//! lines read. The class's 64 kept runs are compiles that grow from 2 GiB for as long as they run,
//! a point every 32 s:
//! - 32 full compiles of 3,008 s (94 points) that grow to 20,480 MiB at their end;
//! - 32 short ones of 1,216 s (38 points) that grow to 12,288 MiB at theirs.
//!
//! Compiles of the class run on the host, placed two minutes apart (2 minutes old and older), and
//! each is a full one: each reports what a full compile holds at its age, so the reading shows
//! their sum and the residual. At a moment of its age the short runs reached (under 1,216 s) a job
//! is the mean of all 64 runs; from the short runs' end on it is the full runs alone, whatever its
//! age.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId, JobRecord};
use js_sizing::faded;

use super::super::Engine;
use super::HostCharge;
use super::tests::{
    Refused, charge, hear, memory_refusal_at, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books: its schedulable memory, as the farm's hosts booked it.
const ROOM: u64 = 219_119 * MIB;

/// What `a`'s reading shows beyond what its jobs hold, as the farm's refusal line read it.
const RESIDUAL_MIB: u64 = 16_445;

/// The seconds of a point of the class's memory series.
const EVERY: u32 = 32;

/// What each job of the class on `a` books flat.
const FLAT: u64 = 20 * GIB;

/// The series of a compile of `points` points a point every [`EVERY`] seconds, in MiB: 2,048 MiB
/// at its first, growing evenly to `peak` at its last.
fn compile(points: u32, peak: u32) -> Vec<u32> {
    let last = points - 1;
    (0..points)
        .map(|n| 2_048 + (peak - 2_048) * n / last)
        .collect()
}

/// A full compile: 3,008 s, growing to 20,480 MiB.
fn full_points() -> Vec<u32> {
    compile(94, 20_480)
}

/// A short compile: 1,216 s, growing to 12,288 MiB.
fn short_points() -> Vec<u32> {
    compile(38, 12_288)
}

/// What a full compile holds `age_s` seconds old, in MiB; 0 once it has ended.
fn full_at(age_s: u64) -> u64 {
    full(age_s / u64::from(EVERY))
}

/// Teaches the engine's history `so`: 64 runs, a full compile and a short one by turns.
fn teach(engine: &mut Engine, tables: &Tables) {
    for n in 0..64 {
        let points = if n % 2 == 0 {
            full_points()
        } else {
            short_points()
        };
        let id = format!("so-{n:02}");
        let job = memory_run_at(tables, (&id, "so"), (EVERY, &points));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
}

/// The ages of `count` compiles on `a` at [`NOW_MS`], in seconds: placed two minutes apart, the
/// youngest two minutes old.
fn ages(count: u64) -> Vec<u64> {
    (1..=count).map(|n| 120 * n).collect()
}

/// Host `a`, whose memory the walk judges by its charge, with full compiles of `so` of `ages`
/// running on it, each reporting what a full compile holds at its age, and the reading of `a`
/// showing [`RESIDUAL_MIB`] beside them, both heard 1 s before [`NOW_MS`]; and one compile of the
/// class queued.
struct Host {
    engine: Engine,
    booked: Vec<(&'static str, Booked)>,
    queued: JobRecord,
}

impl Host {
    fn new(ages: &[u64]) -> Self {
        let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
        teach(&mut engine, &tables);
        let model = queued_of(&tables, "model", "so");
        let mut booked = Vec::new();
        let mut reports = BTreeMap::new();
        for (n, age_s) in ages.iter().enumerate() {
            let name = format!("so-on-a-{n:02}");
            let held = (Some(&model), FLAT);
            let age_ms = Some(age_s * 1_000);
            booked.push(("a", running(&mut engine, ("a", &name), held, age_ms)));
            reports.insert(name, full_at(*age_s) * MIB);
        }
        let used = reports.values().sum::<u64>() + RESIDUAL_MIB * MIB;
        hear(&mut engine, "a", (1, used), NOW_MS - 1_000);
        engine.jobs_memory_heard(&host("a"), &reports, at(NOW_MS - 1_000));
        let queued = queued_of(&tables, "so-next", "so");
        Self {
            engine,
            booked,
            queued,
        }
    }

    /// Walks the queued compile over `a` at [`NOW_MS`]: where it was placed, and the
    /// `memory-curve` refusal of `a`.
    fn walk(&mut self) -> (Vec<String>, Refused) {
        let open = open_of(&[("a", Some(ROOM))]);
        let queued = [self.queued.clone()];
        let decided = walk(&mut self.engine, &queued, &open, &self.booked, NOW_MS);
        (
            placed_on(&decided),
            memory_refusal_at(&mut self.engine, "a"),
        )
    }

    /// `a`'s sum as a walk at [`NOW_MS`] that places nothing finds it.
    fn charge(&mut self) -> HostCharge {
        let open = open_of(&[("a", Some(ROOM))]);
        let decided = walk(&mut self.engine, &[], &open, &self.booked, NOW_MS);
        assert!(decided.is_empty());
        charge(&self.engine, "a").unwrap()
    }
}

/// What a full compile holds at point `j` of its series, in MiB, 0 once it has ended.
fn full(j: u64) -> u64 {
    usize::try_from(j)
        .ok()
        .and_then(|j| full_points().get(j).copied())
        .map_or(0, u64::from)
}

/// What a short compile holds at point `j` of its series, in MiB, 0 once it has ended.
fn short(j: u64) -> u64 {
    usize::try_from(j)
        .ok()
        .and_then(|j| short_points().get(j).copied())
        .map_or(0, u64::from)
}

/// What a job of the class `age_s` seconds old is, `t_s` seconds on, in half MiB: the mean of the
/// class's runs still running at the point its age is in then (all 64 before the short runs' 38th
/// point ends at 1,216 s, the 32 full ones after), whatever the job's age now.
fn curve_half_mib(age_s: u64, t_s: u64) -> u64 {
    let point = (age_s + t_s) / u64::from(EVERY);
    if point < 38 {
        full(point) + short(point)
    } else {
        2 * full(point)
    }
}

/// The sum of the jobs of `ages`, `t_s` seconds ahead, in bytes, from the model.
fn modelled(ages: &[u64], t_s: u64) -> u64 {
    let half: u64 = ages.iter().map(|age| curve_half_mib(*age, t_s)).sum();
    half * MIB / 2
}

/// Asserts the rig and the model: a job of the class new, and jobs 120 s, 1,200 s and 1,320 s old
/// (the last of which the short runs did not reach), are the model's curves at each of the
/// seconds a point of 32 s starts at, a point before and a point after, to the end of the runs; the
/// full compiles' 20,480 MiB at the 3,008th second is the last point. Catches a curve that counts a
/// run that had ended as holding what it held, or as holding 0 (half a full compile after the short
/// runs' end for a job younger than them), and a point read at the wrong age.
#[test]
fn the_model_of_the_class_is_the_sum_s_curve() {
    let mut a = Host::new(&[120, 1_200, 1_320]);
    let held = a.charge();
    let jobs = ["so-on-a-00", "so-on-a-01", "so-on-a-02"];
    let ages = [120, 1_200, 1_320];
    for (name, age) in jobs.into_iter().zip(ages) {
        let job = JobId::parse(name).unwrap();
        for t in (62..3_100).step_by(7) {
            let found = held.job_at(&job, t * 1_000).unwrap();
            assert_eq!(found, curve_half_mib(age, t) * MIB / 2, "{name} {t}");
        }
    }
    assert_eq!(full(93), 20_480);
    assert_eq!(short(37), 12_288);
}

/// What the residual adds to the host's sum `t_s` seconds ahead, in bytes: the reading's
/// [`RESIDUAL_MIB`] beyond the jobs, faded to nothing from the 62nd second ([`faded`]).
fn residual_at(t_s: u64) -> u64 {
    let residual = i64::try_from(RESIDUAL_MIB * MIB).unwrap();
    u64::try_from(faded(residual, t_s * 1_000)).unwrap()
}

/// The sum of the compiles and the refusal of the queued compile, by the model: the first 32 s
/// point of the queued compile at which the fullest the compiles on the host get over it, the
/// residual faded in, and the point itself do not fit [`ROOM`], as `(counted, new, offset in ms)`,
/// or `None` when every point fits. Each compile is at least what it reports (a full compile's
/// figure at its age) while its curve runs, which its curve, the mean of the runs, is never below.
fn first_over(ages: &[u64]) -> Option<(u64, u64, u64)> {
    for point in 0..94u64 {
        let new = curve_half_mib(0, point * 32) * MIB / 2;
        let from = point * 32;
        let totals: Vec<u64> = (from..from + 32)
            .map(|t| modelled(ages, t) + residual_at(t))
            .collect();
        let most = totals.iter().copied().max().unwrap();
        if most + new > ROOM {
            let first = totals.iter().position(|total| *total == most).unwrap();
            return Some((most, new, (from + u64::try_from(first).unwrap()) * 1_000));
        }
    }
    None
}

/// Walks the queued compile over a host with the compiles of `ages` and returns the figures of its
/// `memory-curve` refusal, `(counted, new, offset in ms)`, after asserting they are the model's
/// ([`first_over`]), that its correction there is the residual's, faded, and that the host's sum
/// is the model's, second by second, from the 62nd to the end of the runs.
fn refused_by_the_model(ages: &[u64]) -> (u64, u64, u64) {
    let mut a = Host::new(ages);
    let (placed, refused) = a.walk();
    assert!(placed.is_empty(), "{placed:?}");
    let (counted, new, offset) = first_over(ages).unwrap();
    let figures = ("so-next".to_owned(), counted, new, ROOM);
    let correction = i128::from(residual_at(offset / 1_000));
    assert_eq!(refused, Some((figures, (offset, correction))));
    let held = charge(&a.engine, "a").unwrap();
    for t in 62..3_100 {
        assert_eq!(held.total_at(t * 1_000), modelled(ages, t), "{t}");
    }
    (counted, new, offset)
}

/// Asserts a compile is refused on a host whose compiles, each over the rest of its life, will fill
/// it: the host's sum is the model's, second by second from the 62nd to the end of the runs (the 19
/// compiles, each the mean of the runs still running at each point, the ended left out), and the
/// twentieth is refused as `memory-curve` at the first point of its own curve where that sum and its
/// figure do not fit 219,119 MiB, the 8th (offset 248 s, past the fade, so with no correction), with
/// the model's figures there, 226,053,586,944 bytes beside its 3,890,216,960. Catches a running job
/// charged the most its class held from an age to its end at every offset, the growth still to
/// come after an offset charged at it, and the first point over mistaken for the largest.
#[test]
fn a_compile_is_refused_where_the_compiles_on_the_host_will_grow_past_its_room() {
    let figures = refused_by_the_model(&ages(19));
    assert_eq!(figures, (226_053_586_944, 3_890_216_960, 248_000));
}

/// Asserts a report is held and never below the curve: the 20 compiles, 2 to 40 minutes old, each
/// charged the larger of its curve and what it reports (a full compile's figure at its age, which
/// the curve, the mean of all the runs, is never under while it runs), hold 230,603,358,208 bytes
/// at once with the reading's 16,445 MiB beside them, over the 219,119 MiB the host books before
/// the twenty-first compile's 2,048 MiB: it is refused as `memory-curve` at the first point of its
/// curve, offset 0, the correction there the residual's 16,445 MiB whole. The sum from the 62nd
/// second is the model's. Where a report lowered a term by fading (the compiles under 1,216 s old
/// reported less than their curve) the sum at offset 0 was 222,283,431,936 bytes and the refusal
/// came at the fourth point, 120 s ahead. Catches a report that lowers a term below its curve.
#[test]
fn a_compile_is_refused_at_once_where_the_compiles_curves_with_the_reading_fill_the_host() {
    let figures = refused_by_the_model(&ages(20));
    assert_eq!(figures, (230_603_358_208, 2_147_483_648, 0));
}

/// Asserts the boundary: a host with six of the compiles (2 to 12 minutes old), whose growth to
/// come and the new compile's curve fit its room (no point of the model is over), places the queued
/// compile, and refuses nothing. Catches a sum that refuses every compile beside growing ones.
#[test]
fn a_compile_is_placed_where_the_growth_to_come_fits() {
    let ages = ages(6);
    assert_eq!(first_over(&ages), None);
    let mut a = Host::new(&ages);
    let (placed, refused) = a.walk();
    assert_eq!(placed, ["so-next@a"]);
    assert_eq!(refused, None);
}
