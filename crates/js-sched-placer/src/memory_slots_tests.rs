//! The mean memory charge judged slot by slot under `--placement-curves on`: a job fits a memory
//! curve host when, at every slot ahead, what the host's jobs are charged there (each over the
//! rest of its life: the mean over its class's kept runs of the most each still held from the
//! age the job will be at the start of that slot, no margin), with the queued job's own mean row
//! from age 0, is within the host's schedulable memory. A job the walk places is then charged by
//! its remaining row from age 0, not by the mean row it was tested by. Each walk is over host `a`,
//! 88 cores and 256 GiB held to a room the test names, read once 1 s before the walk with [`USED`] in use (a
//! fresh memory reading, and no CPU window, so the CPU is judged by the jobs' curves alone).
//!
//! The classes are taught 24 runs each, memory only:
//! - `compile` holds 1 GiB for 40 s, then 15 GiB for 20 s: its peak comes late;
//! - `short` holds 8 GiB for 10 s;
//! - `long` holds 8 GiB for 60 s.
//!
//! The runs of each of these classes are alike, so a row is the same whatever the runs' weights:
//! the mean row of a job at a slot is what its runs held at that age (`compile`: 1 GiB for its
//! first 20 slots, 15 GiB for the 10 after), and its remaining row at a slot is the most they hold
//! from the slot's start age to their end (`compile`: 15 GiB at each of its first 30 slots, as
//! it holds its peak from its first slot to its end). A start slot is 2 s.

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

/// What a job of `compile` is charged at its peak, from its first slot to its last.
const PEAK: u64 = 15 * GIB;

/// What a job of `short` or `long` is charged while its runs held memory.
const EIGHT: u64 = 8 * GIB;

/// What a running job books flat: the mean charge does not read it.
const BOOKED: u64 = 16 * GIB;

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

/// A job of `class` on host `a`, started `age_ms` before [`NOW_MS`] and booking [`BOOKED`] flat, as
/// the pass holds it once its record is read.
fn running(engine: &mut Engine, tables: &Tables, (name, class): (&str, &str), age_ms: u64) {
    let record = queued_of(tables, name, class);
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: BOOKED,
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
        memory_bytes: BOOKED,
        key: None,
        kind: None,
        memory_key: Some(JobSizes::key_of(&record)),
        memory_class: None,
        mean_keys: Some(JobSizes::mean_keys_of(&record)),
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

/// Asserts that five compiles queued together, whose peaks come late, are charged their peak from
/// their first slot once placed, so no job that follows fits beside them. Host `a` is held to
/// 80 GiB and reads 1 GiB in use. Each compile is tested by its mean row (1 GiB for its first 20
/// slots, 15 GiB for the 10 after) and charged, once placed, by its remaining row (15 GiB at each
/// of its first 30 slots), so the walk places all five: the fifth is tested against four compiles'
/// 60 GiB and the 1 GiB the host reads, 61 GiB, and its 15 GiB at their peak, 76 GiB, within 80.
/// The short job behind them (8 GiB for 5 slots) is refused as `memory-curve` at slot 0: the five
/// compiles' 75 GiB and the 1 GiB beside them are counted (76 GiB), its 8 GiB new, the 80 GiB
/// limit. It waits for room and holds the host, so the long job behind it is not tried there and
/// it is the walk's one `memory-curve` refusal. The host's charge is 76 GiB at every one of the
/// compiles' 30 slots, and the reading's 1 GiB after. Catches a placed
/// compile charged by the row it was tested by (1 GiB at its first slots), which books again the
/// room its growth will take, and a short job charged beyond the end of its runs.
#[test]
fn compiles_with_late_peaks_are_charged_their_peak_from_the_first_slot_so_no_job_fits() {
    let room = 80 * GIB;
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
    assert_eq!(walked.placed, ["c0", "c1", "c2", "c3", "c4"]);
    let at_peak = 5 * PEAK + USED;
    // The short job is refused at slot 0, where the compiles' peak is counted and its 8 GiB does
    // not fit; it then holds the host, so the long job behind it is not tried there.
    let refused = ("short-0".to_owned(), at_peak, EIGHT, room);
    assert_eq!(walked.refused, Some(refused));
    assert_eq!(walked.refusals, 1);
    // Charged their peak from the first slot, the five compiles hold `at_peak` at every slot of
    // their 30, and the short job's 8 GiB does not fit beside them.
    assert!(at_peak + EIGHT > room);
    let charge = engine.remaining.charges[&host("a")].clone();
    assert_eq!(charge.held_at(0), at_peak);
    assert_eq!(charge.held_at(4), at_peak);
    assert_eq!(charge.held_at(5), at_peak);
    assert_eq!(charge.held_at(20), at_peak);
    assert_eq!(charge.held_at(29), at_peak);
    assert_eq!(charge.held_at(30), USED);
}

/// Asserts that two compiles whose peaks would meet are never placed together past the host's
/// memory, and that two whose peaks fall apart are. Host `a` is held to 30 GiB, less than two
/// compiles' peaks (30 GiB) with the 1 GiB the host reads, and more than one's with it (16 GiB).
/// - Two compiles queued at once: the first is placed, the second is refused as `memory-curve` at
///   slot 20, where both would peak, with the first's 15 GiB and the 1 GiB beside it counted and
///   its own 15 GiB new.
/// - A compile 4 s old on the host (charged its 15 GiB peak at each of its next 28 slots, as its
///   peak is still ahead) refuses a new one (its peak 20 to 29 slots ahead) the same way, with the
///   old one's 15 GiB and the 1 GiB beside it counted.
/// - A compile 30 s old (charged its 15 GiB peak at each of its next 15 slots, then it ends)
///   leaves room for a new one, whose peak comes after it ended.
///
/// Catches a test of memory at one slot alone (now, or the new job's peak by itself), which
/// either places two peaks that meet, as when a host swapped and a job was left 1 GiB, or keeps
/// a host from a job whose peak comes after the running one's.
#[test]
fn two_compiles_whose_peaks_would_meet_are_never_placed_together_past_memory() {
    let room = 30 * GIB;
    assert!((PEAK + USED..2 * PEAK + USED).contains(&room));

    let (mut engine, tables, open) = host_a(room, USED);
    let walked = walk(
        &mut engine,
        &open,
        &queued(&tables, &[("c0", "compile"), ("c1", "compile")]),
    );
    assert_eq!(walked.placed, ["c0"]);
    let refused = ("c1".to_owned(), PEAK + USED, PEAK, room);
    assert_eq!(walked.refused, Some(refused));

    for (age_ms, placed) in [(4_000, false), (30_000, true)] {
        // The host reads 2 GiB: the running compile's 1 GiB now and 1 GiB beside it.
        let used = USED + GIB;
        let (mut engine, tables, open) = host_a(room, used);
        running(&mut engine, &tables, ("old", "compile"), age_ms);
        let walked = walk(&mut engine, &open, &queued(&tables, &[("new", "compile")]));
        let expected: Vec<&str> = if placed { vec!["new"] } else { Vec::new() };
        assert_eq!(walked.placed, expected, "beside a compile {age_ms} ms old");
        let figures = walked
            .refused
            .map(|(job, counted, new, limit)| (job, counted + new > limit, new, limit));
        let refused = (!placed).then(|| ("new".to_owned(), true, PEAK, room));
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

/// Asserts the edges of a running job's charge against the table's slots and the reading. A job of
/// `compile` exactly 38 s old (on the edge of the 20th slot of its age) is charged its 15 GiB peak
/// at each of its next 11 slots (the peak is still ahead at each of them, up to the slot that
/// starts at 58 s) and nothing after, as its runs ended. One 39 s old, partway into that slot, is
/// charged the same row: a slot is charged the most the runs hold from the slot's start age, not
/// the mean of the two ages the first slot covers. And a job of `short` started 500 ms ago, after
/// the reading, is not netted from it: a reading of 3 GiB is carried in full beside the job's own
/// 8 GiB. Catches a slot that charges a job the mean of the ages it covers (8 GiB at the first slot
/// of the job 39 s old, though it still holds 15 GiB later), and a reading netted of a job it
/// never saw, which hides what the host holds.
#[test]
fn a_job_partway_into_a_slot_is_charged_from_its_start_and_a_late_one_is_not_netted() {
    let row = || [slots(PEAK, 11), slots(0, js_sizing::MEMORY_SLOTS - 11)].concat();
    for (age_ms, expected) in [(38_000, row()), (39_000, row())] {
        let (mut engine, tables, open) = host_a(96 * GIB, USED);
        running(&mut engine, &tables, ("run-1", "compile"), age_ms);
        assert!(walk(&mut engine, &open, &[]).placed.is_empty());
        assert_eq!(charged(&engine), expected, "{age_ms}");
    }
    let (mut engine, tables, open) = host_a(96 * GIB, 3 * GIB);
    running(&mut engine, &tables, ("run-1", "short"), 500);
    assert!(walk(&mut engine, &open, &[]).placed.is_empty());
    assert_eq!(charged(&engine)[0], EIGHT + 3 * GIB);
}

/// Teaches host `a`'s engine the class `build`: ten runs in order, the `long` ones (by position)
/// holding 2 GiB for 20 s and then 46 GiB until their 120th second, the rest 2 GiB for 20 s.
fn teach_build(engine: &mut Engine, tables: &Tables, long: &[usize]) {
    let short = series(&[(20, 2048)]);
    let long_run = series(&[(20, 2048), (100, 46 * 1024)]);
    for at in 0..10 {
        let points = if long.contains(&at) {
            &long_run
        } else {
            &short
        };
        let run = memory_run(tables, (&format!("build-run-{at}"), "build"), points);
        assert!(engine.sizes().observe(&run, run_booking()), "{}", run.id);
    }
}

/// The `count` queued jobs `b00`, `b01`, ... of `build`.
fn builds(tables: &Tables, count: usize) -> Vec<JobRecord> {
    let names: Vec<String> = (0..count).map(|at| format!("b{at:02}")).collect();
    let names: Vec<(&str, &str)> = names.iter().map(|name| (name.as_str(), "build")).collect();
    queued(tables, &names)
}

/// Asserts that jobs of a class whose runs are mostly short and two in ten long and large are each
/// charged the long runs' share of their memory, so a walk does not place more of them on a host
/// than their charges fit. The class `build` keeps eight runs that hold 2 GiB for 20 s and two, the
/// newest, that then hold 46 GiB until their 120th second. A queued job is tested by its mean row:
/// 2 GiB at its first 10 slots (every run held it) and, at each of the 50 slots after, the mean of
/// the ten runs there, two in ten by weight of 46 GiB and the rest 0: between 9 420 and 9 600 MiB
/// (the newer runs weigh a little more than the older, so a little over a fifth of 47 104 MiB). A
/// job placed is charged by its remaining row: at each of its first 10 slots the mean of the most
/// each run still holds from there, 2 GiB for the eight short runs and 46 GiB for the two long
/// ones, 2 GiB and 22/23 of the long runs' share beyond it, between 11 059 and 11 231 MiB; the
/// same figure as the mean row at each of the 50 slots after. Host `a` is held to 191 GiB and reads
/// 1 GiB; of thirty queued jobs exactly eighteen are placed (the 18th is tested at slot 0 against
/// 17 x 11 231 MiB at most, the 1 GiB and its own 2 GiB, which fit; the 19th against 18 x 11 059
/// MiB at least, which do not), the next is refused as `memory-curve`, and the host's charge at
/// slot 0 and the next 9 is 18 times the remaining row and the reading, and from slot 10 to slot
/// 59 18 times the mean row and the reading, which no slot of it exceeds. A job is tested by its
/// mean row, so the charge at the first 10 slots is above the host's memory, by the growth the
/// 18 jobs still have to make there. Catches a long run counted at every slot as if it were the
/// whole class (a charge of 46 GiB placed four), and one not counted past the short runs' 20 s
/// (each job charged 2 GiB from there on, so all thirty fitted and their long runs took the host
/// down together).
#[test]
fn jobs_of_a_class_with_two_long_runs_in_ten_are_each_charged_their_share_of_the_long_runs() {
    let room = 191 * GIB;
    let (mut engine, tables, open) = host_a(room, USED);
    teach_build(&mut engine, &tables, &[8, 9]);
    let walked = walk(&mut engine, &open, &builds(&tables, 30));
    assert_eq!(walked.placed.len(), 18);
    let refused = walked
        .refused
        .expect("the next job is refused as memory-curve");
    assert_eq!(refused.3, room);
    assert!(refused.1 + refused.2 > room);
    let held = charged(&engine);
    assert!(held[..10].iter().all(|&at| at == held[0]));
    let first = (held[0] - USED) / 18;
    assert!(
        (11_059 * MIB..=11_231 * MIB).contains(&first),
        "{} MiB",
        first / MIB
    );
    let each = (held[10] - USED) / 18;
    assert!(
        (9_420 * MIB..=9_600 * MIB).contains(&each),
        "{} MiB",
        each / MIB
    );
    assert!(held[10..60].iter().all(|&at| at == held[10]));
    assert_eq!(held[60], USED);
    // The jobs were tested by their mean rows, so what they will still grow by is charged beyond
    // the host's memory at the first 10 slots, and not at any slot after.
    assert!(held[0] > room);
    assert!(held[10..].iter().all(|&at| at <= room));
}

/// Asserts the other side of the line: with nine short runs and one long one taught first, so that
/// it weighs least, a queued job of the class is tested by the long run's share of its 46 GiB (a
/// little under a tenth: between 4 608 and 4 710 MiB) at the 50 slots after the short runs' 20 s,
/// and 2 GiB before; once placed it is charged 2 GiB and 22/23 of that share at its first 10 slots
/// (between 6 455 and 6 554 MiB) and the share after. Host `a` is held to 49 GiB and reads 1 GiB;
/// of
/// fifteen queued jobs exactly eight are placed (the 8th is tested at slot 0 against 7 x 6 554 MiB
/// at most, the 1 GiB and its own 2 GiB, which fit; the 9th against 8 x 6 455 MiB at least, which
/// do not), the next is refused as `memory-curve`; the host's charge at slot 0 to 9 is 8 times
/// the first figure and the reading, from slot 10 8 times the share and the reading, and from the
/// 60th slot on it is the reading alone. Catches a slot's mean taken over only the runs still
/// running there, which charged each job the long run's whole 46 GiB and placed one, and a long
/// run counted as if it weighed a fifth of the class: each job charged about twice as much, so
/// five fitted where eight do.
#[test]
fn jobs_of_a_class_with_one_long_run_in_ten_are_charged_what_its_weight_in_ten_held() {
    let room = 49 * GIB;
    let (mut engine, tables, open) = host_a(room, USED);
    teach_build(&mut engine, &tables, &[0]);
    let walked = walk(&mut engine, &open, &builds(&tables, 15));
    assert_eq!(walked.placed.len(), 8);
    assert!(walked.refused.is_some());
    let held = charged(&engine);
    assert!(held[..10].iter().all(|&at| at == held[0]));
    let first = (held[0] - USED) / 8;
    assert!(
        (6_455 * MIB..=6_554 * MIB).contains(&first),
        "{} MiB",
        first / MIB
    );
    let each = (held[10] - USED) / 8;
    assert!(
        (4_608 * MIB..=4_710 * MIB).contains(&each),
        "{} MiB",
        each / MIB
    );
    assert_eq!(held[60], USED);
}
