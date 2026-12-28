//! What the memory shadow counts of the host's memory sum (`docs/design/memory-over-time.md`,
//! section 2): placements the sum would have made at the same walk, sooner, or not at all, and the
//! fullest point of each host's sum `H`; what its readings later showed against it is recorded by
//! the recorder (`recorder.rs`). Walked at farm times the tests set over a host whose room holds it
//! to 20 GiB of memory, under `shadow`, so the walk books it flat and only counts. A class `rise`
//! holds 512 MiB for 40 s and then 2 GiB until its 60th second and is taught 24 runs; a class
//! `short` holds 2 GiB throughout its 20 s. A job on the host is charged its class's memory curve
//! from its age (what its runs still running held at each age ahead, a run that ended left out); a
//! queued job is tested by the same curve from age 0. A queued job here names its memory (10 GiB),
//! so its flat booking and its curve at every point from age 0 are the same figure.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, Needs};
use js_sizing::MEMORY_SLOTS;
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources, Shape};

use super::super::curve_room::LiveJob;
use crate::curves::{
    CurveSettings, Errors, HostErrors, HostMemoryShadow, RecordDefinition, RecordResource,
};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{capture_targets, queued_of, teach_memory};
use crate::sizes::{Curves, JobSizes, class_name};

/// The farm time of the first walk, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

const MIB: u64 = 1 << 20;

/// The memory the room holds host `a` to.
const ROOM: u64 = 20 * GIB;

/// What a job of `rise` running on `a` books: 12 GiB, its flat memory booking.
const RUNNING_FLAT: u64 = 12 * GIB;

/// The memory the queued job names: 10 GiB.
const NAMED: u64 = 10 * GIB;

/// A host of 88 cores and 256 GiB: the scheduler never refuses a job of these tests.
fn shape() -> Shape {
    capped_shape(88_000, 256 * GIB)
}

/// An engine in mode `curves` over host `a`.
fn engine_in(curves: Curves) -> Engine {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    engine.host_up(&host("a"), &shape(), at(0));
    engine
}

/// Teaches the classes `rise` (shaped) and `short` (flat) 24 runs each.
fn taught(engine: &mut Engine, tables: &Tables) {
    let mut rise = vec![512; 60];
    rise[40..].fill(2048);
    teach_memory(engine.sizes(), tables, ("rise", 24), &rise);
    teach_memory(engine.sizes(), tables, ("short", 24), &[2048; 20]);
}

/// Host `a` as the walks offer it, held to [`ROOM`] of memory.
fn open() -> BTreeMap<HostId, OpenHost> {
    let capacity = Capacity {
        cpu_millis: 88_000,
        memory_bytes: ROOM,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    BTreeMap::from([(host("a"), offer)])
}

/// What a running job books on `a`: 1000 m and [`RUNNING_FLAT`].
fn running_booking() -> Booked {
    Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: RUNNING_FLAT,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    }
}

/// The job `name` of the class of `class`, booked as [`running_booking`], live on `a` and `age_ms`
/// old at [`NOW_MS`], as the pass holds it: what it books.
fn running(engine: &mut Engine, name: &str, class: &JobRecord, age_ms: u64) -> Booked {
    let (job, on) = (JobId::parse(name).unwrap(), host("a"));
    let booked = running_booking();
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let held = LiveJob {
        allocation: AllocationId::from_bits([7; 16]),
        host: on,
        flat_millis: 1_000,
        memory_bytes: RUNNING_FLAT,
        memory_key: Some(JobSizes::key_of(class)),
        mean_keys: Some(JobSizes::mean_keys_of(class)),
        started_ms: Some(NOW_MS - age_ms),
        ended: None,
        cpu_keys: None,
    };
    engine.book.live.insert(job, held);
    booked
}

/// A job of nothing on `a` that started long before any reading of these tests: it books no
/// CPU and no memory and has no class, so the sum charges it 0, and it ran in every reading, so a
/// reading counts in the host term in full (a reading no job ran in is the host's own use and
/// never raises the sum). It is no lease of the room.
fn keeper(engine: &mut Engine) {
    let held = LiveJob {
        allocation: AllocationId::from_bits([8; 16]),
        host: host("a"),
        flat_millis: 0,
        memory_bytes: 0,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(0),
        ended: None,
        cpu_keys: None,
    };
    engine
        .book
        .live
        .insert(JobId::parse("keeper-job").unwrap(), held);
}

/// The queued job `id` that names [`NAMED`] of memory.
fn named(tables: &Tables, id: &str) -> JobRecord {
    let needs = Needs::Shape(Resources::new(1_000, NAMED, 0, None).unwrap());
    tables.submit_with(id, needs, 600)
}

/// Walks `queued` over `a` at `now_ms`, its room holding `booked`: where each job was placed.
fn walk(
    engine: &mut Engine,
    queued: &[JobRecord],
    booked: &[Booked],
    now_ms: u64,
) -> BTreeMap<JobId, HostId> {
    let open = open();
    let mut room = Room::of(&open, &[]);
    booked
        .iter()
        .for_each(|booked| room.add(&host("a"), *booked));
    engine.set_room(room);
    engine.heard(&host("a"), None, at(now_ms));
    let (decided, _) = engine.walk_jobs(queued, &open, at(now_ms));
    decided
        .into_iter()
        .map(|(job, on, _, _)| (job, on))
        .collect()
}

/// A reading of `a` numbered `seq` that shows `used` bytes of memory in use.
fn reading(seq: u64, used: u64) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    }
}

/// The lines of the remaining maximum among `lines`.
fn remaining_lines(lines: Vec<String>) -> Vec<String> {
    let ours = |line: &String| line.contains("remaining max");
    lines.into_iter().filter(ours).collect()
}

/// The remaining maximum's three verdicts of the view, as (same, sooner, later), and its sooner
/// milliseconds.
fn verdicts(engine: &Engine) -> ((u64, u64, u64), u64) {
    let view = engine.memory_shadow_view().unwrap();
    let counts = (
        view.remaining_same,
        view.remaining_sooner,
        view.remaining_later,
    );
    (counts, view.remaining_sooner_ms)
}

/// Asserts the sooner placement: a running job of `rise`, 50 s old, books 12 GiB flat on a host of
/// 20 GiB, so a queued job naming 10 GiB waits by the flat booking; the job is charged its class's
/// remaining row at each slot ahead (the 2 GiB its runs held at each of those ages, with no
/// margin, for the five slots until they ended at 60 s, and nothing after), the host's charge `H`
/// is the 3 GiB its fresh reading shows at those slots (the 1 GiB beyond what the job holds now,
/// by its mean row, stays at every slot) and 3 + 10 GiB fits at every slot: the first walk places
/// nothing and counts nothing, but starts the job's time. Ten seconds on, the running job has
/// ended (a job of nothing that ran in the reading takes its place, so the reading still counts in
/// full) and the placement is counted sooner by 10 000 ms and logged with the job, its class and
/// its host, and the host's charge then includes the new job's remaining row from age 0 (its
/// 10 GiB at every slot). A queued job's mean row from age 0 is what it is tested by: `rise` is
/// 512 MiB for its first 20 slots, 2 GiB for the next 10 and nothing after (its remaining row
/// from age 0 is 2 GiB for 30 slots and nothing after); `short`, 2 GiB for ten slots at age 0 (its
/// remaining row is the same), is charged what a job that outlived its runs reports (7 GiB) at
/// every slot once it is 50 s old. Catches a running job charged at its flat booking to its end,
/// a charge that does not follow the runs slot by slot, a margin kept in the charge, a placement
/// that is not counted, and a time that is not kept from the first walk.
#[test]
fn a_job_the_remaining_maximum_fits_while_the_flat_booking_refuses_is_counted_sooner() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Shadow);
    taught(&mut engine, &tables);
    let rise = queued_of(&tables, "rise-model", "rise");
    let short = queued_of(&tables, "short-model", "short");
    let (rise_key, short_key) = (JobSizes::key_of(&rise), JobSizes::key_of(&short));
    let now = at(NOW_MS);
    let rise_curve = engine
        .sizes
        .memory_charge_of(&rise_key, RUNNING_FLAT, now)
        .unwrap();
    let young = [
        vec![512 * MIB; 20],
        vec![2 * GIB; 10],
        vec![0; MEMORY_SLOTS - 30],
    ]
    .concat();
    assert_eq!(rise_curve.mean_charge(0, None), Some(young));
    let older = [vec![2 * GIB; 5], vec![0; MEMORY_SLOTS - 5]].concat();
    assert_eq!(rise_curve.mean_charge(50_000, None), Some(older));
    let short_curve = engine
        .sizes
        .memory_charge_of(&short_key, RUNNING_FLAT, now)
        .unwrap();
    let flat = [vec![2 * GIB; 10], vec![0; MEMORY_SLOTS - 10]].concat();
    assert_eq!(short_curve.mean_charge(0, None), Some(flat));
    assert_eq!(short_curve.mean_charge(50_000, Some(7 * GIB)), None);
    let waiting = named(&tables, "named-job");
    let (lines, _guard) = capture_targets();
    let booked = running(&mut engine, "rise-running", &rise, 50_000);
    engine.heard(&host("a"), Some(&reading(1, 3 * GIB)), at(NOW_MS - 1_000));
    let first = walk(
        &mut engine,
        std::slice::from_ref(&waiting),
        &[booked],
        NOW_MS,
    );
    assert_eq!(first, BTreeMap::new());
    assert_eq!(verdicts(&engine), ((0, 0, 0), 0));
    let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
    assert_eq!(seen.remaining_bytes, Some(3 * GIB));
    engine.job_failed(&JobId::parse("rise-running").unwrap());
    engine.book.live.clear();
    keeper(&mut engine);
    let second = walk(
        &mut engine,
        std::slice::from_ref(&waiting),
        &[],
        NOW_MS + 10_000,
    );
    let placed = BTreeMap::from([(waiting.id.clone(), host("a"))]);
    assert_eq!(second, placed);
    assert_eq!(verdicts(&engine), ((0, 1, 0), 10_000));
    let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
    assert_eq!(seen.remaining_bytes, Some(3 * GIB + NAMED));
    let class = class_name(&waiting);
    let line = format!(
        " INFO js_sched_placer::sizes::profile: placement curves: a job's remaining maximum would have placed it sooner job=named-job class={class} host=a sooner_ms=10000"
    );
    assert_eq!(remaining_lines(lines.taken()), [line]);
}

/// Asserts the placement the memory charge would not have made: the host holds a job of nothing
/// that ran in the reading, and its fresh reading shows 15 GiB in use while the room books nothing,
/// so the flat booking places a job naming 10 GiB, while the host's charge `H` (15 GiB at every
/// slot) and the job's 10 GiB are over the 20 GiB at the first slot; it is counted and logged as
/// later, and the host's fullest slot then holds the 25 GiB. Catches a reading left out of the
/// charge and a placement counted the same when the charge refuses it.
#[test]
fn a_placement_the_remaining_maximum_would_not_have_made_is_counted_later() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Shadow);
    let waiting = named(&tables, "named-job");
    keeper(&mut engine);
    engine.heard(&host("a"), Some(&reading(1, 15 * GIB)), at(NOW_MS - 1_000));
    let (lines, _guard) = capture_targets();
    let placed = walk(&mut engine, std::slice::from_ref(&waiting), &[], NOW_MS);
    assert_eq!(placed, BTreeMap::from([(waiting.id.clone(), host("a"))]));
    assert_eq!(verdicts(&engine), ((0, 0, 1), 0));
    let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
    assert_eq!(seen.remaining_bytes, Some(15 * GIB + NAMED));
    let class = class_name(&waiting);
    let line = format!(
        " INFO js_sched_placer::sizes::profile: placement curves: a job's remaining maximum would not have placed it on its host job=named-job class={class} host=a"
    );
    assert_eq!(remaining_lines(lines.taken()), [line]);
}

/// Asserts that a placement on a host with no fresh reading is the same and never later: with no
/// reading at all, and with a reading 16 s old (stale), the same 10 GiB job that is later on a
/// host with a 15 GiB reading is counted the same, with no line; the host has no charge
/// (`remaining_bytes` is `None`), and a reading heard after the walk meets no prediction of a
/// charge (the recorder keeps nothing for the host), though the reading is kept as the host's measured
/// memory. Catches a stale reading kept in the charge, a host with no reading charged 0 and
/// judged, and a comparison made against no charge.
#[test]
fn a_placement_on_a_host_with_no_fresh_reading_is_the_same_never_later() {
    for heard_ms in [None, Some(NOW_MS - 16_000)] {
        let tables = Tables::new();
        let mut engine = engine_in(Curves::Shadow);
        let waiting = named(&tables, "named-job");
        if let Some(heard_ms) = heard_ms {
            engine.heard(&host("a"), Some(&reading(1, 15 * GIB)), at(heard_ms));
        }
        let (lines, _guard) = capture_targets();
        let placed = walk(&mut engine, std::slice::from_ref(&waiting), &[], NOW_MS);
        assert_eq!(placed, BTreeMap::from([(waiting.id.clone(), host("a"))]));
        assert_eq!(verdicts(&engine), ((1, 0, 0), 0));
        engine.heard(&host("a"), Some(&reading(2, 20 * GIB)), at(NOW_MS + 1_000));
        let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
        assert_eq!(seen.remaining_bytes, None);
        let predictions = engine.curve_view().unwrap().predictions;
        assert_eq!(predictions.get(&host("a")), None);
        assert_eq!(seen.measured_bytes, Some(20 * GIB));
        assert_eq!(remaining_lines(lines.taken()), Vec::<String>::new());
    }
}

/// Asserts that a job the remaining maximum would not have fitted either earns no time: the room
/// books 12 GiB (no job of the engine's but a job of nothing that ran in the reading, so the
/// reading counts in full) and the host's reading shows 15 GiB, so a 10 GiB job is
/// refused by the flat booking and by the charge (25 GiB); the first walk counts nothing. Ten
/// seconds on the room is empty, the flat booking places the job, and the charge still refuses it,
/// so it is counted later, not sooner, with no sooner milliseconds. Catches a job whose first
/// refused round starts a time though the charge refused it too.
#[test]
fn a_job_the_charge_refuses_too_does_not_start_its_time() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Shadow);
    let waiting = named(&tables, "named-job");
    keeper(&mut engine);
    engine.heard(&host("a"), Some(&reading(1, 15 * GIB)), at(NOW_MS - 1_000));
    let first = walk(
        &mut engine,
        std::slice::from_ref(&waiting),
        &[running_booking()],
        NOW_MS,
    );
    assert_eq!(first, BTreeMap::new());
    assert_eq!(verdicts(&engine), ((0, 0, 0), 0));
    let second = walk(
        &mut engine,
        std::slice::from_ref(&waiting),
        &[],
        NOW_MS + 10_000,
    );
    assert_eq!(second.len(), 1);
    assert_eq!(verdicts(&engine), ((0, 0, 1), 0));
}

/// Asserts the record of a host that holds more than its charge: a host with a job of nothing that
/// ran in the readings and a fresh reading of 5 GiB has the charge 5 GiB at every offset; a reading
/// of 7 GiB 2 s after the walk meets the prediction for now, a pair of 2 GiB above it by both
/// definitions, and one of 4 GiB 2 s later meets nothing more (the predictions for 60 s ahead and
/// later are not yet at their moment); the host's record keeps the last reading and the charge's
/// peak, and no line names the remaining maximum. Catches a reading compared with the wrong charge,
/// a shortfall not summed, and a reading met twice.
#[test]
fn a_host_that_holds_more_than_its_charge_is_recorded_above_it() {
    let mut engine = engine_in(Curves::Shadow);
    keeper(&mut engine);
    engine.heard(&host("a"), Some(&reading(1, 5 * GIB)), at(NOW_MS - 1_000));
    let (lines, _guard) = capture_targets();
    walk(&mut engine, &[], &[], NOW_MS);
    let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
    assert_eq!(seen.remaining_bytes, Some(5 * GIB));
    engine.heard(&host("a"), Some(&reading(2, 7 * GIB)), at(NOW_MS + 2_000));
    engine.heard(&host("a"), Some(&reading(3, 4 * GIB)), at(NOW_MS + 4_000));
    let seen = engine.memory_shadow_view().unwrap().hosts[&host("a")];
    let expected = HostMemoryShadow {
        measured_bytes: Some(4 * GIB),
        remaining_bytes: Some(5 * GIB),
        judged: None,
        no_swap: false,
    };
    assert_eq!(seen, expected);
    let pair = Errors {
        signed: i128::from(2 * GIB),
        absolute: u128::from(2 * GIB),
        pairs: 1,
    };
    let mut recorded = HostErrors::default();
    for definition in RecordDefinition::ALL {
        recorded.add((RecordResource::Memory, 0, definition), (7 * GIB, 5 * GIB));
    }
    let predictions = engine.curve_view().unwrap().predictions;
    assert_eq!(predictions.get(&host("a")), Some(&recorded));
    let of = |definition| recorded.of(RecordResource::Memory, 0, definition);
    assert_eq!(of(RecordDefinition::Ended0), pair);
    assert_eq!(remaining_lines(lines.taken()), Vec::<String>::new());
}

/// Asserts that `off` keeps nothing of the remaining maximum: the walk that counts a later
/// placement under `shadow` (a 15 GiB reading and a 10 GiB job) places the job all the same, the
/// view is `None` and no line is logged, and a reading heard after it is kept nowhere. Catches a
/// remaining maximum judged or logged with the curves off.
#[test]
fn off_counts_and_logs_nothing_of_the_remaining_maximum() {
    let tables = Tables::new();
    let mut engine = engine_in(Curves::Off);
    let waiting = named(&tables, "named-job");
    engine.heard(&host("a"), Some(&reading(1, 15 * GIB)), at(NOW_MS - 1_000));
    let (lines, _guard) = capture_targets();
    let placed = walk(&mut engine, std::slice::from_ref(&waiting), &[], NOW_MS);
    assert_eq!(placed, BTreeMap::from([(waiting.id.clone(), host("a"))]));
    engine.heard(&host("a"), Some(&reading(2, 30 * GIB)), at(NOW_MS + 1_000));
    assert_eq!(engine.memory_shadow_view(), None);
    assert_eq!(remaining_lines(lines.taken()), Vec::<String>::new());
}
