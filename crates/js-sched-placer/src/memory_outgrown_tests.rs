//! A class whose live jobs outgrow everything its ended runs taught it, under
//! `--placement-curves on` (`memory_room`), on hosts judged by the memory sum
//! (`docs/design/memory-host-charge.md`, sections 1 and 6): a job on a host is its class's curve
//! from its own age (at each point the largest, over the lengths the runs reaching it have, of the
//! mean by run of the runs at least that long, the runs that had ended left out), and a job that
//! reports holding more than that is its report, held to the end of its curve (one that reports
//! less is its curve); a queued job is tested by its class's curve from age 0. No class-mate
//! raises another job, and no margin or flat booking caps or lifts anything.
//!
//! The rig is a farm's: one class of Mojo compiles, `sdk_exec`, whose 538 ended runs held at most
//! 10.8 GiB (a quarter of them about 50 s at 2 GiB, the rest about 700 s peaking at 8.3 to
//! 10.8 GiB after their 128th second), and which then began a group of compiles that grow to 19
//! to 22 GiB and had not ended 20 minutes in. One host that books 219,119 MiB took ten of the
//! large compiles in two minutes beside a reading of 145,781 MiB, and its jobs' slice then sat at
//! its cap. Here the class is taught 64 runs of that shape:
//! - 16 short runs of 50 s, a point a second: 512 MiB for 10 s, then 2,048 MiB;
//! - 48 long runs of 704 s, 8 s a point: 512 MiB for 8 s, 4,864 MiB to their 128th second, then
//!   9,504 MiB to their end, or 10,560 MiB for four of them.
//!
//! So a new job of the class is tested at each point of 8 s by the largest of the means by run
//! over the runs at least as long as each length the runs have there: 512 MiB for its first 8
//! s, 4,864 MiB to its 128th second (the 48 long runs' mean; the mean of all 64 runs to the
//! 56th second, 4,160 MiB, is below it, the short runs holding 2,048 MiB), and 9,592 MiB ((44 x
//! 9,504 + 4 x 10,560) / 48) to its 704th, and it books 12,800 MiB flat. A job 200 s old is the
//! same 9,592 MiB to its 704th second. Three jobs of the large group run on host `b`, 364 to
//! 390 s old, and report holding 16 GiB each. Host `a` books 219,119 MiB and its reading shows
//! 145,781 MiB in use, and its agent reports a 64 GiB swap file and zswap on, as the rig's
//! capped hosts do.
//!
//! The reading is the host's whole memory, and it fades out of the sum over 62 s (the jobs it shows
//! are in the sum by their own curves), so what limits the burst is the class's curve at the
//! seconds the jobs hold most together: 22 jobs at 9,592 MiB (211,024 MiB) fit the 219,119 MiB a
//! host books, 23 do not. Before, the reading was held at every offset and the burst was cut at
//! seven, by a class floor at four.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId, JobRecord};

use super::super::Engine;
use super::HostCharge;
use super::tests::{
    Figures, charge, hear, memory_of, memory_refusal_at, naming, open_of, placed_on, running, walk,
    world,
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

/// What host `a` books: its schedulable memory, as the farm's host booked it.
const ROOM: u64 = 219_119 * MIB;

/// What `a`'s reading shows in use before the burst.
const USED: u64 = 145_781 * MIB;

/// What each large job of the class on `b`, and the job that outgrew its class on `a`, reports.
const LARGE: u64 = 16 * GIB;

/// The ages of the large jobs on `b` at [`NOW_MS`], in milliseconds.
const LARGE_AGES: [u64; 3] = [390_000, 372_000, 364_000];

/// How many jobs of the class the burst queues: ten more than `a` takes.
const BURST: usize = 40;

/// How many of them `a` takes: 22 at 9,592 MiB hold 211,024 MiB, within the 219,119 MiB it books.
const TAKEN: usize = 22;

/// What a new job of the class is tested by from its 128th second to its 704th: 9,592 MiB, the long
/// runs' mean there.
const TAIL_MIB: u64 = 9_592;

/// What a job 200 s old is charged to its 704th second, the long runs' mean there: 9,592 MiB.
const PEAK_MIB: u64 = 9_592;

/// What a queued job of the class is tested by over its 8th to 128th second: 4,864 MiB, the long
/// runs' mean there, which is above the mean of all 64 runs to the 56th second (4,160 MiB) because
/// the longer runs hold more than the short ones.
const LONG_MIB: u64 = 4_864;

/// The series of a long run, 8 s a point over 704 s: 512 MiB, then 4,864 MiB to 128 s, then
/// `peak` MiB.
fn long_run(peak: u32) -> Vec<u32> {
    [vec![512], vec![4_864; 15], vec![peak; 72]].concat()
}

/// Teaches the engine's history `sdk_exec`: 44 long runs, the four large long runs, then the 16
/// short ones.
fn teach(engine: &mut Engine, tables: &Tables) {
    let short = [vec![512; 10], vec![2_048; 40]].concat();
    let runs = (0..64).map(|n| match n {
        0..44 => (8, long_run(9_504)),
        44..48 => (8, long_run(10_560)),
        _ => (1, short.clone()),
    });
    for (n, (every, points)) in runs.enumerate() {
        let id = format!("sdk-{n:02}");
        let job = memory_run_at(tables, (&id, "sdk_exec"), (every, &points));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
}

/// The id of the job numbered `n` of `group`.
fn job_id(group: &str, n: usize) -> String {
    format!("{group}-{n}")
}

/// What a walk did: the placements, and the refusal of the host with its offset and correction.
type Walked = (Vec<String>, Option<(Figures, (u64, i128))>);

/// Hosts `a` (whose memory the walk judges by its mean charge) and `b`, the class taught, and the
/// large jobs of the class running on `b`, reporting [`LARGE`] each 1 s before [`NOW_MS`] when
/// `reported`.
struct Farm {
    engine: Engine,
    tables: Tables,
    model: JobRecord,
    /// What a job of the class books flat ([`flat`]).
    flat: u64,
}

impl Farm {
    fn new(reported: bool) -> Self {
        let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a", "b"], BIG);
        teach(&mut engine, &tables);
        let model = queued_of(&tables, "model", "sdk_exec");
        let flat = flat();
        for (n, age_ms) in LARGE_AGES.into_iter().enumerate() {
            let name = job_id("large", n);
            let held = (Some(&model), flat);
            running(&mut engine, ("b", &name), held, Some(age_ms));
        }
        let mut farm = Self {
            engine,
            tables,
            model,
            flat,
        };
        if reported {
            let large: Vec<String> = (0..LARGE_AGES.len()).map(|n| job_id("large", n)).collect();
            farm.report("b", &large, LARGE, NOW_MS - 1_000);
        }
        farm
    }

    /// The jobs `names` report holding `bytes` each, in a beat of `on` heard at `at_ms`.
    fn report(&mut self, on: &str, names: &[String], bytes: u64, at_ms: u64) {
        let memory: BTreeMap<String, u64> = names.iter().map(|n| (n.clone(), bytes)).collect();
        self.engine.jobs_memory_heard(&host(on), &memory, at(at_ms));
    }

    /// Host `a` runs a job of nothing (no class, no memory booked) that started 10 s before the
    /// walk, so its reading saw a job and counts in full: with no job in it, the reading would be
    /// the host's own memory and never raise the sum.
    fn keep_a_job_of_nothing(&mut self) {
        running(&mut self.engine, ("a", "keeper"), (None, 0), Some(10_000));
    }

    /// The queued jobs `new-<from>` to `new-<to - 1>` of the class.
    fn queue(&self, from: usize, to: usize) -> Vec<JobRecord> {
        let id = |n| job_id("new", n);
        (from..to)
            .map(|n| queued_of(&self.tables, &id(n), "sdk_exec"))
            .collect()
    }

    /// Walks `queued` over `a`, its room holding `booked`, at [`NOW_MS`]: the placements and
    /// the `memory-curve` refusal of `a`, with its offset in milliseconds and the correction there.
    fn walk(&mut self, queued: &[JobRecord], booked: &[(&str, Booked)]) -> Walked {
        let open = open_of(&[("a", Some(ROOM))]);
        let decided = walk(&mut self.engine, queued, &open, booked, NOW_MS);
        (
            placed_on(&decided),
            memory_refusal_at(&mut self.engine, "a"),
        )
    }

    /// `a`'s charge as a walk at [`NOW_MS`] that places nothing finds it, its room holding
    /// `booked`.
    fn charge_now(&mut self, booked: &[(&str, Booked)]) -> HostCharge {
        let (placed, _) = self.walk(&[], booked);
        assert!(placed.is_empty());
        charge(&self.engine, "a").unwrap()
    }
}

/// What a job of the class books flat: the memory a walk in mode `off` gives it.
fn flat() -> u64 {
    let (mut off, tables) = world((Curves::Off, naming(&["a"])), &["a"], BIG);
    teach(&mut off, &tables);
    let probe = queued_of(&tables, "probe", "sdk_exec");
    let open = open_of(&[("a", None)]);
    let decided = walk(&mut off, &[probe], &open, &[], NOW_MS);
    memory_of(decided[0].2)
}

/// Asserts the rig: the class books 12,800 MiB flat, as the farm's did, and a new job is tested
/// by its curve from age 0, with no margin and the flat booking capping none of it: 512 MiB for
/// its first 8 s, 4,864 MiB to its 128th (the long runs' mean, above the 4,160 MiB of all 64
/// runs to its 56th second), 9,592 MiB to its 704th and nothing after. Catches a rig whose
/// numbers are not the ones the tests here reason from, and a curve that takes a margin, the
/// flat booking, or the runs that ended as holding 0.
#[test]
fn the_class_is_charged_and_booked_as_on_the_farm() {
    let mut farm = Farm::new(false);
    let flat = farm.flat;
    assert_eq!(flat, 12_800 * MIB);
    assert!(farm.walk(&[], &[]).0.is_empty());
    let fresh = farm.engine.queued_memory(&farm.model, flat, at(NOW_MS));
    let ms = [
        0, 7_999, 8_000, 55_999, 56_000, 127_999, 128_000, 703_999, 704_000,
    ];
    let expected = [
        512, 512, LONG_MIB, LONG_MIB, LONG_MIB, LONG_MIB, TAIL_MIB, TAIL_MIB, 0,
    ];
    assert_eq!(
        ms.map(|ms| fresh.value_at(ms)),
        expected.map(|mib| mib * MIB)
    );
    assert!(TAIL_MIB * MIB < flat && flat < LARGE);
}

/// What a burst of [`BURST`] queued jobs of the class does to `a` in two walks, the first at
/// [`NOW_MS`] beside the reading of [`USED`], the second, with the jobs the first placed started
/// 9 s before it and reporting 512 MiB each (what a compile of the class holds in its first
/// seconds) and `a`'s reading risen by as much, queuing the jobs the first did not place: the jobs
/// each walk placed, and the refusal of each. In the first, `a` runs a job of nothing that the
/// reading saw, so the reading counts in full beside the burst.
type Burst = (Walked, Walked);

/// [`Burst`] for a farm whose large jobs on `b` report holding [`LARGE`] when `reported`.
fn burst(reported: bool) -> Burst {
    let mut farm = Farm::new(reported);
    farm.keep_a_job_of_nothing();
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    let first = farm.walk(&farm.queue(0, BURST), &[]);

    let mut farm = Farm::new(reported);
    let started = first.0.len();
    let (model, flat) = (farm.model.clone(), farm.flat);
    let names: Vec<String> = (0..started).map(|n| job_id("new", n)).collect();
    let booked: Vec<(&str, Booked)> = names
        .iter()
        .map(|name| {
            let held = (Some(&model), flat);
            (
                "a",
                running(&mut farm.engine, ("a", name), held, Some(9_000)),
            )
        })
        .collect();
    farm.report("a", &names, 512 * MIB, NOW_MS - 500);
    let risen = USED + u64::try_from(started).unwrap() * 512 * MIB;
    hear(&mut farm.engine, "a", (2, risen), NOW_MS - 500);
    let second = farm.walk(&farm.queue(started, BURST), &booked);
    (first, second)
}

/// Asserts the burst is tested by its class's curve against jobs charged their curves: the first
/// walk places 22 jobs and refuses the 23rd, `new-22`, at offset 128 000 ms (its 128th second,
/// where the class grows to 9,592 MiB: counted 211,024 MiB, which is 22 times 9,592 MiB with the
/// reading faded out of the sum there, and new 9,592 MiB, so 220,616 MiB is above the 219,119 MiB
/// `a` books; it then holds `a`, so the jobs behind it are not tried there); the second walk, with
/// the 22 started 9 s before and reporting 512 MiB each, places none and refuses `new-22` at its
/// first point, at offset 0: a report below a job's curve leaves the curve, so each of the 22 is
/// charged its 4,864 MiB (the curve at 9 s old) and not the 512 MiB it reports, 107,008 MiB, and
/// the reading, risen by the 22 reports (netted of them) leaves the host term at the 145,781 MiB
/// the reading showed beyond the jobs, which is the whole correction there, so 252,789 MiB is
/// counted, and with the 512 MiB of the new job's first point is above the 219,119 MiB `a` books.
/// The large jobs of the class on `b`, reporting 16 GiB, change none of it: no class-mate raises
/// another job. Catches a class floor or a margin kept in the sum, the short runs that had ended
/// counted as 0 beside the long runs still running (30 placed, which count 287,760 MiB once past
/// the short runs' end), a job charged what a class-mate on another host reports, a report below
/// the curve that lowers the term (157,045 MiB counted at offset 0, and `new-22` refused at its
/// 128th second as in the first walk), and a reading netted of figures its jobs do not hold.
#[test]
fn a_burst_beside_jobs_that_outgrew_their_class_is_tested_by_the_class_s_curve() {
    let (first, second) = burst(true);
    let placed: Vec<String> = (0..TAKEN)
        .map(|n| format!("{}@a", job_id("new", n)))
        .collect();
    let counted = u64::try_from(TAKEN).unwrap() * TAIL_MIB * MIB;
    let figures = (job_id("new", TAKEN), counted, TAIL_MIB * MIB, ROOM);
    let found = Some((figures, (128_000, 0)));
    assert_eq!(first, (placed, found));
    assert_eq!(counted, 211_024 * MIB);
    assert!(counted + TAIL_MIB * MIB > ROOM);
    assert!(counted + LONG_MIB * MIB <= ROOM);
    let counted = (107_008 + 145_781) * MIB;
    let figures = (job_id("new", TAKEN), counted, 512 * MIB, ROOM);
    assert_eq!(second, (Vec::new(), Some((figures, (0, i128::from(USED))))));
    assert!(counted + 512 * MIB > ROOM);
}

/// Asserts the burst with no report from `b` is charged the same figures as the burst with the
/// large jobs reporting: the class's curve decides it, whatever a class-mate on another host
/// holds. Catches a sum that reads reports from jobs of other hosts.
#[test]
fn a_burst_is_charged_alike_whether_or_not_class_mates_elsewhere_report() {
    assert_eq!(burst(false), burst(true));
}

/// Asserts the sum the burst leaves on `a`: the 22 jobs, each counted by its curve from age 0
/// whatever the reading, so at each offset the jobs alone hold 22 times what every run held
/// (512 MiB for 8 s), what the long runs held (4,864 MiB to 128 s, the mean of all 64 runs to
/// 56 s being below it) and their 9,592 MiB to the 704th second, and nothing after; and the
/// reading's 145,781 MiB (`a` runs a job of nothing that the reading saw, so it counts in full)
/// is the host term beside them, 145,781 MiB at offset 0 and none from 62 s. Catches a
/// placement counted by any curve but the class's, the runs' later peak charged from the first
/// second (9,592 MiB at offset 0), a long run's growth averaged with the short runs (4,160 MiB
/// to 56 s), and a sum that drops a placement's curve.
#[test]
fn the_jobs_of_the_burst_are_placed_each_charged_its_curve_from_age_0() {
    let mut farm = Farm::new(true);
    farm.keep_a_job_of_nothing();
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    let (placed, refused) = farm.walk(&farm.queue(0, BURST), &[]);
    assert_eq!(placed.len(), TAKEN);
    assert!(refused.is_some());
    let held = charge(&farm.engine, "a").unwrap();
    let ms = [
        0, 7_999, 8_000, 55_999, 56_000, 127_999, 128_000, 703_999, 704_000,
    ];
    let jobs = ms.map(|ms| held.total_at(ms) - u64::try_from(held.correction_at(ms)).unwrap());
    let many = u64::try_from(TAKEN).unwrap();
    let expected = [
        512, 512, LONG_MIB, LONG_MIB, LONG_MIB, LONG_MIB, TAIL_MIB, TAIL_MIB, 0,
    ];
    assert_eq!(jobs, expected.map(|mib| many * mib * MIB));
    assert_eq!(held.total_at(0), many * 512 * MIB + USED);
    assert_eq!(held.correction_at(62_000), 0);
    assert!(held.peak().total <= ROOM);
}

/// The term of the job `one`, `age_ms` old (`None`: placed and not started), on `a` at each of
/// `offsets_ms` ahead, when it reports `report` bytes (a beat of `a` 1 s before the walk), beside
/// the large jobs on `b`.
fn charged_at(age_ms: Option<u64>, report: Option<u64>, offsets_ms: &[u64]) -> Vec<u64> {
    let mut farm = Farm::new(true);
    let (model, flat) = (farm.model.clone(), farm.flat);
    let booked = running(&mut farm.engine, ("a", "one"), (Some(&model), flat), age_ms);
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    if let Some(bytes) = report {
        farm.report("a", &["one".to_owned()], bytes, NOW_MS - 1_000);
    }
    let held = farm.charge_now(&[("a", booked)]);
    let job = JobId::parse("one").unwrap();
    offsets_ms
        .iter()
        .map(|ms| held.job_at(&job, *ms).unwrap())
        .collect()
}

/// Asserts a young job's term is the larger of its report and its class's curve until the curve
/// ends: a job 8 s old (the curve is 4,864 MiB for 120 s, 9,592 MiB for 576 s, nothing after)
/// reporting 16 GiB is 16 GiB at every offset to the 695,999 ms and 0 from 696,000 ms; reporting 8
/// GiB (8,192 MiB) it is 8,192 MiB to 119,999 ms, then the curve's 9,592 MiB, which is above it,
/// to 695,999 ms and 0 after; reporting 1 GiB, below the curve, it is the curve. Catches a report
/// faded away over 62 s, a report added to the curve (16 GiB and 4,864 MiB), a report that lowers
/// the term below the curve, and a report held past the curve's end.
#[test]
fn a_young_job_that_outgrew_its_class_is_the_larger_of_its_report_and_its_curve() {
    let ms = [0, 20_000, 62_000, 119_999, 120_000, 695_999, 696_000];
    let long = LONG_MIB * MIB;
    let tail = TAIL_MIB * MIB;
    let young = charged_at(Some(8_000), Some(LARGE), &ms);
    assert_eq!(young, [LARGE, LARGE, LARGE, LARGE, LARGE, LARGE, 0]);
    let between = charged_at(Some(8_000), Some(8 * GIB), &ms);
    let held = 8 * GIB;
    assert_eq!(between, [held, held, held, held, tail, tail, 0]);
    let small = charged_at(Some(8_000), Some(GIB), &ms);
    assert_eq!(small, [long, long, long, long, tail, tail, 0]);
}

/// Asserts a job in its tail is the larger of its report and the curve of the runs that reached its
/// age, to the curve's end: a job 200 s old reporting 16 GiB is 16 GiB to the 503,999 ms (the 504th
/// second is where the long runs end) and nothing from 504,000 ms; reporting 1 GiB, below the
/// long runs' 9,592 MiB, it is 9,592 MiB, not 1 GiB, at every offset to the same end. Catches a
/// report that lifts a job only at age 0 or fades away, a report that lowers a job below its curve,
/// a curve held to the flat booking, and a figure that ends too early or too late.
#[test]
fn a_job_in_its_tail_is_its_report_or_its_curve_whichever_is_larger_to_the_curve_s_end() {
    let ms = [0, 20_000, 62_000, 503_999, 504_000];
    let peak = PEAK_MIB * MIB;
    let old = charged_at(Some(200_000), Some(LARGE), &ms);
    assert_eq!(old, [LARGE, LARGE, LARGE, LARGE, 0]);
    let small = charged_at(Some(200_000), Some(GIB), &ms);
    assert_eq!(small, [peak, peak, peak, peak, 0]);
}

/// Asserts a job that has outlived every kept run of its class is the larger of its report and its
/// class's flat figure (the mean of its last 32 peaks, 5,908 MiB: 12 runs of 9,504, four of 10,560
/// and 16 of 2,048 MiB, not the 12,800 MiB it books) for as long as it runs: reporting 16 GiB it is
/// 16 GiB at every offset, at 62 s and after as at 0; reporting 1 GiB, or nothing, it is 5,908 MiB.
/// Catches an outlived job whose report fades to its flat figure after 62 s, charged nothing, its
/// booking, or a report that stops where its class's runs stopped.
#[test]
fn a_job_that_outlived_every_run_is_the_larger_of_its_report_and_its_flat_figure_for_life() {
    let ms = [0, 20_000, 61_999, 62_000, 1 << 40];
    let flat = 5_908 * MIB;
    assert_eq!(charged_at(Some(710_000), Some(LARGE), &ms), [LARGE; 5]);
    assert_eq!(charged_at(Some(710_000), Some(GIB), &ms), [flat; 5]);
    assert_eq!(charged_at(Some(710_000), None, &ms), [flat; 5]);
}

/// Asserts a class-mate's report raises no other job: two jobs 200 s old on `a`, one reporting
/// 16 GiB and one reporting nothing, are 16,384 MiB now and 9,592 MiB (its class's curve) from the
/// same age; the first is 16,384 MiB to its 504th second and nothing after, the second 9,592 MiB
/// to the same end. Catches a class floor that raises every job of a class to its largest live
/// report.
#[test]
fn a_class_mate_that_reports_more_raises_no_other_job() {
    let mut farm = Farm::new(true);
    let (model, flat) = (farm.model.clone(), farm.flat);
    let booked: Vec<(&str, Booked)> = ["one", "two"]
        .into_iter()
        .map(|name| {
            let held = (Some(&model), flat);
            (
                "a",
                running(&mut farm.engine, ("a", name), held, Some(200_000)),
            )
        })
        .collect();
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    farm.report("a", &["two".to_owned()], LARGE, NOW_MS - 1_000);
    let held = farm.charge_now(&booked);
    let at = |name: &str, ms: u64| held.job_at(&JobId::parse(name).unwrap(), ms).unwrap();
    assert_eq!(at("two", 0), LARGE);
    assert_eq!(at("two", 503_999), LARGE);
    assert_eq!(at("two", 504_000), 0);
    assert_eq!(at("one", 0), PEAK_MIB * MIB);
    assert_eq!(at("one", 503_999), PEAK_MIB * MIB);
    assert_eq!(at("one", 504_000), 0);
}
