//! The memory charge judged slot by slot under `--placement-curves on`: a job fits a memory curve
//! host when, at every slot ahead, what the host's jobs are charged there, with its own charge from
//! age 0, is within the host's schedulable memory. Each walk is over host `a`, 88 cores and
//! 256 GiB held to a room the test names, read once 1 s before the walk with [`USED`] in use (a
//! fresh memory reading, and no CPU window, so the CPU is judged by the jobs' curves alone).
//!
//! The classes are taught 24 runs each, memory only:
//! - `compile` holds 1 GiB for 40 s, then 15 GiB for 20 s: its peak comes late;
//! - `short` holds 8 GiB for 10 s;
//! - `long` holds 8 GiB for 60 s.

use std::collections::BTreeMap;

use js_jobs::{AllocationId, Booked, Capacity, JobRecord};
use js_sched::RefusalKind;
use js_types::HostId;
use js_types::sched::usage::NodeLoad;

use super::super::curve_room::LiveJob;
use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{memory_run, queued_of, run_booking, teach_memory};
use crate::sizes::{Curves, JobSizes};

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

/// What host `a` reads in use before the walk beside its jobs: 1 GiB, which no job accounts for.
const USED: u64 = GIB;

/// `mib` with the margin of the flat memory booking, in bytes: `bytes + ceil(bytes / 5) + 128 MiB`.
fn margined(mib: u64) -> u64 {
    let bytes = mib * MIB;
    bytes + bytes.div_ceil(5) + 128 * MIB
}

/// What a job of `compile` is charged at its peak, and of `short` or `long` while it runs.
fn compile_peak() -> u64 {
    margined(15 * 1024)
}
fn eight() -> u64 {
    margined(8 * 1024)
}

/// `secs` seconds as the parts `(seconds, MiB)` in order, a point a second.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect()
}

/// Host `a` under `--placement-curves on`, held to `room` of memory, taught the three classes and
/// read once with `used` in use: the engine, its job tables and the host as the walk offers it.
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

/// A job of `class` on host `a`, started `age_ms` before [`NOW_MS`] and booking `memory` flat, as
/// the pass holds it once its record is read.
fn running(engine: &mut Engine, tables: &Tables, (name, class): (&str, &str), age_ms: u64) {
    let record = queued_of(tables, name, class);
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: compile_peak(),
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
        memory_bytes: compile_peak(),
        key: None,
        kind: None,
        memory_key: Some(JobSizes::key_of(&record)),
        memory_class: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - age_ms),
    };
    engine.book.live.insert(record.id, held);
}

/// What one walk of `queued` over `open` showed: the jobs it placed, in order, and the latest
/// `memory-curve` refusal of host `a` (the job, what the host counted at the first slot over, what
/// the job added there and the limit), with how many there were.
struct Walked {
    placed: Vec<String>,
    refused: Option<(String, u64, u64, u64)>,
    refusals: u64,
}

/// Walks `queued` over `open` at [`NOW_MS`].
fn walk(engine: &mut Engine, open: &BTreeMap<HostId, OpenHost>, queued: &[JobRecord]) -> Walked {
    engine.set_room(Room::of(open, &[]));
    engine.heard(&host("a"), None, at(NOW_MS));
    let (decided, _) = engine.walk_jobs(queued, open, at(NOW_MS));
    let refused = engine.take_refused();
    let latest = refused.latest(&host("a"), RefusalKind::MemoryCurve);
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
        refusals: refused.count(&host("a"), RefusalKind::MemoryCurve),
    }
}

/// The queued jobs `names`, each `(id, class)`.
fn queued(tables: &Tables, names: &[(&str, &str)]) -> Vec<JobRecord> {
    let of = |(id, class): &(&str, &str)| queued_of(tables, id, class);
    names.iter().map(of).collect()
}

/// Asserts that five compiles early in their run, whose peaks come late, leave room now for a
/// short job that ends before their peaks, and not for a long one that would hold its memory
/// through them. Host `a` is held to 96 GiB. Five compiles queued at once are each charged 1356.8
/// MiB (1 GiB with the margin) for their first 40 s and 18 560 MiB (15 GiB with the margin) for
/// the 20 s after, so the walk places all five: 92 800 MiB with the 1 GiB the host reads beside
/// them fits at their peak. The short job behind them (9 958.4 MiB for 10 s) is placed beside
/// them: their first slots hold 6 784 MiB. The long job behind it (9 958.4 MiB for 60 s) is refused
/// as `memory-curve` at slot 20, the compiles' peak, with 92 800 MiB and the 1 GiB beside them
/// counted, its 9 958.4 MiB new and the 96 GiB limit. Charged one remaining peak from their first
/// second, the five compiles were 92 800 MiB at every slot, and the short job did not fit beside
/// them (the arithmetic is asserted too). Catches a running job charged its late peak from its
/// first second, which holds hosts empty while their jobs hold little, and a short job charged
/// beyond the end of its runs.
#[test]
fn compiles_whose_peaks_come_late_leave_room_now_for_a_job_that_ends_before_them() {
    let room = 96 * GIB;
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
    let at_peak = 5 * compile_peak() + USED;
    let refused = ("long-0".to_owned(), at_peak, eight(), room);
    assert_eq!(walked.refused, Some(refused));
    assert_eq!(walked.refusals, 1);
    // Charged one remaining peak each, the five compiles held `at_peak` at every slot, and the
    // short job's 9 958.4 MiB did not fit beside them.
    assert!(at_peak + eight() > room);
    let charge = engine.remaining.charges[&host("a")].clone();
    assert_eq!(charge.held_at(0), 5 * margined(1024) + eight() + USED);
    assert_eq!(charge.held_at(20), at_peak);
    assert_eq!(charge.held_at(30), USED);
}

/// Asserts that two compiles whose peaks would meet are never placed together past the host's
/// memory, and that two whose peaks fall apart are. Host `a` is held to 30 GiB, less than two
/// compiles' peaks (37 120 MiB) and more than one's with the 1 GiB beside it.
/// - Two compiles queued at once: the first is placed, the second is refused as `memory-curve` at
///   slot 20, where both would peak, with the first's 18 560 MiB and the 1 GiB beside it counted
///   and its own 18 560 MiB new.
/// - A compile 4 s old on the host (its peak 18 to 27 slots ahead) refuses a new one (its peak 20
///   to 29 slots ahead) the same way.
/// - A compile 30 s old (its peak 5 to 14 slots ahead, then it ends) leaves room for a new one,
///   whose peak comes after it ended.
///
/// Catches a test of memory at one slot alone (now, or the new job's peak by itself), which
/// either places two peaks that meet, as when a host swapped and a job was left 1 GiB, or keeps
/// a host from a job whose peak comes after the running one's.
#[test]
fn two_compiles_whose_peaks_would_meet_are_never_placed_together_past_memory() {
    let room = 30 * GIB;
    let both_peak = 2 * compile_peak();
    assert!(both_peak > room && compile_peak() + USED <= room);

    let (mut engine, tables, open) = host_a(room, USED);
    let walked = walk(
        &mut engine,
        &open,
        &queued(&tables, &[("c0", "compile"), ("c1", "compile")]),
    );
    assert_eq!(walked.placed, ["c0"]);
    let refused = ("c1".to_owned(), compile_peak() + USED, compile_peak(), room);
    assert_eq!(walked.refused, Some(refused));

    for (age_ms, placed) in [(4_000, false), (30_000, true)] {
        let used = USED + GIB;
        let (mut engine, tables, open) = host_a(room, used);
        running(&mut engine, &tables, ("old", "compile"), age_ms);
        let walked = walk(&mut engine, &open, &queued(&tables, &[("new", "compile")]));
        let expected: Vec<&str> = if placed { vec!["new"] } else { Vec::new() };
        assert_eq!(walked.placed, expected, "beside a compile {age_ms} ms old");
        let figures = walked
            .refused
            .map(|(job, counted, new, limit)| (job, counted + new > limit, new, limit));
        let refused = (!placed).then(|| ("new".to_owned(), true, compile_peak(), room));
        assert_eq!(figures, refused, "beside a compile {age_ms} ms old");
    }
}

/// The charge of host `a` at each slot as the last walk left it.
fn charged(engine: &Engine) -> Vec<u64> {
    let charge = &engine.remaining.charges[&host("a")];
    (0..js_sizing::MEMORY_SLOTS)
        .map(|slot| charge.held_at(slot))
        .collect()
}

/// `value` over `n` slots.
fn slots(value: u64, n: usize) -> Vec<u64> {
    vec![value; n]
}

/// Asserts the two edges of a running job's charge against the table's slots and the reading. A
/// job of `compile` exactly 38 s old (on the edge of the 20th slot of its age) is charged 1 GiB
/// with the margin at slot 0 and its peak over the 10 slots after; one 39 s old, partway into that
/// slot, reaches its peak within the table's slot 0, so it is charged its peak from slot 0, over
/// 11 slots. And a job of `short` started 500 ms ago, after the reading, is not netted from it: a
/// reading of 3 GiB is carried in full beside the job's own 8 GiB with the margin. Catches a job
/// charged its next slot's peak up to 2 s late, which lets a queued peak start beside it
/// uncharged, and a reading netted of a job it never saw, which hides what the host holds.
#[test]
fn a_job_partway_into_a_slot_or_started_after_the_reading_is_charged_ahead_of_both() {
    let low = margined(1024);
    for (age_ms, held) in [
        (38_000, [slots(low, 1), slots(compile_peak(), 10)].concat()),
        (39_000, slots(compile_peak(), 11)),
    ] {
        let (mut engine, tables, open) = host_a(96 * GIB, USED);
        running(&mut engine, &tables, ("run-1", "compile"), age_ms);
        assert!(walk(&mut engine, &open, &[]).placed.is_empty());
        let expected = [held, slots(0, js_sizing::MEMORY_SLOTS - 11)].concat();
        assert_eq!(charged(&engine), expected, "{age_ms}");
    }
    let (mut engine, tables, open) = host_a(96 * GIB, 3 * GIB);
    running(&mut engine, &tables, ("run-1", "short"), 500);
    assert!(walk(&mut engine, &open, &[]).placed.is_empty());
    assert_eq!(charged(&engine)[0], eight() + 3 * GIB);
}

/// Asserts that jobs of a class whose runs are mostly short and two in ten long and large are
/// each charged the long runs' memory at the slots only they reached, so a walk does not place
/// more of them on a host than their peaks fit. The class `build` keeps eight runs that hold
/// 2 GiB for 20 s and two that then hold 46 GiB until their 120th second; host `a` is held to
/// 251 GiB, and fifteen jobs of the class are queued at once. At most five are placed (their
/// 46 GiB with the margin, about 55 GiB each, fit four times beside the 1 GiB the host reads), the
/// next is refused as `memory-curve` (those of its size behind it wait without a round), and no
/// slot of the host's charge is above its memory. Catches a slot's percentile that counts the
/// long runs only when they are more than one in ten: each job was charged 0 from 20 s on, all
/// fifteen fitted, and their long runs took a host of 251 GiB down together.
#[test]
fn jobs_of_a_class_with_two_long_runs_in_ten_are_each_charged_the_long_runs() {
    let room = 251 * GIB;
    let (mut engine, tables, open) = host_a(room, USED);
    let short = series(&[(20, 2048)]);
    let long = series(&[(20, 2048), (100, 46 * 1024)]);
    for at in 0..10 {
        let points = if at >= 8 { &long } else { &short };
        let run = memory_run(&tables, (&format!("build-run-{at}"), "build"), points);
        assert!(engine.sizes().observe(&run, run_booking()), "{}", run.id);
    }
    let names: Vec<String> = (0..15).map(|at| format!("b{at:02}")).collect();
    let names: Vec<(&str, &str)> = names.iter().map(|name| (name.as_str(), "build")).collect();
    let walked = walk(&mut engine, &open, &queued(&tables, &names));
    let placed = walked.placed.len();
    assert!((1..=5).contains(&placed), "placed {placed}");
    assert!(
        walked.refused.is_some(),
        "the next job is refused as memory-curve"
    );
    let charge = engine.remaining.charges[&host("a")].clone();
    let fullest = (0..js_sizing::MEMORY_SLOTS).map(|slot| charge.held_at(slot));
    assert!(fullest.max().unwrap() <= room);
}

/// Asserts the other side of the line: with nine short runs and one long one taught first, so that
/// it weighs least and is under one in ten of the class's decay weight, a new job of the class is
/// charged the short runs' 2 GiB with the margin and nothing after 20 s, so all fifteen queued jobs
/// fit on host `a` of 251 GiB in one walk and none is refused. Catches a slot's percentile taken
/// over only the runs still running there, which charged each young job the long run's 46 GiB and
/// placed at most five.
#[test]
fn jobs_of_a_class_with_one_long_run_in_ten_are_charged_what_nine_in_ten_held() {
    let (mut engine, tables, open) = host_a(251 * GIB, USED);
    let short = series(&[(20, 2048)]);
    let long = series(&[(20, 2048), (100, 46 * 1024)]);
    for at in 0..10 {
        let points = if at == 0 { &long } else { &short };
        let run = memory_run(&tables, (&format!("build-run-{at}"), "build"), points);
        assert!(engine.sizes().observe(&run, run_booking()), "{}", run.id);
    }
    let names: Vec<String> = (0..15).map(|at| format!("b{at:02}")).collect();
    let names: Vec<(&str, &str)> = names.iter().map(|name| (name.as_str(), "build")).collect();
    let walked = walk(&mut engine, &open, &queued(&tables, &names));
    assert_eq!(walked.placed.len(), 15);
    assert!(walked.refused.is_none());
}
