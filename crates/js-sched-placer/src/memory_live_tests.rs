//! What a running job's report of the memory it holds now does to the mean memory charge under
//! `--placement-curves on` (`memory_mean`): a live job is charged, at each slot ahead, the larger
//! of its class's remaining row (what its runs still running at each age held there) and its
//! report carried by the share of the class's runs still running there, and the host's reading is
//! netted of what its jobs report holding (at most their mean row now). Every walk is a whole
//! walk over open hosts at a farm time the test sets, as the memory charge's own tests make it.
//!
//! One class, `grows`, is taught 24 runs of 300 s, a point every 4 s: each holds 2 GiB for its
//! first 128 s and 7.5 GiB from there to its end, and two of them (the oldest) also hold 39 GiB
//! from their 8th second to their 24th. So its flat booking is 47 GiB, a new job is tested by
//! 2 GiB at its first slot and 7.5 GiB at each of the six tail slots from 128 s (to 320 s), and a
//! job 200 s old is charged 7.5 GiB (the remaining row, whatever the weights: every run holds
//! 7.5 GiB from there to its end) at each of the 60 slots ahead that reach an age within its runs'
//! last span (to 320 s), and nothing after. The host `a` books 226 GiB and its reading, heard 1 s
//! before each walk, shows its seven running jobs holding 210 GiB.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId, JobRecord};
use js_sched::RefusalKind;
use js_sizing::MEMORY_SLOTS;
use js_types::{HostId, ManualClock, Timestamp};

use super::super::Engine;
use super::HostCharge;
use super::tests::{
    Figures, charge, hear, memory_of, memory_refusal, naming, open_of, placed_on, running, walk,
    world,
};
use crate::engine::Settings;
use crate::engine::rig::{Tables, at, host};
use crate::place::SchedPlacer;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes};
use js_registry::Placer;

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests, so the
/// scheduler holds every live job it is handed.
const BIG: u64 = 1_024 * GIB;

/// The memory the room holds host `a` to: its schedulable memory.
const ROOM: u64 = 226 * GIB;

/// What a job of `grows` books flat: 39 GiB with the margin (`1.2 x + 128 MiB`), rounded up to
/// 256 MiB.
const FLAT: u64 = 47 * GIB;

/// What the remaining row of `grows` charges a job 200 s old at each slot its runs reach: the
/// 7.5 GiB every run holds from there to its end, with no margin.
const MEAN: u64 = 7_680 * MIB;

/// What the mean row of `grows` tests a new job by at its first slot: the 2 GiB every run holds
/// there.
const LOW: u64 = 2 * GIB;

/// What the host's reading shows in use.
const USED: u64 = 210 * GIB;

/// How many jobs of `grows` run on `a`.
const LIVE: usize = 7;

/// The slots ahead a job of `grows` 200 s old is charged at: those that reach an age within its
/// runs (to 320 s).
const REACHED: usize = 60;

/// The series of a run of `grows`, a point every 4 s over 300 s: 2 GiB to 128 s and 7.5 GiB
/// after, with 39 GiB from its 8th second to its 24th when `large`.
fn grown(large: bool) -> Vec<u32> {
    let mut points = [vec![2_048; 32], vec![7_680; 43]].concat();
    if large {
        points[2..6].fill(39_936);
    }
    points
}

/// Teaches the engine's history `grows`: the two large runs first, then 22 others.
fn teach(engine: &mut Engine, tables: &Tables) {
    for at in 0..24 {
        let id = format!("grows-{at:02}");
        let job = memory_run_at(tables, (&id, "grows"), (4, &grown(at < 2)));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
}

/// The id of the live job numbered `n`: `run-<n>`.
fn job_id(n: usize) -> String {
    format!("run-{n}")
}

/// A charge of `held` at each of the [`REACHED`] slots ahead and nothing after.
fn ahead(held: u64) -> Vec<u64> {
    [vec![held; REACHED], vec![0; MEMORY_SLOTS - REACHED]].concat()
}

/// Host `a`, running [`LIVE`] jobs of `grows` `age_ms` old that book [`FLAT`], heard 1 s
/// before the walk to hold [`USED`], with the engine and the class's model job.
struct Farm {
    engine: Engine,
    tables: Tables,
    booked: Vec<(&'static str, Booked)>,
    model: JobRecord,
}

impl Farm {
    fn new(age_ms: Option<u64>) -> Self {
        let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
        teach(&mut engine, &tables);
        let model = queued_of(&tables, "model", "grows");
        let booked = (1..=LIVE)
            .map(|n| {
                let held = (Some(&model), FLAT);
                ("a", running(&mut engine, ("a", &job_id(n)), held, age_ms))
            })
            .collect();
        hear(&mut engine, "a", (1, USED), NOW_MS - 1_000);
        Self {
            engine,
            tables,
            booked,
            model,
        }
    }

    /// The jobs `numbers` report holding `bytes` each, in a beat of `on` heard at `at_ms`.
    fn report(&mut self, on: &str, numbers: &[usize], (bytes, at_ms): (u64, u64)) {
        let memory: BTreeMap<String, u64> = numbers.iter().map(|n| (job_id(*n), bytes)).collect();
        self.engine.jobs_memory_heard(&host(on), &memory, at(at_ms));
    }

    /// Walks the queued job `eighth` of `grows` over `a` at [`NOW_MS`]: where it was placed, and
    /// the `memory-curve` refusal of `a` the walk booked.
    fn walk(&mut self) -> (Vec<String>, Option<Figures>) {
        let (placed, refused, _) = self.walk_booking();
        (placed, refused)
    }

    /// [`Farm::walk`], with the memory each placement books.
    fn walk_booking(&mut self) -> (Vec<String>, Option<Figures>, Vec<u64>) {
        let eighth = queued_of(&self.tables, "eighth", "grows");
        let open = open_of(&[("a", Some(ROOM))]);
        let decided = walk(&mut self.engine, &[eighth], &open, &self.booked, NOW_MS);
        let refused = memory_refusal(&mut self.engine, "a");
        let booked = decided.iter().map(|(_, _, booked)| memory_of(*booked));
        (placed_on(&decided), refused, booked.collect())
    }

    /// `a`'s charge as a walk at [`NOW_MS`] that places nothing finds it.
    fn charge_now(&mut self) -> HostCharge {
        let open = open_of(&[("a", Some(ROOM))]);
        let decided = walk(&mut self.engine, &[], &open, &self.booked, NOW_MS);
        assert!(decided.is_empty());
        charge(&self.engine, "a").unwrap()
    }

    /// What `a`'s live jobs are charged at slot 0, as [`Farm::charge_now`] finds it.
    fn charged(&mut self) -> u64 {
        self.charge_now().jobs[0]
    }
}

/// Asserts the rig: with no job reporting what it holds, the seven live jobs 200 s old are
/// charged 7.5 GiB each (their remaining row) at the 60 slots ahead their runs reach and nothing
/// after, the
/// reading's 210 GiB is netted of those charges (157.5 GiB beyond them, so the host is charged 210 GiB at
/// slot 0), a new job of the class is tested by 2 GiB at each start slot from the 14th on, 2 GiB at
/// its first, 7.5 GiB at each of its six tail slots and nothing after, and an eighth is placed on
/// `a` booking its 47 GiB flat. Catches a rig whose numbers are not the ones the other tests here
/// reason from, and a mean row that carries a margin or the largest of the ages a slot covers.
#[test]
fn with_no_report_the_eighth_is_placed_beside_seven_charged_their_remaining_row() {
    let mut farm = Farm::new(Some(200_000));
    let charged = farm.charge_now();
    assert_eq!(charged.jobs, ahead(7 * MEAN));
    assert_eq!(charged.residual, USED - 7 * MEAN);
    assert_eq!(charged.held_at(0), USED);
    let keys = JobSizes::mean_keys_of(&farm.model);
    let fresh = farm.engine.mean_row_of(&keys, (0, None), FLAT, at(NOW_MS));
    assert_eq!(fresh[0], LOW);
    assert!(fresh[14..64].iter().all(|slot| *slot == LOW));
    assert_eq!(fresh[64..70], [MEAN; 6]);
    assert!(fresh[70..].iter().all(|slot| *slot == 0));
    let (placed, refused, booked) = farm.walk_booking();
    assert_eq!((placed, refused), (vec!["eighth@a".to_owned()], None));
    assert_eq!(booked, [FLAT]);
}

/// Asserts a report above the remaining row is carried only as far as the class's runs run: seven
/// live jobs of `grows` 200 s old each report 30 GiB, far past the 7.5 GiB their class's runs held.
/// Each is then charged 30 GiB at each of the 60 slots ahead its class's runs reach and nothing
/// after (no run of the class is still running at the 61st slot, 320 s on), the reading's 210 GiB
/// leaves nothing beyond them, and the eighth, charged 2 GiB at its first slot beside the 210 GiB
/// and 7.5 GiB at its tail slots, which come after the seven's charges end, is placed. Catches a
/// report carried at every slot ahead once the runs it is judged by have ended, and a charge that
/// leaves the reading's residual beyond what the jobs report.
#[test]
fn a_report_above_the_remaining_row_is_carried_only_while_the_class_s_runs_run() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1, 2, 3, 4, 5, 6, 7], (30 * GIB, NOW_MS - 1_000));
    let charged = farm.charge_now();
    assert_eq!(charged.jobs, ahead(210 * GIB));
    assert_eq!(charged.residual, 0);
    let (placed, refused) = farm.walk();
    assert_eq!((placed, refused), (vec!["eighth@a".to_owned()], None));
}

/// Asserts the placement a host's reading without its reclaimable slab gives, the reading the
/// agent sends since it stopped counting that slab as held: the seven jobs hold 202 GiB beside
/// 23 GiB of reclaimable slab. Read with the slab, 225 GiB, the host is charged 225 GiB at slot 0
/// and the eighth, whose 2 GiB at its first slot does not fit beside it, is refused as
/// `memory-curve`, with 225 GiB counted, 2 GiB its own and the limit 226; read without it,
/// 202 GiB, the host is charged 202 GiB and the eighth, which fits in the 24 GiB between them, is
/// placed there. Catches a residual that keeps a reading's old figure once a lower one is heard,
/// so room the kernel takes back from the slab is never given out.
#[test]
fn a_reading_without_reclaimable_slab_places_the_job_that_fits_in_it() {
    let walked = |used: u64| {
        let mut farm = Farm::new(Some(200_000));
        hear(&mut farm.engine, "a", (2, used), NOW_MS - 500);
        let charged = farm.charge_now();
        let (placed, refused) = farm.walk();
        (charged.held_at(0), placed, refused)
    };
    let figures = ("eighth".to_owned(), 225 * GIB, LOW, ROOM);
    assert_eq!(walked(225 * GIB), (225 * GIB, Vec::new(), Some(figures)));
    let placed = vec!["eighth@a".to_owned()];
    assert_eq!(walked(202 * GIB), (202 * GIB, placed, None));
}

/// Asserts reports below the remaining row lower no charge but net the reading of what the jobs
/// hold: seven jobs that report 5 GiB each are charged the remaining row's 7.5 GiB at the 60 slots
/// ahead their runs reach, and the host's reading of 210 GiB is netted of the 35 GiB they hold,
/// not of their 52.5 GiB of charges: 175 GiB beyond them, carried to every slot. The host is
/// charged 227.5 GiB at slot 0, over the 226 it books once the eighth's 2 GiB is added, and the
/// eighth is refused at slot 0 with 227.5 GiB counted. Without reports the reading is netted of the
/// charges and the eighth is placed (the rig's test). Catches a report that lowers a job's charge
/// below its remaining row, and a reading netted of charges its jobs do not hold.
#[test]
fn reports_below_the_remaining_row_lower_no_charge_and_net_the_reading_of_what_is_held() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1, 2, 3, 4, 5, 6, 7], (5 * GIB, NOW_MS - 1_000));
    let (placed, refused) = farm.walk();
    assert!(placed.is_empty(), "{placed:?}");
    let counted = USED - 35 * GIB + 7 * MEAN;
    assert_eq!(counted, 227 * GIB + GIB / 2);
    let figures = ("eighth".to_owned(), counted, LOW, ROOM);
    assert_eq!(refused, Some(figures));
    let charged = farm.charge_now();
    assert_eq!(charged.jobs, ahead(7 * MEAN));
    assert_eq!(charged.residual, USED - 35 * GIB);
}

/// Asserts a job's report nets the reading of no more than the job is charged now: a job that
/// named 3 GiB, 200 s old beside the seven, reports 5 GiB and is charged its 3 GiB at every slot
/// (a named memory has no class to carry a report), and the reading's 210 GiB is netted of 3 GiB
/// for it and 7.5 GiB each for the seven (no report): 154.5 GiB beyond them. Catches a report
/// netted at its full figure when the job's charge is lower, which hides 2 GiB of what the host
/// holds beyond its jobs' charges.
#[test]
fn a_report_nets_the_reading_of_no_more_than_the_job_s_charge_now() {
    let mut farm = Farm::new(Some(200_000));
    let named = running(
        &mut farm.engine,
        ("a", "run-8"),
        (None, 3 * GIB),
        Some(200_000),
    );
    farm.booked.push(("a", named));
    farm.report("a", &[8], (5 * GIB, NOW_MS - 1_000));
    let charged = farm.charge_now();
    assert_eq!(charged.jobs[0], 7 * MEAN + 3 * GIB);
    assert_eq!(charged.jobs[MEMORY_SLOTS - 1], 3 * GIB);
    assert_eq!(charged.residual, USED - 7 * MEAN - 3 * GIB);
}

/// Asserts what a `memory-curve` refusal says filled the charge when the jobs' reports and their
/// remaining rows set it: of the seven jobs of `grows` 200 s old, five report 5 GiB, `run-6`
/// reports 30 GiB and `run-7` nothing, and the reading is 215 GiB. Each of the seven is charged by
/// what set it at slot 0: the five and `run-7` their remaining row's 7.5 GiB (`by=curve`), `run-6`
/// its report (`by=held`, 30 GiB): 75 GiB of jobs. The reading's 215 GiB less what the jobs it saw
/// hold (5 x 5, 30, and `run-7`'s charge now, 7.5: 62.5 GiB) is a residual of 152.5 GiB, so the
/// eighth is refused at slot 0 with 227.5 GiB counted, and the terms name it: the jobs 75 GiB,
/// the residual 152.5 GiB, six of seven reporting 55 GiB held and charged 12.5 GiB beyond it, the
/// five charged the most (`run-6`, then a tie of 7.5 GiB, by id) and one class of seven jobs.
/// Catches terms that hide a charge a report set behind the remaining row, a reading's residual not
/// named, and a report counted for a job with none.
#[test]
fn a_memory_curve_refusal_names_the_reports_and_remaining_rows_behind_the_charge() {
    let mut farm = Farm::new(Some(200_000));
    hear(&mut farm.engine, "a", (2, 215 * GIB), NOW_MS - 500);
    let mut memory: BTreeMap<String, u64> = (1..=5).map(|n| (job_id(n), 5 * GIB)).collect();
    memory.insert(job_id(6), 30 * GIB);
    farm.engine
        .jobs_memory_heard(&host("a"), &memory, at(NOW_MS - 1_000));
    let eighth = queued_of(&farm.tables, "eighth", "grows");
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut farm.engine, &[eighth], &open, &farm.booked, NOW_MS);
    assert!(decided.is_empty(), "{decided:?}");
    let refused = farm.engine.take_refused();
    let (_, latest) = refused
        .latest(&host("a"), RefusalKind::MemoryCurve)
        .unwrap();
    assert_eq!(latest.counted, 227 * GIB + GIB / 2);
    assert_eq!(latest.new, LOW);
    let terms = refused.memory_terms(&host("a")).unwrap().to_string();
    let curve = |n: usize| format!("run-{n} grows age=200s charge=7680MiB held=5120MiB by=curve");
    let top = [
        "run-6 grows age=200s charge=30720MiB held=30720MiB by=held".to_owned(),
        curve(1),
        curve(2),
        curve(3),
        curve(4),
    ];
    let expected = format!(
        " slot=0 ahead=0s jobs=76800MiB leases=0MiB residual=156160MiB reading=220160MiB \
         reported=6/7 held=56320MiB above_held=12800MiB top=[{}] classes=[grows n=7 \
         charge=76800MiB held=56320MiB] undercharged=[]",
        top.join("; ")
    );
    assert_eq!(terms, expected);
}

/// Asserts a report counts only while it is at most 15 s old at the walk and came from the
/// host the job runs on: seven jobs reporting 5 GiB each in a beat 15 s old net the reading of
/// 35 GiB and refuse the eighth (the host is charged 227.5 GiB at slot 0), while the same reports
/// 16 s old, and reports a beat of host `b` made for the jobs of `a`, net it of the jobs'
/// 52.5 GiB of charges: the host is charged 210 GiB and the eighth is placed. Catches a job
/// counted at a figure it may no longer hold, and a report of a job that moved counted where it
/// no longer runs.
#[test]
fn only_a_fresh_report_from_the_jobs_host_counts() {
    let all = [1, 2, 3, 4, 5, 6, 7];
    let walked = |on: &str, heard_ms: u64| {
        let mut farm = Farm::new(Some(200_000));
        farm.report(on, &all, (5 * GIB, heard_ms));
        let (placed, _) = farm.walk();
        (placed, farm.charge_now().held_at(0))
    };
    let counted = 227 * GIB + GIB / 2;
    assert_eq!(walked("a", NOW_MS - 15_000), (Vec::new(), counted));
    let placed = vec!["eighth@a".to_owned()];
    assert_eq!(walked("a", NOW_MS - 16_000), (placed.clone(), USED));
    assert_eq!(walked("b", NOW_MS - 1_000), (placed, USED));
}

/// Asserts each beat of a host replaces what the earlier ones reported of its jobs: after the
/// seven report 5 GiB (the eighth is refused), a beat of `a` that names none of them leaves them
/// netted by their charges and the eighth is placed, while a beat of another host leaves `a`'s
/// reports as they were. A job id that does not parse is left out of a beat and the rest of it is
/// kept: job 1's 30 GiB charges it 30 GiB at slot 0, beside the other six's 7.5 GiB, 75 GiB in
/// all. Catches a report kept for a job its host no longer reports, and one host's beat wiping
/// another's reports.
#[test]
fn each_beat_of_a_host_replaces_its_reports() {
    let all = [1, 2, 3, 4, 5, 6, 7];
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &all, (5 * GIB, NOW_MS - 2_000));
    farm.report("b", &[], (0, NOW_MS - 1_500));
    let bad = BTreeMap::from([("not a job id".to_owned(), GIB)]);
    farm.engine
        .jobs_memory_heard(&host("b"), &bad, at(NOW_MS - 1_200));
    let (placed, _) = farm.walk();
    assert!(placed.is_empty(), "{placed:?}");
    farm.report("a", &[], (0, NOW_MS - 1_000));
    let (placed, refused) = farm.walk();
    assert_eq!((placed, refused), (vec!["eighth@a".to_owned()], None));
    let mut mixed = BTreeMap::from([("not a job id".to_owned(), GIB)]);
    mixed.insert(job_id(1), 30 * GIB);
    farm.engine
        .jobs_memory_heard(&host("a"), &mixed, at(NOW_MS - 1_000));
    assert_eq!(farm.charged(), 30 * GIB + 6 * MEAN);
}

/// Asserts a report is kept only while its job is live: once the job's allocation leaves the
/// engine's books, the next walk forgets its report, and a job placed under the same id later is
/// charged its remaining row (7.5 GiB, not the 30 GiB it reported) until it reports. Catches
/// reports kept for every job that ever ran.
#[test]
fn a_report_leaves_with_its_job() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1], (30 * GIB, NOW_MS - 1_000));
    assert_eq!(farm.charged(), 30 * GIB + 6 * MEAN);
    let job = JobId::parse(&job_id(1)).unwrap();
    let held = farm.engine.book.live.remove(&job).unwrap();
    farm.charge_now();
    assert!(!farm.engine.remaining.held_now.contains_key(&job));
    farm.engine.book.live.insert(job, held);
    assert_eq!(farm.charged(), 7 * MEAN);
}

/// Asserts the placer hands the engine what the registry tells it of a beat's jobs, whether its
/// engine is free or a pass holds it (then once the pass lets go), counts neither as a change a
/// pass waits for, and that an engine that charges no curve (`--placement-curves off`) keeps
/// nothing of it. Catches a report lost while a pass held the engine, every report waking a pass
/// over the whole queue, and reports kept where nothing reads them.
#[test]
fn the_placer_hands_the_engine_its_jobs_reports() {
    let placer_in = |curves: Curves| {
        let settings = Settings {
            curves,
            ..Settings::default()
        };
        SchedPlacer::new(settings, ManualClock::new(Timestamp::from_millis(NOW_MS)))
    };
    let told = |placer: &SchedPlacer| {
        let engine = placer.engine();
        let held = engine.remaining.held_now.iter();
        let held = held.map(|(job, held)| (job.to_string(), held.host.clone(), held.bytes));
        held.collect::<Vec<(String, HostId, u64)>>()
    };
    let memory = BTreeMap::from([(job_id(1), 30 * GIB)]);
    let on = placer_in(Curves::On);
    let before = on.engine_changes();
    on.jobs_memory(&host("a"), &memory);
    assert_eq!(told(&on), [(job_id(1), host("a"), 30 * GIB)]);
    let pass = on.engine();
    on.jobs_memory(&host("b"), &BTreeMap::from([(job_id(2), GIB)]));
    drop(pass);
    let both = [
        (job_id(1), host("a"), 30 * GIB),
        (job_id(2), host("b"), GIB),
    ];
    assert_eq!(told(&on), both);
    assert_eq!(on.engine_changes(), before);
    let off = placer_in(Curves::Off);
    off.jobs_memory(&host("a"), &memory);
    assert!(told(&off).is_empty());
}
