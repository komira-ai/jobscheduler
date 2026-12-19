//! What each memory prediction later met (`docs/design/memory-host-charge.md`, section 6, step
//! A): a host's charge `H(k)` against its first reading at or after the moment slot `k` is for,
//! and a running job's row against its own first report, by what the walk charged (`today`: the
//! charge the walk kept, each job over the rest of its life) and by the mean charge step A
//! computes itself (`mean`), at the slots of [`HELD_SLOTS`].
//!
//! Walked at farm times the tests set over a host `a` whose room holds it to 20 GiB. A class
//! `rise` holds 512 MiB for 40 s and then 2 GiB until its 60th second and is taught 24 runs; a
//! class `plain` is taught nothing. A running job books 12 GiB flat. The walk's charge of a `rise`
//! job 50 s old is 2 GiB for the five slots until its runs ended at 60 s and nothing after, as is
//! its mean charge (no run grows after 50 s, so the rest of its life holds what its age does); a
//! job of `plain` is charged by the walk its client's mean peak, 2 GiB (the client's history
//! holds the runs of `rise`), and by step A its 12 GiB flat booking.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, Needs};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources};

use super::super::curve_room::LiveJob;
use crate::curves::{CurveSettings, HELD_SLOTS, HeldCount, HeldPairs};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{queued_of, teach_memory};
use crate::sizes::{Curves, JobSizes};
use crate::telemetry::RatioHistogram;

/// The farm time of the first walk, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The memory the room holds host `a` to.
const ROOM: u64 = 20 * GIB;

/// What a running job books on `a`: 12 GiB, its flat memory booking.
const RUNNING_FLAT: u64 = 12 * GIB;

/// An engine under `--placement-curves shadow` over host `a`, with `rise` taught 24 runs.
fn shadowed() -> (Engine, Tables) {
    let settings = Settings {
        curves: Curves::Shadow,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    engine.host_up(&host("a"), &capped_shape(88_000, 256 * GIB), at(0));
    let tables = Tables::new();
    let mut rise = vec![512; 60];
    rise[40..].fill(2048);
    teach_memory(engine.sizes(), &tables, ("rise", 24), &rise);
    (engine, tables)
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

/// The job `name` of `class`'s class, booked 1000 m and [`RUNNING_FLAT`], live on `a` and
/// `age_ms` old at [`NOW_MS`]: what it books.
fn running(engine: &mut Engine, name: &str, class: &JobRecord, age_ms: u64) -> Booked {
    let (job, on) = (JobId::parse(name).unwrap(), host("a"));
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: RUNNING_FLAT,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let held = LiveJob {
        allocation: AllocationId::from_bits([7; 16]),
        host: on,
        flat_millis: 1_000,
        memory_bytes: RUNNING_FLAT,
        memory_key: Some(JobSizes::key_of(class)),
        mean_keys: Some(JobSizes::mean_keys_of(class)),
        started_ms: Some(NOW_MS - age_ms),
        cpu_keys: None,
    };
    engine.book.live.insert(job, held);
    booked
}

/// Walks `queued` over `a` at `now_ms`, its room holding `booked`: how many jobs it placed.
fn walk(engine: &mut Engine, queued: &[JobRecord], booked: &[Booked], now_ms: u64) -> usize {
    let open = open();
    let mut room = Room::of(&open, &[]);
    booked
        .iter()
        .for_each(|booked| room.add(&host("a"), *booked));
    engine.set_room(room);
    engine.heard(&host("a"), None, at(now_ms));
    let (decided, _) = engine.walk_jobs(queued, &open, at(now_ms));
    decided.len()
}

/// Hears a reading of `a` numbered `seq` showing `used` bytes in use, at `at_ms`.
fn read(engine: &mut Engine, (seq, used): (u64, u64), at_ms: u64) {
    let load = NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    };
    engine.heard(&host("a"), Some(&load), at(at_ms));
}

/// Hears a beat of `a` at `at_ms` reporting what each of `jobs` holds, in bytes.
fn report(engine: &mut Engine, jobs: &[(&str, u64)], at_ms: u64) {
    let memory = jobs.iter().map(|(job, bytes)| ((*job).to_owned(), *bytes));
    engine.jobs_memory_heard(&host("a"), &memory.collect(), at(at_ms));
}

/// The pairs of `a`: its host's, or its jobs' when `jobs` is set; all empty when it has none.
fn pairs(engine: &Engine, jobs: bool) -> HeldPairs {
    let held = engine.memory_shadow_view().unwrap().held;
    let of = if jobs { held.jobs } else { held.hosts };
    of.get(&host("a")).cloned().unwrap_or_default()
}

/// A record of pairs whose held over predicted were `permilles`, the pairs above summing
/// `above_bytes` beyond their predictions in `above` pairs.
fn count(permilles: &[u64], (above, above_bytes): (u64, u64)) -> HeldCount {
    let mut ratio = RatioHistogram::default();
    permilles
        .iter()
        .for_each(|permille| ratio.observe(*permille));
    HeldCount {
        ratio,
        above,
        above_bytes,
    }
}

/// The index of slot `k` in [`HELD_SLOTS`].
fn at_slot(k: usize) -> usize {
    HELD_SLOTS.iter().position(|slot| *slot == k).unwrap()
}

/// Asserts the pairs of a scripted curve and readings, exactly: a `rise` job 50 s old, with no
/// report, on a host whose fresh reading shows 3 GiB. The mean charge is the job's 2 GiB plus the
/// 1 GiB the reading shows beyond it, 3 GiB at slot 0, and that 1 GiB alone at slot 8 (16 s
/// ahead), when every run of the class had ended; the walk's memory sum, which fades the reading's
/// 1 GiB over 62 s, is the same 3 GiB at slot 0 and 0.2 GiB at slot 8. A walk 1 s later keeps
/// nothing more (its slots are not due). A reading of 4 GiB 2 s after the walk meets slot 0 alone:
/// held over predicted 1.333, above by 1 GiB; a reading of 2 GiB 17 s after the walk meets slot 8:
/// 2 over the mean charge, above by 1 GiB, and 9.999 over the sum's 0.2 GiB, above by 1.8 GiB. No
/// later slot is met and no job pair is recorded. Catches a pair taken
/// against another slot's or another walk's prediction, a residual that is not the reading beyond
/// the job's charge, a slot kept at every walk, and a reading that meets a moment it is before.
#[test]
fn a_scripted_curve_and_readings_record_the_exact_pairs() {
    let (mut engine, tables) = shadowed();
    let rise = queued_of(&tables, "rise-model", "rise");
    let booked = running(&mut engine, "rise-running", &rise, 50_000);
    read(&mut engine, (1, 3 * GIB), NOW_MS - 1_000);
    walk(&mut engine, &[], &[booked], NOW_MS);
    walk(&mut engine, &[], &[booked], NOW_MS + 1_000);
    read(&mut engine, (2, 4 * GIB), NOW_MS + 2_000);
    read(&mut engine, (3, 2 * GIB), NOW_MS + 17_000);
    let mut expected = HeldPairs::default();
    expected.today[0] = count(&[1_333], (1, GIB));
    expected.mean[0] = count(&[1_333], (1, GIB));
    expected.today[at_slot(8)] = count(&[9_999], (1, 2 * GIB - 214_748_365));
    expected.mean[at_slot(8)] = count(&[2_000], (1, GIB));
    assert_eq!(pairs(&engine, false), expected);
    assert_eq!(pairs(&engine, true), HeldPairs::default());
}

/// Asserts that a placement since a prediction excludes its pair, two ways. A walk on a host
/// whose fresh reading shows 5 GiB and holds no job predicts 5 GiB; a walk 1 s later places a
/// job naming 10 GiB there, so a reading of 7 GiB 2 s after the first walk is met only by the
/// second walk's prediction, 15 GiB by both charges (held over predicted 0.466, not above),
/// never by the first's 5 GiB. Likewise when the second walk finds a job of the class `plain`
/// (no kept run, no sample of its own) on the host that another server placed: the walk charges it
/// its client's mean peak, 2 GiB, and the 3 GiB the reading shows beyond it, so `H(0)` is the
/// reading, 5 GiB, and the reading of 7 GiB meets it (1.4, above by 2 GiB); step A's mean charge
/// charges it its 12 GiB flat booking, which the reading shows nothing beyond, so it meets 12 GiB
/// (0.583, not above). Catches a prediction kept past a
/// placement on its host, a job placed elsewhere and found by the walks left out of the rule, and
/// a placed job missing from the mean charge.
#[test]
fn a_placement_since_the_prediction_excludes_its_pair() {
    let (mut engine, tables) = shadowed();
    let needs = Needs::Shape(Resources::new(1_000, 10 * GIB, 0, None).unwrap());
    let named = tables.submit_with("named-job", needs, 600);
    read(&mut engine, (1, 5 * GIB), NOW_MS - 1_000);
    walk(&mut engine, &[], &[], NOW_MS);
    assert_eq!(walk(&mut engine, &[named], &[], NOW_MS + 1_000), 1);
    read(&mut engine, (2, 7 * GIB), NOW_MS + 2_000);
    let mut expected = HeldPairs::default();
    expected.today[0] = count(&[466], (0, 0));
    expected.mean[0] = count(&[466], (0, 0));
    assert_eq!(pairs(&engine, false), expected);

    let (mut engine, tables) = shadowed();
    let plain = queued_of(&tables, "plain-model", "plain");
    read(&mut engine, (1, 5 * GIB), NOW_MS - 1_000);
    walk(&mut engine, &[], &[], NOW_MS);
    let booked = running(&mut engine, "placed-elsewhere", &plain, 50_000);
    walk(&mut engine, &[], &[booked], NOW_MS + 1_000);
    read(&mut engine, (2, 7 * GIB), NOW_MS + 2_000);
    let mut expected = HeldPairs::default();
    expected.today[0] = count(&[1_400], (1, 2 * GIB));
    expected.mean[0] = count(&[583], (0, 0));
    assert_eq!(pairs(&engine, false), expected);
}

/// Asserts that a reading older than `FRESH_MS` records nothing. A host whose last reading is
/// 16 s old at the walk has no charge, so it keeps no prediction and a fresh reading after the
/// walk records nothing. A host with a fresh reading of 5 GiB at the walk keeps 5 GiB at each
/// slot; its first reading after slot 0's moment comes 15.001 s after it, so slot 0 is dropped
/// unrecorded, while a reading exactly 15 s after slot 8's moment (16 s ahead) is recorded:
/// 6 GiB, held over predicted 1.2 and above by 1 GiB by the mean charge, and over the sum's 1 GiB
/// (the 5 GiB faded to a fifth) 6, above by 5 GiB. Catches a stale reading
/// kept in a charge, a prediction compared with a reading long after its moment, and a bound
/// that is not inclusive.
#[test]
fn a_reading_older_than_fresh_ms_records_nothing() {
    let (mut engine, _) = shadowed();
    read(&mut engine, (1, 5 * GIB), NOW_MS - 16_000);
    walk(&mut engine, &[], &[], NOW_MS);
    read(&mut engine, (2, 6 * GIB), NOW_MS + 2_000);
    let held = engine.memory_shadow_view().unwrap().held;
    assert_eq!(held.hosts.get(&host("a")), None);

    let (mut engine, _) = shadowed();
    read(&mut engine, (1, 5 * GIB), NOW_MS - 1_000);
    walk(&mut engine, &[], &[], NOW_MS);
    read(&mut engine, (2, 6 * GIB), NOW_MS + 15_001);
    assert_eq!(pairs(&engine, false), HeldPairs::default());
    read(&mut engine, (3, 6 * GIB), NOW_MS + 31_000);
    let mut expected = HeldPairs::default();
    expected.today[at_slot(8)] = count(&[6_000], (1, 5 * GIB));
    expected.mean[at_slot(8)] = count(&[1_200], (1, GIB));
    assert_eq!(pairs(&engine, false), expected);
}

/// Asserts that a host's prediction and the reading it meets both count the host's swap in use
/// beside its non-file memory. A host with no job, whose fresh reading shows 1 GiB of non-file
/// memory and 1 GiB of swap in use, is predicted 2 GiB at each slot by both charges; a reading
/// 2 s after the walk of 1 GiB and 2 GiB of swap meets slot 0 alone: 3 GiB held over 2 GiB
/// predicted, 1.5, above by 1 GiB. `/metrics`'s measured figure of the host stays its non-file
/// memory, 1 GiB. Catches a prediction or a met reading that leaves the swap out (0.5 and not
/// above, or 3 and above by 2 GiB), and a measured figure that takes the swap in.
#[test]
fn the_prediction_and_the_reading_it_meets_both_count_swap_in_use() {
    let (mut engine, _) = shadowed();
    let read_swapped = |engine: &mut Engine, (seq, used, swapped): (u64, u64, u64), at_ms| {
        let load = NodeLoad {
            seq,
            mono_usec: seq * 5_000_000,
            memory_working_set_bytes: used,
            host_swap_used_bytes: swapped,
            ..NodeLoad::default()
        };
        engine.heard(&host("a"), Some(&load), at(at_ms));
    };
    read_swapped(&mut engine, (1, GIB, GIB), NOW_MS - 1_000);
    walk(&mut engine, &[], &[], NOW_MS);
    read_swapped(&mut engine, (2, GIB, 2 * GIB), NOW_MS + 2_000);
    let mut expected = HeldPairs::default();
    expected.today[0] = count(&[1_500], (1, GIB));
    expected.mean[0] = count(&[1_500], (1, GIB));
    assert_eq!(pairs(&engine, false), expected);
    let view = engine.memory_shadow_view().unwrap();
    let measured = view
        .hosts
        .get(&host("a"))
        .and_then(|seen| seen.measured_bytes);
    assert_eq!(measured, Some(GIB));
}

/// Asserts the jobs' series: each running job's row at the walk against its own later reports.
/// A `rise` job 50 s old that reports 1 GiB is charged 2 GiB at slot 0 and 0 at slot 8, where none
/// of its class's runs still ran, by the mean charge; the walk's sum has its report, 1 GiB, at
/// slot 0 and 0 at slot 8, the report's correction faded away. A `rise` job 70 s old, past every
/// kept run, that reports 3 GiB is charged its report at every slot by the mean charge, and by
/// the sum its report at slot 0 and its class's flat 2 GiB plus the correction's remaining fifth,
/// 2.2 GiB, at slot 8. A job
/// 0.5 s old reports nothing and records nothing; a report of a job no walk kept is left out.
/// Reports 2 s after the walk (2.5 GiB and 4 GiB) meet slot 0: 1.25 (above by 0.5 GiB) and 1.333
/// (above by 1 GiB); reports 17 s after the walk (1.5 GiB and 3 GiB) meet slot 8: a prediction of
/// 0, taken as one byte, above by 1.5 GiB, and 1. The host's own pairs are not the jobs'. Catches
/// a job's report compared with its host's charge, a job that outlived its class charged 0 or its
/// 12 GiB flat booking, a report carried past its class's runs, and an untracked job recorded.
#[test]
fn each_running_job_records_its_row_against_its_own_reports() {
    let (mut engine, tables) = shadowed();
    let rise = queued_of(&tables, "rise-model", "rise");
    let booked = [
        running(&mut engine, "rise-running", &rise, 50_000),
        running(&mut engine, "rise-old", &rise, 70_000),
        running(&mut engine, "rise-young", &rise, 500),
    ];
    read(&mut engine, (1, 40 * GIB), NOW_MS - 1_000);
    report(
        &mut engine,
        &[("rise-running", GIB), ("rise-old", 3 * GIB)],
        NOW_MS - 500,
    );
    walk(&mut engine, &[], &booked, NOW_MS);
    let reports = [
        ("rise-running", 5 * GIB / 2),
        ("rise-old", 4 * GIB),
        ("ghost-job", GIB),
    ];
    report(&mut engine, &reports, NOW_MS + 2_000);
    report(
        &mut engine,
        &[("rise-running", 3 * GIB / 2), ("rise-old", 3 * GIB)],
        NOW_MS + 17_000,
    );
    let mut expected = HeldPairs::default();
    expected.mean[0] = count(&[1_250, 1_333], (2, GIB / 2 + GIB));
    let unbounded = 3 * GIB / 2 * 1000;
    expected.mean[at_slot(8)] = count(&[unbounded, 1_000], (1, 3 * GIB / 2));
    expected.today[0] = count(&[1_333, 2_500], (2, 5 * GIB / 2));
    expected.today[at_slot(8)] = count(&[unbounded, 1_363], (2, 3 * GIB / 2 + 858_993_459));
    assert_eq!(pairs(&engine, true), expected);
    assert_eq!(pairs(&engine, false), HeldPairs::default());
}
