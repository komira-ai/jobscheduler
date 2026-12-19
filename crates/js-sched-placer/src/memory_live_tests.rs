//! What a running job's report of the memory it holds now does to the memory sum under
//! `--placement-curves on` (`memory_sum`): a live job is its class's curve from its own age, and a
//! fresh report of its own replaces its figure now, the difference fading over 62 s, above its
//! curve or below it; the host's reading is netted of what its jobs are predicted to hold now
//! (their reports where they have one), so the sum starts at the reading. Every walk is a whole
//! walk over open hosts at a farm time the test sets, as the memory sum's own tests make it.
//!
//! One class, `grows`, is taught 24 runs of 300 s, a point every 4 s: each holds 2 GiB for its
//! first 128 s and 7.5 GiB from there to its end, and two of them (the oldest) also hold 39 GiB
//! from their 8th second to their 24th. So its flat booking is 47 GiB, a new job is tested by
//! 2 GiB at its first second and 7.5 GiB from 128 s to 300 s, and a job 200 s old is 7.5 GiB for
//! its next 100 s (every run holds 7.5 GiB from there to its end), and nothing after. The host `a`
//! books 226 GiB and its reading, heard 1 s before each walk, shows its seven running jobs
//! holding 210 GiB.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId, JobRecord};
use js_sizing::faded;
use js_types::{HostId, ManualClock, Timestamp};

use super::super::Engine;
use super::HostCharge;
use super::tests::{
    Figures, charge, hear, memory_of, memory_refusal, memory_refusal_at, naming, open_of,
    placed_on, running, walk, world,
};
use crate::engine::Settings;
use crate::engine::rig::{Tables, at, host};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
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

/// What `grows` charges a job 200 s old: the 7.5 GiB every run holds from there to its end, with
/// no margin.
const MEAN: u64 = 7_680 * MIB;

/// What the curve of `grows` tests a new job by at its first second: the 2 GiB every run holds
/// there.
const LOW: u64 = 2 * GIB;

/// What the host's reading shows in use.
const USED: u64 = 210 * GIB;

/// How many jobs of `grows` run on `a`.
const LIVE: usize = 7;

/// How long a job of `grows` 200 s old is charged: to the end of its runs, 100 s.
const REST_MS: u64 = 100_000;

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

    /// What each of `a`'s live jobs is charged now (its term at offset 0), in job order, as
    /// [`Farm::charge_now`] finds them.
    fn charged(&mut self) -> Vec<u64> {
        let charged = self.charge_now();
        let at = |n: usize| JobId::parse(&job_id(n)).ok();
        let terms = (1..=LIVE).filter_map(|n| charged.job_at(&at(n)?, 0));
        terms.collect()
    }

    /// What the job `n` is charged `offsets_ms` ahead, as [`Farm::charge_now`] finds it.
    fn term(&mut self, n: usize, offsets_ms: &[u64]) -> Vec<u64> {
        let charged = self.charge_now();
        let job = JobId::parse(&job_id(n)).unwrap();
        let at = |ms: &u64| charged.job_at(&job, *ms).unwrap();
        offsets_ms.iter().map(at).collect()
    }
}

/// Asserts the rig: with no job reporting what it holds, the seven live jobs 200 s old are charged
/// 7.5 GiB each (what their class's runs hold from there to their end) for 100 s and nothing
/// after; the reading's 210 GiB is netted of those terms (157.5 GiB beyond them, the host term), so
/// the sum is 210 GiB at offset 0 and 52.5 GiB at 62 s, where the host term has faded; a new job of
/// the class is tested by 2 GiB at its first second, the same until 128 s, 7.5 GiB from there to
/// 300 s and nothing after; and an eighth is placed on `a` booking its 47 GiB flat. Catches a rig
/// whose numbers are not the ones the other tests here reason from, and a curve that carries a
/// margin or the largest of the ages a point covers.
#[test]
fn with_no_report_the_eighth_is_placed_beside_seven_charged_their_curve() {
    let mut farm = Farm::new(Some(200_000));
    let charged = farm.charge_now();
    assert_eq!(charged.total_at(0), USED);
    assert_eq!(
        charged.correction_at(0),
        i64::try_from(USED - 7 * MEAN).unwrap()
    );
    assert_eq!(charged.total_at(62_000), 7 * MEAN);
    assert_eq!(charged.total_at(REST_MS - 1), 7 * MEAN);
    assert_eq!(charged.total_at(REST_MS), 0);
    assert_eq!(farm.charged(), [MEAN; LIVE]);
    let fresh = farm.engine.queued_memory(&farm.model, FLAT, at(NOW_MS));
    assert_eq!(fresh.value_at(0), LOW);
    assert_eq!(fresh.value_at(127_999), LOW);
    assert_eq!(fresh.value_at(128_000), MEAN);
    assert_eq!(fresh.value_at(299_999), MEAN);
    assert_eq!(fresh.value_at(300_000), 0);
    let (placed, refused, booked) = farm.walk_booking();
    assert_eq!((placed, refused), (vec!["eighth@a".to_owned()], None));
    assert_eq!(booked, [FLAT]);
}

/// Asserts a report above the curve replaces the job's figure now and fades: seven live jobs of
/// `grows` 200 s old each report 30 GiB, far past the 7.5 GiB their class's runs held. Each term is
/// 30 GiB now and 7.5 GiB plus the 22.5 GiB faded after (a fifth of it at 20 s, none from 62 s),
/// and the curve to 100 s; the reading's 210 GiB leaves nothing for the host term, so the sum is
/// 210 GiB at offset 0 and 52.5 GiB at 62 s; and the eighth, 2 GiB beside the 210 GiB, is placed.
/// Catches a report carried at every offset the class's runs reach, as a floor, and a reading
/// netted of less than the jobs report.
#[test]
fn a_report_above_the_curve_replaces_the_job_s_figure_now_and_fades() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1, 2, 3, 4, 5, 6, 7], (30 * GIB, NOW_MS - 1_000));
    let over = i64::try_from(30 * GIB - MEAN).unwrap();
    let at = [0, 20_000, 62_000, REST_MS];
    let terms = [30 * GIB, MEAN + faded_to(over, 20_000), MEAN, 0];
    assert_eq!(farm.term(1, &at), terms);
    let charged = farm.charge_now();
    assert_eq!(charged.total_at(0), USED);
    assert_eq!(
        charged.correction_at(0),
        i64::try_from(USED - 7 * MEAN).unwrap()
    );
    assert_eq!(charged.total_at(62_000), 7 * MEAN);
    let (placed, refused) = farm.walk();
    assert_eq!((placed, refused), (vec!["eighth@a".to_owned()], None));
}

/// `correction` faded to `ms` ahead, as the sum fades it.
fn faded_to(correction: i64, ms: u64) -> u64 {
    u64::try_from(faded(correction, ms)).unwrap()
}

/// Asserts the placement a host's reading without its reclaimable slab gives, the reading the
/// agent sends since it stopped counting that slab as held: the seven jobs hold 202 GiB beside
/// 23 GiB of reclaimable slab. Read with the slab, 225 GiB, the host's sum is 225 GiB at offset 0
/// and the eighth, whose 2 GiB at its first second does not fit beside it, is refused as
/// `memory-curve`, with 225 GiB counted, 2 GiB its own and the limit 226; read without it,
/// 202 GiB, the sum is 202 GiB and the eighth, which fits in the 24 GiB between them, is placed
/// there. Catches a host term that keeps a reading's old figure once a lower one is heard, so room
/// the kernel takes back from the slab is never given out.
#[test]
fn a_reading_without_reclaimable_slab_places_the_job_that_fits_in_it() {
    let walked = |used: u64| {
        let mut farm = Farm::new(Some(200_000));
        hear(&mut farm.engine, "a", (2, used), NOW_MS - 500);
        let charged = farm.charge_now();
        let (placed, refused) = farm.walk();
        (charged.total_at(0), placed, refused)
    };
    let figures = ("eighth".to_owned(), 225 * GIB, LOW, ROOM);
    assert_eq!(walked(225 * GIB), (225 * GIB, Vec::new(), Some(figures)));
    let placed = vec!["eighth@a".to_owned()];
    assert_eq!(walked(202 * GIB), (202 * GIB, placed, None));
}

/// Asserts a report below the curve lowers the job's term and the host term takes the rest: seven
/// jobs that report 5 GiB each are 5 GiB now and 7.5 GiB less 2.5 GiB faded after (at 20 s, 7.5 GiB
/// less 15% of 2.5 GiB), and the host's reading of 210 GiB is netted of the 35 GiB they hold, 175
/// GiB beyond them, so the sum is the reading, 210 GiB, at offset 0 and the seven curves alone at 62 s (the
/// reports and the host term faded away), and the eighth, 2 GiB beside it, is placed. Catches a report that lowers no term (a floor under the curve, as the
/// larger of the report and the curve), and a reading netted of the curves rather than of what the
/// jobs report, which would count the 17.5 GiB the reports lower the jobs by as the host's.
#[test]
fn a_report_below_the_curve_lowers_the_job_s_term_and_the_host_term_takes_the_rest() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1, 2, 3, 4, 5, 6, 7], (5 * GIB, NOW_MS - 1_000));
    let under = -i64::try_from(MEAN - 5 * GIB).unwrap();
    let at = [0, 20_000, 62_000];
    let terms = [5 * GIB, MEAN - faded_to(-under, 20_000), MEAN];
    assert_eq!(farm.term(1, &at), terms);
    let charged = farm.charge_now();
    assert_eq!(charged.total_at(0), USED);
    assert_eq!(
        charged.correction_at(0),
        i64::try_from(USED - 7 * MEAN).unwrap()
    );
    let curves: u64 = (1..=7).map(|n| farm.term(n, &[62_000])[0]).sum();
    assert_eq!(charged.total_at(62_000), curves);
    let (placed, refused) = farm.walk();
    assert_eq!((placed, refused), (vec!["eighth@a".to_owned()], None));
}

/// Asserts a job that named its memory is corrected by its report as any job: a job that named
/// 3 GiB, 200 s old beside the seven, reports 5 GiB, so its term is 5 GiB now and 3 GiB (its
/// booking, for its life) plus the 2 GiB faded after; the reading's 210 GiB is netted of its 5 GiB
/// and 7.5 GiB each for the seven (no report): 152.5 GiB beyond them, and the sum is 210 GiB at
/// offset 0 and 3 GiB for good once the reports and the host term have faded and the seven have
/// ended. Catches a report that does not reach a job with no class, which would leave the 2 GiB in
/// the host term, and a named memory that ends with a curve.
#[test]
fn a_named_job_s_report_corrects_its_booking_and_is_netted_from_the_reading() {
    let mut farm = Farm::new(Some(200_000));
    let named = running(
        &mut farm.engine,
        ("a", "run-8"),
        (None, 3 * GIB),
        Some(200_000),
    );
    farm.booked.push(("a", named));
    farm.report("a", &[8], (5 * GIB, NOW_MS - 1_000));
    let at = [0, 20_000, 62_000, 1 << 40];
    let two = i64::try_from(2 * GIB).unwrap();
    let terms = [5 * GIB, 3 * GIB + faded_to(two, 20_000), 3 * GIB, 3 * GIB];
    assert_eq!(farm.term(8, &at), terms);
    let charged = farm.charge_now();
    assert_eq!(charged.total_at(0), USED);
    let beyond = i64::try_from(USED - 7 * MEAN - 3 * GIB).unwrap();
    assert_eq!(charged.correction_at(0), beyond);
    assert_eq!(charged.total_at(REST_MS), 3 * GIB);
    assert_eq!(charged.total_at(1 << 40), 3 * GIB);
}

/// Asserts what a `memory-curve` refusal says filled the sum when the jobs' reports and their
/// curves set it: of the seven jobs of `grows` 200 s old, five report 5 GiB, `run-6` reports
/// 30 GiB and `run-7` nothing, and the reading is 225 GiB. The reading less what the jobs it saw
/// are predicted to hold now (5 x 5, 30 and `run-7`'s 7.5 GiB: 62.5 GiB) is a host term of 162.5
/// GiB, so the eighth is refused at offset 0 with 225 GiB counted, 2 GiB its own, 226 GiB the limit
/// and the readings' correction in the sum there 172.5 GiB (the host term, `run-6`'s 22.5 GiB above
/// its curve, less the five's 12.5 GiB below theirs). Catches a refusal that does not name the
/// offset or the correction a report set.
#[test]
fn a_memory_curve_refusal_names_the_offset_and_the_correction_the_reports_set() {
    let mut farm = Farm::new(Some(200_000));
    hear(&mut farm.engine, "a", (2, 225 * GIB), NOW_MS - 500);
    let mut memory: BTreeMap<String, u64> = (1..=5).map(|n| (job_id(n), 5 * GIB)).collect();
    memory.insert(job_id(6), 30 * GIB);
    farm.engine
        .jobs_memory_heard(&host("a"), &memory, at(NOW_MS - 1_000));
    let eighth = queued_of(&farm.tables, "eighth", "grows");
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut farm.engine, &[eighth], &open, &farm.booked, NOW_MS);
    assert!(decided.is_empty(), "{decided:?}");
    let refused = memory_refusal_at(&mut farm.engine, "a");
    let figures = ("eighth".to_owned(), 225 * GIB, LOW, ROOM);
    let correction = i128::from(172 * GIB + GIB / 2);
    assert_eq!(refused, Some((figures, (0, correction))));
}

/// Asserts a report counts only while it is at most 15 s old at the walk and came from the host the
/// job runs on: seven jobs reporting 5 GiB each in a beat 15 s old are 5 GiB each now, while the
/// same reports 16 s old, and reports a beat of host `b` made for the jobs of `a`, leave them
/// 7.5 GiB each; the sum is the reading's 210 GiB at offset 0 in each case. Catches a job counted at
/// a figure it may no longer hold, and a report of a job that moved counted where it no longer
/// runs.
#[test]
fn only_a_fresh_report_from_the_jobs_host_counts() {
    let all = [1, 2, 3, 4, 5, 6, 7];
    let walked = |on: &str, heard_ms: u64| {
        let mut farm = Farm::new(Some(200_000));
        farm.report(on, &all, (5 * GIB, heard_ms));
        let (placed, _) = farm.walk();
        (placed, farm.charged(), farm.charge_now().total_at(0))
    };
    let placed = vec!["eighth@a".to_owned()];
    let reported = (placed.clone(), vec![5 * GIB; LIVE], USED);
    assert_eq!(walked("a", NOW_MS - 15_000), reported);
    let plain = (placed, vec![MEAN; LIVE], USED);
    assert_eq!(walked("a", NOW_MS - 16_000), plain);
    assert_eq!(walked("b", NOW_MS - 1_000), plain);
}

/// Asserts each beat of a host replaces what the earlier ones reported of its jobs: after the seven
/// report 5 GiB (each 5 GiB now), a beat of `a` that names none of them leaves them at their curves'
/// 7.5 GiB, while a beat of another host leaves `a`'s reports as they were. A job id that does not
/// parse is left out of a beat and the rest of it is kept: job 1's 30 GiB is its term now, beside
/// the other six's 7.5 GiB. Catches a report kept for a job its host no longer reports, and one
/// host's beat wiping another's reports.
#[test]
fn each_beat_of_a_host_replaces_its_reports() {
    let all = [1, 2, 3, 4, 5, 6, 7];
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &all, (5 * GIB, NOW_MS - 2_000));
    farm.report("b", &[], (0, NOW_MS - 1_500));
    let bad = BTreeMap::from([("not a job id".to_owned(), GIB)]);
    farm.engine
        .jobs_memory_heard(&host("b"), &bad, at(NOW_MS - 1_200));
    assert_eq!(farm.charged(), [5 * GIB; LIVE]);
    farm.report("a", &[], (0, NOW_MS - 1_000));
    assert_eq!(farm.charged(), [MEAN; LIVE]);
    let mut mixed = BTreeMap::from([("not a job id".to_owned(), GIB)]);
    mixed.insert(job_id(1), 30 * GIB);
    farm.engine
        .jobs_memory_heard(&host("a"), &mixed, at(NOW_MS - 1_000));
    let expected = [vec![30 * GIB], vec![MEAN; 6]].concat();
    assert_eq!(farm.charged(), expected);
}

/// Asserts a report is kept only while its job is live: once the job's allocation leaves the
/// engine's books, the next walk forgets its report, and a job placed under the same id later is
/// charged its curve (7.5 GiB, not the 30 GiB it reported) until it reports. Catches reports kept
/// for every job that ever ran.
#[test]
fn a_report_leaves_with_its_job() {
    let mut farm = Farm::new(Some(200_000));
    farm.report("a", &[1], (30 * GIB, NOW_MS - 1_000));
    assert_eq!(farm.charged(), [vec![30 * GIB], vec![MEAN; 6]].concat());
    let job = JobId::parse(&job_id(1)).unwrap();
    let held = farm.engine.book.live.remove(&job).unwrap();
    farm.charge_now();
    assert!(!farm.engine.remaining.held_now.contains_key(&job));
    farm.engine.book.live.insert(job, held);
    assert_eq!(farm.charged(), [MEAN; LIVE]);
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
