//! What a running job's report of the memory it holds now does to the memory charge under
//! `--placement-curves on` (`memory_room`): a live job is charged at every slot ahead at least
//! what it holds, a job of a class (queued, placed or running) at every slot at which it will be
//! in its tail at least what the live job of the class in its tail and at least as old that holds
//! the most holds, neither held to the flat booking, and the host's reading is netted of what its
//! jobs report holding. Every walk is a whole walk over open hosts at a farm time the test sets,
//! as the memory charge's own tests make it.
//!
//! One class, `grows`, is taught 24 runs of 300 s, a point every 4 s: each holds 2 GiB for its
//! first 128 s and 7.5 GiB from there to its end, and two of them (the oldest) also hold 39 GiB
//! from their 8th second to their 24th. So its flat booking is 47 GiB (the 95th percentile of
//! the runs' peaks, 39 GiB, with the margin and rounded to a step), its curve charges a new job
//! 2 GiB with the margin before 128 s (the 90th percentile by run leaves the two large runs out)
//! and 9.125 GiB at its tail slot (7.5 GiB with the margin), and a job 200 s old is charged
//! 9.125 GiB at each of the 60 slots ahead that reach an age within its runs' last span (to
//! 320 s), and nothing after. The host `a` books 226 GiB and its reading, heard 1 s before
//! each walk, shows its seven running jobs holding 210 GiB.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId, JobRecord};
use js_sched::RefusalKind;
use js_sizing::{MEMORY_SLOTS, TAIL_SLOT};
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

/// What `grows` charges a job at its tail: 7.5 GiB with the margin.
const TAIL: u64 = 9_344 * MIB;

/// What the host's reading shows in use.
const USED: u64 = 210 * GIB;

/// How many jobs of `grows` run on `a`.
const LIVE: usize = 7;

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

    /// The class of `grows`.
    fn key(&self) -> js_sizing::Key {
        JobSizes::key_of(&self.model)
    }
}

/// Asserts the rig: with no job reporting what it holds, a job of `grows` books 47 GiB flat,
/// the seven live jobs 200 s old are charged 9.125 GiB each at the 60 slots ahead their runs
/// reach and nothing after, and an eighth is placed on `a` beside them (the reading's 210 GiB and
/// its own 2 GiB with the margin at slot 0 are within 226 GiB, and so is its 9.125 GiB at its tail
/// beside the reading beyond the seven's charges), as the walk did before the reports were read;
/// and that a new job of the class is charged 2 GiB with the margin before its tail. Catches a rig
/// whose numbers are not the ones the other tests here reason from.
#[test]
fn with_no_report_the_eighth_is_placed_as_before() {
    let mut farm = Farm::new(Some(200_000));
    let charged = farm.charge_now();
    let ahead = [vec![7 * TAIL; 60], vec![0; MEMORY_SLOTS - 60]].concat();
    assert_eq!(charged.jobs, ahead);
    assert_eq!(charged.residual, USED - 7 * TAIL);
    let key = farm.key();
    let fresh = farm.engine.age0_charge(Some(&key), FLAT, at(NOW_MS));
    assert_eq!(fresh[TAIL_SLOT], TAIL);
    assert!(fresh[..TAIL_SLOT].iter().all(|slot| *slot < 3 * GIB));
    let (placed, refused, booked) = farm.walk_booking();
    assert_eq!((placed, refused), (vec!["eighth@a".to_owned()], None));
    assert_eq!(booked, [FLAT]);
}

/// Asserts the case this change is for: seven live jobs of `grows` 200 s old each report 30 GiB,
/// far past the 9.125 GiB their class's curve charges them. Each is then charged 30 GiB at every
/// slot ahead (210 GiB, and the reading leaves nothing beyond them), and the eighth at least
/// 30 GiB at its tail slot: 240 GiB there is over the 226 the host books, and the eighth is
/// refused as `memory-curve` with 210 GiB counted, 30 GiB its own and the limit 226. Before, it
/// was placed (the rig's test). Catches a live job charged its curve while it holds more, the
/// excess carried once in the residual and not to the slots its class's next job reaches, and a
/// class's next job charged the curve its running jobs have outgrown.
#[test]
fn seven_jobs_holding_30_gib_refuse_an_eighth_at_its_tail() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1, 2, 3, 4, 5, 6, 7], (30 * GIB, NOW_MS - 1_000));
    let (placed, refused) = farm.walk();
    assert!(placed.is_empty(), "{placed:?}");
    let figures = ("eighth".to_owned(), 210 * GIB, 30 * GIB, ROOM);
    assert_eq!(refused, Some(figures));
    let charged = farm.charge_now();
    assert_eq!(charged.jobs, vec![210 * GIB; charged.jobs.len()]);
    assert_eq!(charged.residual, 0);
}

/// Asserts the placement a host's reading without its reclaimable slab gives, the reading the
/// agent sends since it stopped counting that slab as held: the seven jobs hold 202 GiB beside
/// 22 GiB of reclaimable slab. Read with the slab, 224 GiB, the host is charged 224 GiB at slot 0
/// and the eighth, whose 2 GiB with the margin there does not fit beside it, is refused as
/// `memory-curve`, with 224 GiB counted, its charge at slot 0 and the limit 226; read without it,
/// 202 GiB, the host is charged 202 GiB and the eighth, which fits in the 22 GiB between them, is
/// placed there. Catches a residual that
/// keeps a reading's old figure once a lower one is heard, so room the kernel takes back from
/// the slab is never given out.
#[test]
fn a_reading_without_reclaimable_slab_places_the_job_that_fits_in_it() {
    let walked = |used: u64| {
        let mut farm = Farm::new(Some(200_000));
        hear(&mut farm.engine, "a", (2, used), NOW_MS - 500);
        let charged = farm.charge_now();
        let (placed, refused) = farm.walk();
        (charged.held_at(0), placed, refused)
    };
    let mut farm = Farm::new(Some(200_000));
    let key = farm.key();
    let fresh = farm.engine.age0_charge(Some(&key), FLAT, at(NOW_MS))[0];
    let figures = ("eighth".to_owned(), 224 * GIB, fresh, ROOM);
    assert_eq!(walked(224 * GIB), (224 * GIB, Vec::new(), Some(figures)));
    let placed = vec!["eighth@a".to_owned()];
    assert_eq!(walked(202 * GIB), (202 * GIB, placed, None));
}

/// Asserts reports below what the curve charges lower no charge but net the reading of what the
/// jobs hold: seven jobs that report 5 GiB each are charged the curve's 9.125 GiB where their runs
/// reach and the 5 GiB they hold after it, the class's
/// next job its own curve, and the host's reading of 210 GiB is netted of the 35 GiB they hold,
/// not of their 63.875 GiB of charges: 175 GiB beyond them, carried to every slot. The host is
/// charged 238.875 GiB from slot 0, over the 226 it books, and the eighth is refused at slot 0.
/// Before, the reading was netted of the charges, the 28.875 GiB the jobs did not hold yet was
/// taken off the residual at every slot ahead, and the eighth was placed. Catches a report that
/// lowers a job's charge below its curve, and a reading netted of charges its jobs do not hold.
#[test]
fn reports_below_the_curve_lower_no_charge_and_net_the_reading_of_what_is_held() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1, 2, 3, 4, 5, 6, 7], (5 * GIB, NOW_MS - 1_000));
    let key = farm.key();
    let fresh = farm.engine.age0_charge(Some(&key), FLAT, at(NOW_MS));
    assert_eq!(fresh[TAIL_SLOT], TAIL);
    let (placed, refused) = farm.walk();
    assert!(placed.is_empty(), "{placed:?}");
    let counted = USED - 35 * GIB + 7 * TAIL;
    let figures = ("eighth".to_owned(), counted, fresh[0], ROOM);
    assert_eq!(refused, Some(figures));
    let charged = farm.charge_now();
    let ahead = [vec![7 * TAIL; 60], vec![35 * GIB; MEMORY_SLOTS - 60]].concat();
    assert_eq!(charged.jobs, ahead);
    assert_eq!(charged.residual, USED - 35 * GIB);
}

/// Asserts what a `memory-curve` refusal says filled the charge when the jobs' reports and their
/// class's floor set it: of the seven jobs of `grows` 200 s old, five report 5 GiB, `run-6`
/// reports 30 GiB and `run-7` nothing. `run-6` holds 30 GiB, so its class's live floor charges
/// every one of the seven 30 GiB at every slot: 210 GiB of jobs, and the reading's 210 GiB less
/// what the jobs it saw hold (5 x 5 + 30, and `run-7`'s charge now, 30) is a residual of
/// 125 GiB. The eighth is refused at slot 0 with 335 GiB counted, and the terms name it: the jobs
/// 210 GiB, the residual 125 GiB, the reading 210 GiB, six of seven reporting 55 GiB held and
/// charged 125 GiB beyond it, the five charged the most (a tie of 30 GiB, by id) `by=floor` with
/// the 5 GiB each holds, and one class of seven jobs. Catches terms that hide a charge the floor
/// set behind the curve, a reading's residual not named, and a report counted for a job with
/// none.
#[test]
fn a_memory_curve_refusal_names_the_floor_and_the_reports_behind_the_charge() {
    let mut farm = Farm::new(Some(200_000));
    let mut memory: BTreeMap<String, u64> = (1..=5).map(|n| (job_id(n), 5 * GIB)).collect();
    memory.insert(job_id(6), 30 * GIB);
    (farm.engine).jobs_memory_heard(&host("a"), &memory, at(NOW_MS - 1_000));
    let eighth = queued_of(&farm.tables, "eighth", "grows");
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut farm.engine, &[eighth], &open, &farm.booked, NOW_MS);
    assert!(decided.is_empty(), "{decided:?}");
    let refused = farm.engine.take_refused();
    let (_, latest) = refused
        .latest(&host("a"), RefusalKind::MemoryCurve)
        .unwrap();
    assert_eq!(latest.counted, 335 * GIB);
    let terms = refused.memory_terms(&host("a")).unwrap().to_string();
    let job = |n: usize| format!("run-{n} grows age=200s charge=30720MiB held=5120MiB by=floor");
    let top: Vec<String> = (1..=5).map(job).collect();
    let expected = format!(
        " slot=0 ahead=0s jobs=215040MiB leases=0MiB residual=128000MiB reading=215040MiB \
         reported=6/7 held=56320MiB above_held=128000MiB top=[{}] classes=[grows n=7 \
         charge=215040MiB held=56320MiB]",
        top.join("; ")
    );
    assert_eq!(terms, expected);
}

/// Asserts a job with no report (an agent from before the report, a runtime that records no
/// memory) is charged its curve, and at least its class's floor: beside six jobs of its age that
/// report 5 GiB the seventh is charged its curve's 9.125 GiB like them (not 0, not its flat
/// booking), and beside six that report 30 GiB it is charged 30 GiB at every slot like them, as a
/// job of its class at least as old holds that. Catches a job without a report charged 0, or its
/// flat booking, and one charged below what the live jobs of its class that reached its age hold.
#[test]
fn a_job_with_no_report_is_charged_its_curve_and_its_class_s_floor() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1, 2, 3, 4, 5, 6], (5 * GIB, NOW_MS - 1_000));
    assert_eq!(farm.charged(), 7 * TAIL);
    farm.report("a", &[1, 2, 3, 4, 5, 6], (30 * GIB, NOW_MS - 1_000));
    let charged = farm.charge_now();
    assert_eq!(charged.jobs, vec![210 * GIB; charged.jobs.len()]);
}

/// Asserts a report counts only while it is at most 15 s old at the walk and came from the
/// host the job runs on: reports 15 s old refuse the eighth, reports 16 s old and reports a beat
/// of host `b` made for the jobs of `a` do not. Catches a job charged for a figure it may no
/// longer hold, and a report of a job that moved charged where it no longer runs.
#[test]
fn only_a_fresh_report_from_the_jobs_host_counts() {
    let all = [1, 2, 3, 4, 5, 6, 7];
    let walked = |on: &str, heard_ms: u64| {
        let mut farm = Farm::new(Some(200_000));
        farm.report(on, &all, (30 * GIB, heard_ms));
        let (placed, _) = farm.walk();
        (placed, farm.charged())
    };
    assert_eq!(walked("a", NOW_MS - 15_000), (Vec::new(), 210 * GIB));
    let placed = vec!["eighth@a".to_owned()];
    assert_eq!(walked("a", NOW_MS - 16_000), (placed.clone(), 7 * TAIL));
    assert_eq!(walked("b", NOW_MS - 1_000), (placed, 7 * TAIL));
}

/// Asserts a report past the job's flat booking is charged as it is, not held to the booking:
/// the flat booking is learned from the runs of the class that ended, as the curve is, and a job
/// that holds more holds it all the same. A job 200 s old reporting 60 GiB beside six of its age
/// that report nothing is charged 60 GiB at every slot, and so are the six (a job of their class
/// as old holds that), and the class's next job is charged 60 GiB at its tail, over its 47 GiB
/// flat booking: 480 GiB at the tail. Before, each was held to 47 GiB. Catches a report, or its
/// class's floor, held to a flat booking the class's live jobs have outgrown.
#[test]
fn a_report_past_the_flat_booking_is_charged_as_it_is() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1], (60 * GIB, NOW_MS - 1_000));
    let charged = farm.charge_now();
    assert_eq!(charged.jobs, vec![7 * 60 * GIB; charged.jobs.len()]);
    let key = farm.key();
    let fresh = farm.engine.age0_charge(Some(&key), FLAT, at(NOW_MS));
    assert_eq!(fresh[TAIL_SLOT], 60 * GIB);
    assert!(fresh[TAIL_SLOT] > FLAT);
}

/// Asserts the class's next job is charged at its tail only what live jobs at least 128 s old
/// hold: jobs 126 s old that report 30 GiB are charged it themselves but leave the eighth its
/// curve's tail, and it is placed (210 + 9.125 GiB); jobs exactly 128 s old refuse it. A job of
/// the class not yet started, which reports 30 GiB, leaves the tail as it is too. Catches a
/// young job's figure taken for what the class holds at its tail, and an age off by a slot.
#[test]
fn only_jobs_in_their_tail_raise_their_class_s_next_job() {
    let all = [1, 2, 3, 4, 5, 6, 7];
    let mut young = Farm::new(Some(126_000));
    young.report("a", &all, (30 * GIB, NOW_MS - 1_000));
    let (placed, _) = young.walk();
    assert_eq!(placed, ["eighth@a"]);
    assert_eq!(young.charged(), 210 * GIB);
    let mut tail = Farm::new(Some(128_000));
    tail.report("a", &all, (30 * GIB, NOW_MS - 1_000));
    let (placed, refused) = tail.walk();
    assert!(placed.is_empty(), "{placed:?}");
    let figures = ("eighth".to_owned(), 210 * GIB, 30 * GIB, ROOM);
    assert_eq!(refused, Some(figures));
    let mut unstarted = Farm::new(None);
    unstarted.report("a", &all, (30 * GIB, NOW_MS - 1_000));
    let key = unstarted.key();
    let fresh = unstarted.engine.age0_charge(Some(&key), FLAT, at(NOW_MS));
    assert_eq!(fresh[TAIL_SLOT], TAIL);
}

/// Asserts the class's next job is raised by its own class alone: seven jobs of `compile`
/// (another class) 200 s old that report 30 GiB leave `grows` its curve's tail, and a job that
/// named its memory (no class) is charged its own booking at every slot. Catches a figure of
/// one class charged to another's jobs.
#[test]
fn reports_of_another_class_leave_the_class_as_it_is() {
    let mut farm = Farm::new(Some(200_000));
    let other = queued_of(&farm.tables, "other", "compile");
    for n in 11..=17 {
        running(
            &mut farm.engine,
            ("a", &job_id(n)),
            (Some(&other), FLAT),
            Some(200_000),
        );
    }
    farm.report(
        "a",
        &[11, 12, 13, 14, 15, 16, 17],
        (30 * GIB, NOW_MS - 1_000),
    );
    let key = farm.key();
    let fresh = farm.engine.age0_charge(Some(&key), FLAT, at(NOW_MS));
    assert_eq!(fresh[TAIL_SLOT], TAIL);
    let named = farm.engine.age0_charge(None, 3 * GIB, at(NOW_MS));
    assert_eq!(named, vec![3 * GIB; named.len()]);
}

/// Asserts each beat of a host replaces what the earlier ones reported of its jobs: after the
/// seven report 30 GiB, a beat of `a` that names none of them leaves them charged their curve
/// and the eighth is placed, while a beat of another host leaves `a`'s reports as they were. A
/// job id that does not parse is left out of a beat and the rest of it is kept: job 1's 30 GiB
/// charges it and, as their class's floor, the six of its age, 210 GiB in all. Catches a report
/// kept for a job its host no longer reports, and one host's beat wiping another's reports.
#[test]
fn each_beat_of_a_host_replaces_its_reports() {
    let all = [1, 2, 3, 4, 5, 6, 7];
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &all, (30 * GIB, NOW_MS - 2_000));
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
    assert_eq!(farm.charged(), 7 * 30 * GIB);
}

/// Asserts a report is kept only while its job is live: once the job's allocation leaves the
/// engine's books, the next walk forgets its report, and a job placed under the same id later is
/// charged its curve until it reports. Catches reports kept for every job that ever ran.
#[test]
fn a_report_leaves_with_its_job() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1], (30 * GIB, NOW_MS - 1_000));
    let job = JobId::parse(&job_id(1)).unwrap();
    let held = farm.engine.book.live.remove(&job).unwrap();
    farm.charge_now();
    assert!(!farm.engine.remaining.held_now.contains_key(&job));
    farm.engine.book.live.insert(job, held);
    assert_eq!(farm.charged(), 7 * TAIL);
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
