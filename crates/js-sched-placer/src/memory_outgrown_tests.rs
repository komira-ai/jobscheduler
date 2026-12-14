//! A class whose live jobs outgrow everything its ended runs taught it, under
//! `--placement-curves on` (`memory_room`), on hosts charged by the mean memory charge
//! (`docs/design/memory-host-charge.md`, sections 1 and 6): a job's charge is its class's mean row
//! by run, and a job that reports holding more than that row is charged its report, carried
//! ahead by the share of the class's runs still running. No class-mate raises another job, and no
//! margin or flat booking caps or lifts anything.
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
//! So a new job of the class is charged its mean row from age 0, the mean by run with the runs
//! that had ended counting 0: 512 MiB at slot 0, 4,160 MiB over its 10th to 48th second,
//! 3,648 MiB (48 runs of 64 at 4,864 MiB) from its 50th to its 128th, and 7,194 MiB
//! ((44 x 9,504 + 4 x 10,560) / 64) from its 128th second to its 704th, and it books 12,800 MiB
//! flat. A job of 200 s that reports 16 GiB is charged that 16 GiB for as long as the 48 long
//! runs ran, and its class's 9,592 MiB mean beside a smaller report. Three jobs of the large
//! group run on host `b`, 364 to 390 s old, and report holding 16 GiB each. Host `a` books
//! 219,119 MiB and its reading shows 145,781 MiB in use, and its agent reports a 64 GiB swap
//! file and zswap on, as the rig's capped hosts do.
//!
//! The figures here are the mean charge's, not those of the charge this file first modelled. That
//! charge raised every job of the class to what its live class-mates reported (16 GiB for the
//! burst, so four were placed and the fifth refused) and charged the rest the class's 90th
//! percentile with a margin; the class floor and the margins are deleted, and swap and zswap take
//! what the jobs then hold beyond the mean. So the burst of this file is placed by its class's
//! mean row, ten jobs where four were, and the report of a job raises that job alone.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobRecord};
use js_sizing::{MEMORY_SLOTS, TAIL_SLOT};

use super::super::Engine;
use super::HostCharge;
use super::tests::{
    Figures, charge, hear, memory_of, memory_refusal, naming, open_of, placed_on, running, walk,
    world,
};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes};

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

/// How many jobs of the class the burst queues: one more than `a` takes.
const BURST: usize = 11;

/// What a new job of the class is charged from its 128th second to its 704th: 7,194 MiB.
const TAIL_MIB: u64 = 7_194;

/// A row of charges in bytes from `parts`, each a run of slots and the MiB charged at them.
fn row(parts: &[(usize, u64)]) -> Vec<u64> {
    let slots = parts.iter().flat_map(|(n, mib)| vec![mib * MIB; *n]);
    slots.collect()
}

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

    /// The queued jobs `new-<from>` to `new-<to - 1>` of the class.
    fn queue(&self, from: usize, to: usize) -> Vec<JobRecord> {
        let id = |n| job_id("new", n);
        (from..to)
            .map(|n| queued_of(&self.tables, &id(n), "sdk_exec"))
            .collect()
    }

    /// Walks `queued` over `a`, its room holding `booked`, at [`NOW_MS`]: the placements and
    /// the `memory-curve` refusal of `a`.
    fn walk(
        &mut self,
        queued: &[JobRecord],
        booked: &[(&str, Booked)],
    ) -> (Vec<String>, Option<Figures>) {
        let open = open_of(&[("a", Some(ROOM))]);
        let decided = walk(&mut self.engine, queued, &open, booked, NOW_MS);
        (placed_on(&decided), memory_refusal(&mut self.engine, "a"))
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

/// Asserts the rig: the class books 12,800 MiB flat, as the farm's did, and a new job is charged
/// its mean row from age 0, with no margin and the flat booking capping none of it: 512 MiB at
/// slot 0, 3,776 MiB at slot 4 (its 8th second, where the long runs have grown and the short ones
/// not yet), 4,160 MiB at slot 5, 3,648 MiB at slot 32 (64 s, past the short runs' end), 7,194
/// MiB at its tail slot and through the slot of its 704th second, and nothing from the slot after
/// the longest run ended. Catches a rig whose numbers are not the ones the tests here reason from,
/// and a mean row that takes a margin, the flat booking or the runs that ended as holding
/// something.
#[test]
fn the_class_is_charged_and_booked_as_on_the_farm() {
    let mut farm = Farm::new(false);
    let flat = farm.flat;
    assert_eq!(flat, 12_800 * MIB);
    let keys = JobSizes::mean_keys_of(&farm.model);
    let fresh = farm.engine.mean_row_of(&keys, (0, None), flat, at(NOW_MS));
    assert_eq!(fresh.len(), MEMORY_SLOTS);
    assert_eq!(fresh[0], 512 * MIB);
    assert_eq!(fresh[4], 3_776 * MIB);
    assert_eq!(fresh[5], 4_160 * MIB);
    assert_eq!(fresh[32], 3_648 * MIB);
    assert_eq!(fresh[TAIL_SLOT], TAIL_MIB * MIB);
    assert_eq!(fresh[TAIL_SLOT + 17], TAIL_MIB * MIB);
    assert_eq!(fresh[TAIL_SLOT + 18], 0);
    assert!(TAIL_MIB * MIB < flat && flat < LARGE);
}

/// What a burst of [`BURST`] queued jobs of the class does to `a` in two walks, the first at
/// [`NOW_MS`] beside the reading of [`USED`], the second, with the jobs the first placed started
/// 9 s before it and reporting 512 MiB each (what a compile of the class holds in its first
/// seconds) and `a`'s reading risen by as much, queuing the jobs the first did not place: the jobs
/// each walk placed, and the refusal of each.
type Burst = (
    (Vec<String>, Option<Figures>),
    (Vec<String>, Option<Figures>),
);

/// [`Burst`] for a farm whose large jobs on `b` report holding [`LARGE`] when `reported`.
fn burst(reported: bool) -> Burst {
    let mut farm = Farm::new(reported);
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

/// Asserts the burst is placed by its class's mean row: the first walk places ten jobs (145,781
/// MiB and ten times 7,194 MiB is 217,721 MiB, within the 219,119 MiB `a` books) and refuses the
/// eleventh at its tail slot (counted 217,721 MiB, new 7,194 MiB); the second walk, with the ten
/// started 9 s before and reporting 512 MiB each, places none: the reading is netted of the 512 MiB
/// each holds, the ten are charged their mean row from their age, 7,194 MiB from the 60th slot
/// ahead (the 120th second from now, the 129th of their age), and the eleventh, charged 3,648 MiB
/// there, is refused at that slot (counted 217,721 MiB, new 3,648 MiB). The large jobs of the
/// class on `b`, reporting 16 GiB, change none of it: no class-mate raises another job. Before,
/// a class floor raised each job to the 16 GiB its class-mates held and the first walk placed four.
/// Catches a class floor or a margin kept in the charge, a job charged what a class-mate on
/// another host reports, and a reading netted of charges its jobs do not hold.
#[test]
fn a_burst_beside_jobs_that_outgrew_their_class_is_charged_the_class_s_mean_row() {
    let ((first, first_refused), (second, second_refused)) = burst(true);
    let placed: Vec<String> = (0..10).map(|n| format!("{}@a", job_id("new", n))).collect();
    assert_eq!(first, placed);
    let counted = USED + 10 * TAIL_MIB * MIB;
    assert_eq!(counted, 217_721 * MIB);
    let figures = (job_id("new", 10), counted, TAIL_MIB * MIB, ROOM);
    assert_eq!(first_refused, Some(figures));
    assert!(second.is_empty(), "{second:?}");
    let figures = (job_id("new", 10), counted, 3_648 * MIB, ROOM);
    assert_eq!(second_refused, Some(figures));
}

/// Asserts the burst with no report from `b` is charged the same figures as the burst with the
/// large jobs reporting: the class's mean row decides it, whatever a class-mate on another host
/// holds. Catches a charge that reads reports from jobs of other hosts.
#[test]
fn a_burst_is_charged_alike_whether_or_not_class_mates_elsewhere_report() {
    assert_eq!(burst(false), burst(true));
}

/// Asserts a burst that fits is placed whole and leaves `a` charged the mean row ten times: 512
/// MiB each at slot 0, 3,648 MiB at slot 32 and 7,194 MiB at its tail slot, beside the reading. The
/// charge keeps no class floor: the 16 GiB the large jobs hold does not raise it. Catches a
/// placement counted by any row but the class's mean, and a host charge that drops a placement's
/// row.
#[test]
fn ten_jobs_of_the_class_are_charged_ten_times_its_mean_row() {
    let mut farm = Farm::new(true);
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    let (placed, refused) = farm.walk(&farm.queue(0, BURST - 1), &[]);
    let all: Vec<String> = (0..BURST - 1)
        .map(|n| format!("{}@a", job_id("new", n)))
        .collect();
    assert_eq!(placed, all);
    assert_eq!(refused, None);
    let held = charge(&farm.engine, "a").unwrap();
    let ten = |mib: u64| USED + 10 * mib * MIB;
    assert_eq!(held.held_at(0), ten(512));
    assert_eq!(held.held_at(32), ten(3_648));
    assert_eq!(held.held_at(TAIL_SLOT), ten(TAIL_MIB));
    assert!(ten(TAIL_MIB) <= ROOM);
}

/// `a`'s charge of its jobs with one job of the class `age_ms` old (`None`: placed and not
/// started) on it, reporting `report` bytes when given (a beat of `a` 1 s before the walk), beside
/// the large jobs on `b`: its charge at each slot ahead.
fn charged_at(age_ms: Option<u64>, report: Option<u64>) -> Vec<u64> {
    let mut farm = Farm::new(true);
    let (model, flat) = (farm.model.clone(), farm.flat);
    let booked = running(&mut farm.engine, ("a", "one"), (Some(&model), flat), age_ms);
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    if let Some(bytes) = report {
        farm.report("a", &["one".to_owned()], bytes, NOW_MS - 1_000);
    }
    farm.charge_now(&[("a", booked)]).jobs
}

/// Asserts a young job that reports more than its class's mean row is charged its report carried
/// by the share of runs still running: a job 10 s old reporting 16 GiB is charged 16 GiB for the
/// 20 slots ahead over which all 64 runs run (to the short runs' 50th second), 12,288 MiB
/// (16 GiB by 48 runs of 64) while the 48 long runs run, to the slot of their 704th second, and
/// nothing after. Catches a report carried at every slot, as if the job outlived its class's
/// runs, and one dropped for the class's mean row.
#[test]
fn a_young_job_that_outgrew_its_class_is_charged_its_report_by_the_share_still_running() {
    let young = charged_at(Some(10_000), Some(LARGE));
    assert_eq!(young.len(), MEMORY_SLOTS);
    assert_eq!(young, row(&[(20, 16_384), (62, 12_288), (38, 0)]));
}

/// Asserts a job in its tail that reports more than its class's mean row is charged its report
/// while the long runs ran: a job 200 s old reporting 16 GiB is charged 16 GiB at each of the 76
/// slots ahead before the slot of its 704th second of age passes, and nothing at the 44 after;
/// the 1 GiB it reports beside a mean of 9,592 MiB (44 x 9,504 + 4 x 10,560, over 48
/// runs) changes nothing: it is charged the mean at 75 slots, 4,796 MiB at the 76th (half of its
/// span past the longest run's end) and nothing after. Catches a report that lifts a job only at
/// age 0, a mean row held to the flat booking, and a share that ends too early or too late.
#[test]
fn a_job_in_its_tail_is_charged_its_report_while_the_runs_that_reached_its_age_ran() {
    let old = charged_at(Some(200_000), Some(LARGE));
    assert_eq!(old, row(&[(76, 16_384), (44, 0)]));
    let small = charged_at(Some(200_000), Some(GIB));
    assert_eq!(small, row(&[(75, 9_592), (1, 4_796), (44, 0)]));
}

/// Asserts a job that has outlived every kept run of its class is charged what it reports at every
/// slot ahead, and its class's flat figure (the mean of its last 32 peaks, 5,908 MiB: 12 runs of
/// 9,504, four of 10,560 and 16 of 2,048 MiB, not the 12,800 MiB it books) at every slot when it
/// reports nothing. Catches an outlived job charged nothing, its booking, or a report that stops
/// where its class's runs stopped.
#[test]
fn a_job_that_outlived_every_run_is_charged_its_report_or_its_flat_figure_at_every_slot() {
    assert_eq!(
        charged_at(Some(710_000), Some(LARGE)),
        vec![LARGE; MEMORY_SLOTS]
    );
    assert_eq!(
        charged_at(Some(710_000), None),
        vec![5_908 * MIB; MEMORY_SLOTS]
    );
}

/// Asserts a class-mate's report raises no other job: two jobs 200 s old on `a`, one reporting
/// 16 GiB and one reporting nothing, are charged 16,384 MiB and 9,592 MiB (its class's mean row)
/// at the slots ahead: 25,976 MiB between them at each of the first 75 slots, 21,180 MiB (4,796
/// plus 16,384) at the 76th and nothing after. Catches a class floor that raises every job of a
/// class to its largest live report.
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
    let held = farm.charge_now(&booked).jobs;
    let both = row(&[(75, 25_976), (1, 21_180), (44, 0)]);
    assert_eq!(held, both);
}
