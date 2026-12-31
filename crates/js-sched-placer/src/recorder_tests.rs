//! What the recorder keeps of a host's memory sum and what its readings later show
//! ([`super`]): a host of 256 GiB held to 20 GiB by the room, walked in mode `shadow` at farm
//! times the tests set, and read as its agent reports its memory. A host whose only job books
//! nothing and ran in the reading (see [`keeper`]) holds what its reading shows at every offset, so
//! a prediction is exactly the reading it was made from (a host with no job running holds none of
//! its own use: the reading is no job's). A
//! reading is heard at the moment it is for plus a delay; a prediction met by a reading at most
//! [`FRESH_MS`] after its moment is recorded, a later one is dropped.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, Needs};
use js_sizing::JobCurve;
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources};

use super::super::curve_room::LiveJob;
use super::{FRESH_MS, Waiting, slot, spacing_ms};
use crate::curves::{
    CurveSettings, Errors, HostErrors, MemoryCurveHosts, RECORD_OFFSETS_MS, RecordDefinition,
    RecordResource, SumView,
};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes};

/// The farm time of the first walk, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

const MIB: u64 = 1 << 20;

/// An engine in mode `curves` over host `a` of 88 cores and 256 GiB.
fn engine_in(curves: Curves) -> Engine {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    engine.host_up(&host("a"), &capped_shape(88_000, 256 * GIB), at(0));
    engine
}

/// An engine in mode `curves` over host `a` of 88 cores and 256 GiB whose memory is named for the
/// curve books, so that under `on` the walks judge it.
fn judged_engine(curves: Curves) -> Engine {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let curve = CurveSettings {
        memory_hosts: MemoryCurveHosts::new(BTreeSet::from([host("a")])),
        ..CurveSettings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(curve);
    engine.host_up(&host("a"), &capped_shape(88_000, 256 * GIB), at(0));
    engine
}

/// Host `a` as a walk offers it, held to 20 GiB of memory.
fn capped_open() -> OpenHost {
    let capacity = Capacity {
        cpu_millis: 88_000,
        memory_bytes: 20 * GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    }
}

/// Host `a` as the walks offer it, held to 20 GiB of memory.
fn open() -> BTreeMap<HostId, OpenHost> {
    BTreeMap::from([(host("a"), capped_open())])
}

/// Walks `queued` over `a` at `now_ms`: where each job was placed.
fn walk(engine: &mut Engine, queued: &[JobRecord], now_ms: u64) -> BTreeMap<JobId, HostId> {
    let open = open();
    engine.set_room(Room::of(&open, &[]));
    engine.heard(&host("a"), None, at(now_ms));
    let (decided, _) = engine.walk_jobs(queued, &open, at(now_ms));
    let placed = decided.into_iter().map(|(job, on, _, _)| (job, on));
    placed.collect()
}

/// Host `a` is heard at `at_ms` with a reading that shows `used` bytes in use (the readings of
/// the tests are as many seconds apart as their time says).
fn hear(engine: &mut Engine, used: u64, at_ms: u64) {
    let reading = NodeLoad {
        seq: at_ms,
        mono_usec: at_ms * 1_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    };
    engine.heard(&host("a"), Some(&reading), at(at_ms));
}

/// What the records of host `a` hold, none when it has none.
fn recorded(engine: &Engine) -> HostErrors {
    let view = engine.curve_view().unwrap();
    view.predictions
        .get(&host("a"))
        .cloned()
        .unwrap_or_default()
}

/// The memory a reading shows in most tests, in bytes (a figure whose fade is exact).
const READ: u64 = 5_000_000_000;

/// What a host holding only a [`keeper`] and a reading of [`READ`] is predicted to hold at each of
/// [`RECORD_OFFSETS_MS`]: the reading now, 20 thousandths of it at 60 s (the host term fades to 2%
/// by then, [`js_sizing::FADE_PERMILLE`]) and nothing from 62 s on.
const PREDICTED: [u64; 4] = [READ, 100_000_000, 0, 0];

/// An engine that has walked at [`NOW_MS`] over host `a`, heard 1 s before at a reading of
/// [`READ`], holding only a [`keeper`].
fn walked() -> Engine {
    let mut engine = engine_in(Curves::Shadow);
    keeper(&mut engine);
    hear(&mut engine, READ, NOW_MS - 1_000);
    walk(&mut engine, &[], NOW_MS);
    engine
}

/// The pairs of memory at the offset numbered `offset` as `(ended0, survivor)`.
fn pairs_of(errors: &HostErrors, offset: usize) -> (Errors, Errors) {
    let of = |definition| errors.of(RecordResource::Memory, offset, definition);
    (of(RecordDefinition::Ended0), of(RecordDefinition::Survivor))
}

/// The figures `reads` make against `predicted`, as both definitions keep them when the two
/// predicted the same: one pair for each read, in order.
fn met(reads: &[u64], predicted: u64) -> (Errors, Errors) {
    let mut errors = Errors::default();
    reads.iter().for_each(|read| errors.add(*read, predicted));
    (errors, errors)
}

/// Asserts each offset's prediction is met by the first reading at or after its moment, and
/// recorded only within [`FRESH_MS`] of it: a host whose only job is a [`keeper`] and a reading of
/// 5 000 000 000 bytes walks at [`NOW_MS`], predicting that now and 100 000 000 (2%) 60 s ahead,
/// and nothing at 300 and 900 s; a reading of 6 000 000 000 70 s on is 70 s after the moment of the
/// first (dropped, nothing recorded), 10 s after that of the second (recorded: 5 900 000 000 above,
/// by both definitions), and before the others; one of 8 000 000 000 at 315 s is 15 s after the
/// moment of the third and is recorded (8 000 000 000 above 0), the boundary being inclusive; one
/// of 4 000 000 000 15.001 s after the moment of the fourth is dropped. Each prediction is taken
/// once: a second reading after the moment meets nothing. Catches a reading compared with a
/// prediction that was not for its moment, a pair recorded however late the reading, a boundary
/// that is exclusive, and a prediction that meets two readings.
#[test]
fn a_reading_meets_the_predictions_whose_moment_it_is_at_or_after_within_fifteen_seconds() {
    let mut engine = walked();
    assert_eq!(recorded(&engine), HostErrors::default());
    hear(&mut engine, 6_000_000_000, NOW_MS + 70_000);
    let first = recorded(&engine);
    let none = (Errors::default(), Errors::default());
    assert_eq!(pairs_of(&first, 0), none);
    let one = met(&[6_000_000_000], PREDICTED[1]);
    assert_eq!(pairs_of(&first, 1), one);
    assert_eq!(
        (one.0.pairs, one.0.signed, one.0.absolute),
        (1, 5_900_000_000, 5_900_000_000)
    );
    assert_eq!(pairs_of(&first, 2), none);
    hear(&mut engine, 8_000_000_000, NOW_MS + 300_000 + FRESH_MS);
    hear(
        &mut engine,
        9_000_000_000,
        NOW_MS + 300_000 + FRESH_MS + 1_000,
    );
    let third = recorded(&engine);
    assert_eq!(pairs_of(&third, 2), met(&[8_000_000_000], 0));
    assert_eq!(pairs_of(&third, 1), one, "met once");
    hear(&mut engine, 4_000_000_000, NOW_MS + 900_000 + FRESH_MS + 1);
    let last = recorded(&engine);
    assert_eq!(pairs_of(&last, 3), none);
    assert_eq!(pairs_of(&last, 2), met(&[8_000_000_000], 0));
}

/// Asserts a reading before a prediction's moment meets nothing and leaves it waiting: a reading
/// of 7 000 000 000 30 s after the walk meets the prediction for now (30 s late, dropped) and not
/// the one for 60 s ahead, which a reading of 9 000 000 000 at 61 s then meets, 1 s after its
/// moment, recorded 8 900 000 000 above its 100 000 000. Catches a prediction taken by a reading
/// from before its moment.
#[test]
fn a_reading_before_a_predictions_moment_leaves_it_waiting() {
    let mut engine = walked();
    hear(&mut engine, 7_000_000_000, NOW_MS + 30_000);
    assert_eq!(recorded(&engine), HostErrors::default());
    hear(&mut engine, 9_000_000_000, NOW_MS + 61_000);
    let figures = met(&[9_000_000_000], PREDICTED[1]);
    assert_eq!(pairs_of(&recorded(&engine), 1), figures);
    assert_eq!(figures.0.signed, 8_900_000_000);
}

/// Asserts a walk keeps a prediction at an offset only once the last it kept there is its spacing
/// old (the larger of 15 s and a sixteenth of the offset): walks at 0, 10 s and 20 s keep, for 60
/// s ahead, one at 0 and one at 20 s (moments 60 s and 80 s) and none at 10 s; a reading of
/// 6 000 000 000 at 72 s meets the first alone (recorded), and one of 7 000 000 000 at 95 s meets
/// the second (15 s late, recorded), so the offset has two pairs. The spacing is 15 s for the
/// offsets now and 60 s, 18.75 s for 300 s and 56.25 s for 900 s. Catches a walk that keeps a
/// prediction however soon after the last, and one that waits longer than its spacing.
#[test]
fn a_walk_keeps_a_prediction_only_when_the_last_at_the_offset_is_its_spacing_old() {
    let spacings: Vec<u64> = (0..RECORD_OFFSETS_MS.len()).map(spacing_ms).collect();
    assert_eq!(spacings, [15_000, 15_000, 18_750, 56_250]);
    let mut engine = walked();
    hear(&mut engine, READ, NOW_MS + 9_000);
    walk(&mut engine, &[], NOW_MS + 10_000);
    hear(&mut engine, READ, NOW_MS + 19_000);
    walk(&mut engine, &[], NOW_MS + 20_000);
    hear(&mut engine, 6_000_000_000, NOW_MS + 72_000);
    let first = recorded(&engine);
    assert_eq!(pairs_of(&first, 1), met(&[6_000_000_000], PREDICTED[1]));
    hear(&mut engine, 7_000_000_000, NOW_MS + 95_000);
    let both = met(&[6_000_000_000, 7_000_000_000], PREDICTED[1]);
    assert_eq!(pairs_of(&recorded(&engine), 1), both);
    assert_eq!((both.0.pairs, both.0.signed), (2, 12_800_000_000));
}

/// Asserts a job the walk places on a host joins the memory predictions the host keeps by what the
/// walk charges it, so each is still met by its reading: a named job of 10 GiB (10 737 418 240
/// bytes, charged that for its life), which the room of 20 GiB takes 1 s after the walk that kept
/// the predictions, raises each by 10 GiB, and readings 2 s, 61 s, 300 s and 900 s after that walk
/// are recorded against [`PREDICTED`] plus 10 GiB at the offsets now, 60 s, 300 s and 900 s, by
/// both definitions. With no placement the same first reading is recorded against [`READ`] alone.
/// Catches a placement that drops the host's memory predictions (no reading 60, 300 or 900 s
/// ahead of a busy host is ever recorded), and a reading compared with a prediction that did not
/// charge the job placed since.
#[test]
fn a_placement_by_the_walk_raises_the_host_s_memory_predictions_by_the_job_s_charge() {
    const NAMED: u64 = 10 * GIB;
    let tables = Tables::new();
    let needs = Needs::Shape(Resources::new(1_000, NAMED, 0, None).unwrap());
    let waiting = tables.submit_with("named-job", needs, 600);
    let mut engine = walked();
    let placed = walk(&mut engine, std::slice::from_ref(&waiting), NOW_MS + 1_000);
    assert_eq!(placed, BTreeMap::from([(waiting.id.clone(), host("a"))]));
    let reads = [6_000_000_000, 16_000_000_000, 11_000_000_000, 9_000_000_000];
    let after_ms = [2_000, 61_000, 300_000, 900_000];
    for (offset, (read, after)) in reads.into_iter().zip(after_ms).enumerate() {
        hear(&mut engine, read, NOW_MS + after);
        let seen = pairs_of(&recorded(&engine), offset);
        assert_eq!(seen, met(&[read], PREDICTED[offset] + NAMED), "{offset}");
    }
    let first = met(&[6_000_000_000], READ + NAMED);
    assert_eq!(first.0.signed, -9_737_418_240);
    let mut control = walked();
    walk(&mut control, &[], NOW_MS + 1_000);
    hear(&mut control, 6_000_000_000, NOW_MS + 2_000);
    let one = met(&[6_000_000_000], READ);
    assert_eq!(pairs_of(&recorded(&control), 0), one);
    assert_eq!(one.0.signed, 1_000_000_000);
}

/// Asserts the predictions a placement by the walk raised outlive the next walk once the placed job
/// is live: a named job of 10 GiB placed 1 s after the walk that kept the predictions, then taken
/// into the live jobs as the allocations' sync takes it, and a second walk 30 s after the first,
/// leave the first walk's prediction 60 s ahead waiting, and a reading 61 s after the first walk is
/// recorded against [`PREDICTED`] plus 10 GiB there. Catches a placement left out of the jobs the
/// host's predictions knew, so that the next walk finds it as a job they did not know and drops
/// them, and no reading 60, 300 or 900 s ahead of a host that places jobs is ever recorded.
#[test]
fn the_predictions_a_placement_raised_outlive_the_next_walk_once_the_job_is_live() {
    const NAMED: u64 = 10 * GIB;
    let tables = Tables::new();
    let needs = Needs::Shape(Resources::new(1_000, NAMED, 0, None).unwrap());
    let waiting = tables.submit_with("named-job", needs, 600);
    let mut engine = walked();
    let placed = walk(&mut engine, std::slice::from_ref(&waiting), NOW_MS + 1_000);
    assert_eq!(placed, BTreeMap::from([(waiting.id.clone(), host("a"))]));
    let held = LiveJob {
        allocation: AllocationId::from_bits([9; 16]),
        host: host("a"),
        flat_millis: 1_000,
        memory_bytes: NAMED,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS + 1_000),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(waiting.id.clone(), held);
    walk(&mut engine, &[], NOW_MS + 30_000);
    hear(&mut engine, 16_000_000_000, NOW_MS + 61_000);
    let seen = pairs_of(&recorded(&engine), 1);
    assert_eq!(seen, met(&[16_000_000_000], PREDICTED[1] + NAMED));
}

/// Asserts what a placement does to the predictions a host keeps: of a host that kept, at 0, a CPU
/// and a memory prediction at each offset, a job placed at 30 s whose memory is charged 10 bytes
/// for its first 200 s, 40 for the next 100 s and nothing after raises the memory predictions by
/// 10 (the moment now, past at the placement, read at age 0), 10 (60 s, age 30 s), 40 (300 s, age
/// 270 s) and 0 (900 s, past the curve's end), by both definitions alike, and drops every CPU
/// prediction, so that the next walk keeps a CPU prediction at every offset again. Catches the
/// curve read at the offset rather than at the moment less the placement's time, a moment already
/// past read at a wrapped age, CPU predictions kept although they do not charge the job placed
/// since, and a definition left unraised.
#[test]
fn a_placement_raises_each_memory_prediction_by_the_curve_at_its_moment_and_drops_the_cpu() {
    let mut waiting = Waiting::default();
    let all = [true; RECORD_OFFSETS_MS.len()];
    waiting.keep(RecordResource::Cpu, (0, all), ([1; 4], [2; 4]));
    waiting.keep(
        RecordResource::Memory,
        (0, all),
        ([10, 20, 30, 40], [11, 21, 31, 41]),
    );
    waiting.placed(30_000, &JobCurve::new(100_000, 0, vec![10, 10, 40]));
    let memory: Vec<(u64, u64, u64)> = (0..RECORD_OFFSETS_MS.len())
        .flat_map(|offset| waiting.queues[slot(RecordResource::Memory, offset)].iter())
        .map(|predicted| (predicted.for_ms, predicted.ended0, predicted.survivor))
        .collect();
    assert_eq!(
        memory,
        [
            (0, 20, 21),
            (60_000, 30, 31),
            (300_000, 70, 71),
            (900_000, 40, 41)
        ]
    );
    for offset in 0..RECORD_OFFSETS_MS.len() {
        assert!(waiting.queues[slot(RecordResource::Cpu, offset)].is_empty());
    }
    assert_eq!(waiting.due(RecordResource::Cpu, 30_000), all);
    assert_eq!(
        waiting.due(RecordResource::Memory, 30_000),
        [true, true, true, false]
    );
}

/// A job `keeper` on `a` that books nothing of memory, has no class, and started 60 s before
/// [`NOW_MS`], before any reading of the tests: it holds 0 bytes, and it ran in every reading, so a
/// reading counts in full as the host's use beyond the jobs, as the reading of a host with a job
/// running does.
fn keeper(engine: &mut Engine) {
    let (job, on) = (JobId::parse("keeper").unwrap(), host("a"));
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: 0,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let held = LiveJob {
        allocation: AllocationId::from_bits([8; 16]),
        host: on,
        flat_millis: 1_000,
        memory_bytes: 0,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - 60_000),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(job, held);
}

/// A job `name` of `class` that another server placed on `a`, `age_ms` old at [`NOW_MS`], booked 1
/// GiB: the engine finds it among the host's jobs without having placed it.
fn found(engine: &mut Engine, name: &str, class: Option<&JobRecord>, age_ms: u64) {
    let (job, on) = (JobId::parse(name).unwrap(), host("a"));
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let held = LiveJob {
        allocation: AllocationId::from_bits([7; 16]),
        host: on,
        flat_millis: 1_000,
        memory_bytes: GIB,
        memory_key: class.map(JobSizes::key_of),
        mean_keys: class.map(JobSizes::mean_keys_of),
        started_ms: Some(NOW_MS - age_ms),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(job, held);
}

/// Asserts a job the walks find on a host that its predictions did not know drops them: a job
/// found on `a` by the walk 20 s after the one that kept the predictions means a reading of
/// 6 000 000 000 at 72 s, which meets the prediction for 60 s ahead of the first walk when no job
/// appeared (recorded), meets nothing; the walk that found it kept its own predictions, and
/// the next walk, at 40 s, finds the same job and keeps its own again, so that a reading at 100 s
/// is the moment of the second's prediction for 60 s ahead (the first's, for 80 s, is 20 s late and
/// dropped): one pair. Catches a reading compared with a prediction made before a job that is in
/// the reading came to the host, and a job that is found again and drops what it did not drop
/// before.
#[test]
fn a_job_found_on_the_host_that_its_predictions_did_not_know_drops_them() {
    let mut control = walked();
    walk(&mut control, &[], NOW_MS + 20_000);
    hear(&mut control, 6_000_000_000, NOW_MS + 72_000);
    let one = met(&[6_000_000_000], PREDICTED[1]);
    assert_eq!(pairs_of(&recorded(&control), 1), one);

    let mut engine = walked();
    found(&mut engine, "another-servers", None, 3_000);
    walk(&mut engine, &[], NOW_MS + 20_000);
    hear(&mut engine, 6_000_000_000, NOW_MS + 72_000);
    assert_eq!(recorded(&engine), HostErrors::default());
    walk(&mut engine, &[], NOW_MS + 40_000);
    hear(&mut engine, 7_000_000_000, NOW_MS + 100_000);
    let kept = pairs_of(&recorded(&engine), 1);
    assert_eq!(
        (kept.0.pairs, kept.1.pairs),
        (1, 1),
        "the prediction of the walk at 40 s"
    );
}

/// Asserts a commit on the host outside the walk, of a whole-host job, drops what it waits for, and
/// so does a walk that does not offer the host: with a prediction for now waiting (5 000 000 000
/// bytes), a reading of 6 000 000 000 2 s later meets nothing after either, where the same reading
/// with neither is recorded, 1 000 000 000 above. Catches a reading compared with a prediction of
/// a host that holds a whole-host job or that the walks no longer offer.
#[test]
fn a_whole_host_commit_and_a_walk_that_does_not_offer_the_host_drop_its_predictions() {
    let mut control = walked();
    walk(&mut control, &[], NOW_MS + 1_000);
    hear(&mut control, 6_000_000_000, NOW_MS + 2_000);
    assert_eq!(
        pairs_of(&recorded(&control), 0),
        met(&[6_000_000_000], READ)
    );

    let mut whole = walked();
    whole.room_add(&host("a"), Booked::WholeHost);
    hear(&mut whole, 6_000_000_000, NOW_MS + 2_000);
    assert_eq!(recorded(&whole), HostErrors::default());

    let mut away = walked();
    away.set_room(Room::of(&BTreeMap::new(), &[]));
    away.walk_jobs(&[], &BTreeMap::new(), at(NOW_MS + 1_000));
    hear(&mut away, 6_000_000_000, NOW_MS + 2_000);
    assert_eq!(recorded(&away), HostErrors::default());
}

/// Asserts a host with no reading has no predictions to meet: a walk over a host nothing has been
/// heard from keeps none, so a reading 70 s on has nothing to be compared with and the host has
/// no record. Catches a prediction made of a host whose memory is not read.
#[test]
fn a_host_with_no_reading_keeps_no_predictions() {
    let mut engine = engine_in(Curves::Shadow);
    walk(&mut engine, &[], NOW_MS);
    hear(&mut engine, 6 * GIB, NOW_MS + 70_000);
    assert_eq!(recorded(&engine), HostErrors::default());
}

/// Asserts the records are only of a host the engine knows: after the host is gone and a walk,
/// the view holds nothing of it, and what it recorded before is not kept for a host that comes
/// back under its name. The [`keeper`] is let go before the host, as a host the engine still holds
/// a job on is not forgotten. Catches records of a host that no longer exists in `/metrics`.
#[test]
fn a_host_the_engine_forgets_leaves_the_records() {
    let mut engine = walked();
    hear(&mut engine, 6_000_000_000, NOW_MS + 2_000);
    let view = engine.curve_view().unwrap();
    assert_eq!(view.predictions.keys().collect::<Vec<_>>(), [&host("a")]);
    let keeper = JobId::parse("keeper").unwrap();
    engine.job_failed(&keeper);
    engine.book.live.remove(&keeper);
    engine.host_gone(&host("a"));
    engine.walk_jobs(&[], &BTreeMap::new(), at(NOW_MS + 20_000));
    let view = engine.curve_view().unwrap();
    assert_eq!(view.predictions, BTreeMap::new());
}

/// Asserts nothing is kept with the curves off: a walk and readings leave no view. Catches a
/// recorder that runs under `off`.
#[test]
fn off_keeps_no_predictions() {
    let mut engine = engine_in(Curves::Off);
    hear(&mut engine, 5 * GIB, NOW_MS - 1_000);
    walk(&mut engine, &[], NOW_MS);
    hear(&mut engine, 6 * GIB, NOW_MS + 2_000);
    assert!(engine.sched().load_counters().readings_accepted > 0);
    assert_eq!(engine.curve_view(), None);
}

/// Teaches `class` a run `id` of `points` MiB, `every` seconds a point, ending at `end_ms` on the
/// clock of the history (the run is made in a store of its own, so that its end is exactly
/// `end_ms`).
fn teach_one(
    engine: &mut Engine,
    (id, class): (&str, &str),
    (every, points): (u32, &[u32]),
    end_ms: u64,
) {
    let secs = u64::try_from(points.len()).unwrap() * u64::from(every);
    let own = Tables::new();
    own.set_ms(end_ms - secs * 1_000);
    let job = memory_run_at(&own, (id, class), (every, points));
    assert!(engine.sizes().observe(&job, run_booking()), "{id}");
}

/// Asserts the two definitions differ where a class's runs end at different points: `mixed` was
/// run 12 times for 50 s at 1 GiB and 12 times for 120 s at 3 GiB, all ending within a step of the
/// weight's decay (so they weigh the same). A job of it 10 s old, on a host whose reading is 2 GiB,
/// is predicted by `ended0` (a run that has ended counts 0) at 2 GiB now (the mean of the two kinds
/// of run at that age), 1.5 GiB at 60 s ahead (the age of 70 s, which only the long runs reached:
/// 12 of 24 at 3 GiB) and 0 beyond the runs; by `survivor` at 3 GiB now (a young job is charged
/// the runs that go on: the largest of the mean of all 24 runs, 2 GiB, and of the 12 long ones,
/// 3 GiB), 3 GiB at 60 s ahead and 0 beyond. The host's reading of 2 GiB is 1 GiB below the
/// survivor curve now, and that term fades to 2% by 60 s, so `survivor` is predicted 3 GiB less
/// 2% of 1 GiB (21 474 836 bytes) at 60 s. Readings of 2 GiB at each moment give the pairs: now
/// `ended0` and `survivor` are both met (the host term brings the sum to the reading), at 60 s
/// `ended0` reads 0.5 GiB above and `survivor` 1 GiB less 21 474 836 bytes below. Catches a
/// survivor definition that is the other's (a mean of the runs still running, 2 GiB now), a run
/// that ended counted by its last point, and a definition that is not kept apart from the other.
#[test]
fn the_definitions_differ_where_the_runs_of_a_class_end_at_different_times() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Shadow);
    for at_run in 0..12u64 {
        let end = NOW_MS - 1_000 - at_run * 1_000;
        let (short, long) = (format!("short-{at_run}"), format!("long-{at_run}"));
        teach_one(&mut engine, (&short, "mixed"), (1, &[1024; 50]), end);
        teach_one(&mut engine, (&long, "mixed"), (1, &[3072; 120]), end - 500);
    }
    let class = queued_of(&tables, "model", "mixed");
    found(&mut engine, "running", Some(&class), 10_000);
    hear(&mut engine, 2 * GIB, NOW_MS - 1_000);
    walk(&mut engine, &[], NOW_MS);
    for (delay, read) in [
        (0, 2 * GIB),
        (60_000, 2 * GIB),
        (300_000, 2 * GIB),
        (900_000, 2 * GIB),
    ] {
        let at_ms = NOW_MS + delay + 1_000;
        let reading = NodeLoad {
            seq: at_ms,
            mono_usec: at_ms * 1_000,
            memory_working_set_bytes: read,
            jobs_memory_bytes: Some(read),
            ..NodeLoad::default()
        };
        engine.heard(&host("a"), Some(&reading), at(at_ms));
    }
    let errors = recorded(&engine);
    let signed = |offset| {
        let (ended0, survivor) = pairs_of(&errors, offset);
        (ended0.signed, survivor.signed, ended0.pairs, survivor.pairs)
    };
    let gib = i128::from(GIB);
    assert_eq!(signed(0), (0, 0, 1, 1));
    assert_eq!(signed(1), (gib / 2, -gib + gib / 50, 1, 1));
    assert_eq!(signed(2), (2 * gib, 2 * gib, 1, 1));
    assert_eq!(signed(3), (2 * gib, 2 * gib, 1, 1));
}

/// Asserts what `/metrics` is handed of a host's memory is the sum the walk judged it by, and only
/// when the walk judged it: a host whose only job is a [`keeper`] and a reading of 5 000 000 000
/// bytes, named for memory under `on`, is handed the sum 5 000 000 000 now, which is also its
/// largest total, at the offset 0; under `shadow`, which books nothing by curve, none is handed.
/// Catches a sum handed for a host whose memory is booked flat, and a sum now that is not the
/// reading's.
#[test]
fn the_sum_handed_to_metrics_is_the_one_the_walk_judged_the_host_by() {
    for (curves, expected) in [
        (
            Curves::On,
            Some(SumView {
                now: READ,
                max: READ,
                max_offset_ms: 0,
            }),
        ),
        (Curves::Shadow, None),
    ] {
        let mut engine = judged_engine(curves);
        keeper(&mut engine);
        hear(&mut engine, READ, NOW_MS - 1_000);
        walk(&mut engine, &[], NOW_MS);
        let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
        assert_eq!(seen.judged, expected, "{curves:?}");
    }
}

/// Asserts the memory sum handed to `/metrics` charges a job at least its report, not the reading
/// or the flat bookings: host `a`, judged by curve, holds a job of `flat` (one run of 1000 MiB for
/// 60 s) 10 s old whose agent reports 800 MiB, 200 MiB below its curve, beside a lease that is no
/// job of 2 GiB (`L`), and a reading of 2.5 GiB that saw the job. The host term is 2560 less 800
/// less 2048 MiB, minus 288 MiB. The report is below the curve, so the job's term is its curve, 1000
/// MiB, for the 50 s it has left: the sum now is 1000 MiB, `L` and the host term, 2760 MiB
/// (2 894 069 760 bytes), where the flat bookings say 3 GiB. The host term fades ahead, so the sum
/// rises to 1000 MiB, `L` and 2048 MiB less 68 thousandths of 288 MiB, 3 175 524 336 bytes, at 48 s,
/// the last two seconds the curve holds the job; at 50 s the job's curve ends and the total falls.
/// The view says 2 894 069 760 now, 3 175 524 336 at most and 48 000 ms the first offset of it.
/// Catches a report that lowers the term below the curve (2560 MiB now), a figure handed from the
/// reading or from the flat bookings, a report that is not subtracted from the host term, and a
/// largest total or its offset taken at another point of the walk.
#[test]
fn the_memory_sum_handed_to_metrics_charges_a_job_its_curve_when_its_report_is_below_it() {
    let tables = Tables::new();
    let mut engine = judged_engine(Curves::On);
    teach_one(
        &mut engine,
        ("run", "flat"),
        (1, &[1000; 60]),
        NOW_MS - 1_000,
    );
    let class = queued_of(&tables, "model", "flat");
    found(&mut engine, "running", Some(&class), 10_000);
    let lease = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: 2 * GIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    let other = JobId::parse("another-lease").unwrap();
    engine.take_job(&other, &host("a"), lease, Vec::new(), false);
    let reported = BTreeMap::from([("running".to_owned(), 800 * MIB)]);
    engine.jobs_memory_heard(&host("a"), &reported, at(NOW_MS - 1_000));
    let reading = NodeLoad {
        seq: 1,
        mono_usec: 1_000,
        memory_working_set_bytes: 2560 * MIB,
        ..NodeLoad::default()
    };
    engine.heard(&host("a"), Some(&reading), at(NOW_MS - 1_000));
    let open = BTreeMap::from([(host("a"), capped_open())]);
    engine.set_room(Room::of(&open, &[]));
    engine.walk_jobs(&[], &open, at(NOW_MS));
    let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
    let expected = SumView {
        now: 2_894_069_760,
        max: 3_175_524_336,
        max_offset_ms: 48_000,
    };
    assert_eq!(seen.judged, Some(expected));
    assert_eq!(seen.remaining_bytes, Some(3_175_524_336));
    assert_ne!(expected.now, 3 * GIB, "the flat bookings");
}

/// Asserts the figures of a host are kept for the four offsets of [`RECORD_OFFSETS_MS`] only: a
/// pair counted at the offset numbered 4, or one far beyond, changes nothing, and what is asked of
/// them is nothing, while a pair at the last offset (3) is kept and read back, and the other
/// resource and definition at it are untouched. Catches a pair counted into another offset's
/// figures, and a read of an offset the recorder never predicts at that is anything but nothing.
#[test]
fn the_figures_of_an_offset_the_recorder_does_not_predict_at_hold_nothing() {
    let mut errors = HostErrors::default();
    let last = (RecordResource::Memory, RECORD_OFFSETS_MS.len() - 1);
    errors.add((last.0, last.1, RecordDefinition::Survivor), (9, 4));
    let kept = errors.clone();
    for beyond in [RECORD_OFFSETS_MS.len(), usize::MAX] {
        for resource in RecordResource::ALL {
            for definition in RecordDefinition::ALL {
                errors.add((resource, beyond, definition), (9, 4));
                assert_eq!(errors.of(resource, beyond, definition), Errors::default());
            }
        }
    }
    assert_eq!(errors, kept);
    let seen = errors.of(last.0, last.1, RecordDefinition::Survivor);
    assert_eq!((seen.signed, seen.absolute, seen.pairs), (5, 5, 1));
    let other = errors.of(last.0, last.1, RecordDefinition::Ended0);
    assert_eq!(other, Errors::default());
    let cpu = errors.of(RecordResource::Cpu, last.1, RecordDefinition::Survivor);
    assert_eq!(cpu, Errors::default());
}

/// Asserts a host whose agent has gone silent does not keep a prediction for every walk: host `a`,
/// judged by curve (charged by its last reading however old), heard once, is walked every 20 s for 2000 s with no reading after, and keeps only the
/// predictions a reading could still meet in time (at most [`FRESH_MS`] past their moment): of
/// memory, 1 for now (the last walk's), 4 for 60 s ahead (walks from 1940 s), 16 for 300 s ahead
/// (walks from 1700 s) and 15 for 900 s ahead (every third walk, 56.25 s spaced, from 1140 s).
/// Catches predictions kept for ever by a host nothing is heard from.
#[test]
fn a_silent_host_keeps_only_the_predictions_a_reading_could_still_meet() {
    let mut engine = judged_engine(Curves::On);
    hear(&mut engine, READ, NOW_MS - 1_000);
    walk(&mut engine, &[], NOW_MS);
    for step in 1..=100 {
        walk(&mut engine, &[], NOW_MS + step * 20_000);
    }
    let (_, waiting) = &engine.records.hosts[&host("a")];
    let kept: Vec<usize> = (0..RECORD_OFFSETS_MS.len())
        .map(|offset| waiting.queues[slot(RecordResource::Memory, offset)].len())
        .collect();
    assert_eq!(kept, [1, 4, 16, 15]);
}

/// Asserts a memory prediction is what the jobs' readings would show, without what the host holds
/// outside its jobs, which those readings do not hold: on host `a` with no cap on its jobs and a
/// swap behind them, holding only a [`keeper`], read to have held [`READ`] in its jobs and 66 GB
/// outside them, the walk's sum is the two together now, and a reading of [`READ`] in the jobs
/// with the same 66 GB outside them 1 s later meets the prediction for now exactly, by both
/// definitions. Catches the figure outside the jobs left in the predictions, which recorded every
/// such host as holding 66 GB less than predicted.
#[test]
fn a_prediction_leaves_out_what_the_host_holds_outside_its_jobs() {
    const OUTSIDE: u64 = 66_000_000_000;
    let settings = Settings {
        curves: Curves::Shadow,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    let caps = BTreeMap::from([
        ("arch".to_owned(), "x86_64".to_owned()),
        (js_caps::SWAP_BYTES.to_owned(), (64 * GIB).to_string()),
        (js_caps::ZSWAP.to_owned(), js_caps::FLAG_SET.to_owned()),
    ]);
    let resources = Resources::new(88_000, 256 * GIB, 0, None).unwrap();
    engine.host_up(&host("a"), &js_types::Shape::new(resources, caps), at(0));
    keeper(&mut engine);
    let hear_parts = |engine: &mut Engine, at_ms: u64| {
        let reading = NodeLoad {
            seq: at_ms,
            mono_usec: at_ms * 1_000,
            memory_working_set_bytes: READ + OUTSIDE,
            jobs_memory_bytes: Some(READ),
            nonjob_memory_bytes: Some(OUTSIDE),
            ..NodeLoad::default()
        };
        engine.heard(&host("a"), Some(&reading), at(at_ms));
    };
    hear_parts(&mut engine, NOW_MS - 1_000);
    walk(&mut engine, &[], NOW_MS);
    assert_eq!(
        engine.remaining.charges[&host("a")].total_at(0),
        READ + OUTSIDE
    );
    hear_parts(&mut engine, NOW_MS + 1_000);
    assert_eq!(pairs_of(&recorded(&engine), 0), met(&[READ], READ));
}
