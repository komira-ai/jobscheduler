//! A host's memory judged by the full curves of its jobs at their own ages
//! (`docs/design/memory-over-time.md`, section 5): at every slot ahead, the running jobs' curves
//! at their ages plus the queued job's own curve from age 0 are within the host's memory, or the
//! host is refused. Every walk is a whole walk over host `a`, named for memory under
//! `--placement-curves on`, at [`NOW_MS`], on the rig of the memory room's tests.
//!
//! The classes are taught 24 runs each, one second a point of memory in MiB:
//! - `build` holds 2 GiB for 60 s, then 40 GiB until its 120th second (its peak is late);
//! - `peaky` holds 2 GiB for 30 s, then 40 GiB until its 60th second;
//! - `unit` holds 8 GiB for 20 s;
//! - `check` holds 8 GiB for 60 s.

use js_jobs::{Booked, Capacity, JobRecord};
use js_sched::RefusalKind;
use js_sizing::CURVE_SLOTS;

use super::tests::{
    BIG, GIB, MIB, NOW_MS, hear, margined, memory_of, naming, open_of, placed_on, running, shape,
    slots, table, walk,
};
use crate::engine::rig::{Tables, at, host};
use crate::engine::{Engine, Settings};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_of, teach_memory};

/// What host `a` can book in the tests of `build`: 243 GiB, a 270 GiB host's schedulable 90%.
const LIMIT: u64 = 248_832 * MIB;

/// What host `a` can book in the tests of `peaky`.
const ROOM: u64 = 64 * GIB;

/// What a running job of `build` or `peaky` books flat: their 40 GiB with the margin of the flat
/// memory booking, rounded up to 256 MiB.
const PEAK_FLAT: u64 = 49_408 * MIB;

/// The runs of `class`, one second a point, in MiB.
fn series(class: &str) -> Vec<u32> {
    match class {
        "build" => [vec![2_048; 60], vec![40_960; 60]].concat(),
        "peaky" => [vec![2_048; 30], vec![40_960; 30]].concat(),
        "unit" => vec![8_192; 20],
        _ => vec![8_192; 60],
    }
}

/// An engine in mode `curves`, with host `a` named for memory and [`BIG`] at the scheduler,
/// taught the four classes.
fn world(curves: Curves) -> (Engine, Tables) {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(naming(&["a"]));
    engine.host_up(&host("a"), &shape(BIG), at(0));
    let tables = Tables::new();
    for class in ["build", "peaky", "unit", "check"] {
        teach_memory(engine.sizes(), &tables, (class, 24), &series(class));
    }
    (engine, tables)
}

/// What a queued job of `class` books flat: the memory a walk with no curve gives it.
fn flat_of(class: &str) -> u64 {
    let (mut engine, tables) = world(Curves::Off);
    let probe = queued_of(&tables, "probe", class);
    let open = open_of(&[("a", None)]);
    let decided = walk(&mut engine, &[probe], &open, &[], NOW_MS);
    memory_of(decided[0].2)
}

/// The refusal of `kind` the walks since the last call booked for host `a`: the job, what the
/// host counted, what the job added and the limit.
fn refused(engine: &mut Engine, kind: RefusalKind) -> Option<(String, u64, u64, u64)> {
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host("a"), kind)?;
    Some((job.to_string(), figures.counted, figures.new, figures.limit))
}

/// Host `a` running a job of `class` named `name` and booked [`PEAK_FLAT`], `age_ms` old: what
/// it books, for the room.
fn running_of(
    (engine, tables): (&mut Engine, &Tables),
    (name, class): (&str, &str),
    age_ms: u64,
) -> (&'static str, Booked) {
    let model = queued_of(tables, &format!("model-{name}"), class);
    let held = (Some(&model), PEAK_FLAT);
    ("a", running(engine, ("a", name), held, Some(age_ms)))
}

/// The queued jobs `ids`, each of `class`.
fn queued(tables: &Tables, ids: &[&str], class: &str) -> Vec<JobRecord> {
    ids.iter().map(|id| queued_of(tables, id, class)).collect()
}

/// Asserts that short jobs that end before the peaks of the jobs beside them place now: five jobs
/// of `build` 10 s old, each charged 2 GiB with the margin over the 25 slots (50 s) before its
/// peak and 40 GiB with the margin over the 30 after, fill a host of 243 GiB to 240.6 GiB at
/// their peaks; three queued jobs of `unit`, each charged 8 GiB with the margin over its 10 slots,
/// are placed beside them, while a job of `check`, which holds its 8 GiB into the peaks, is refused
/// as `memory-curve` at the first slot of them (the five peaks counted, its 8 GiB with the margin
/// new, 243 GiB the limit). The host's table holds every job at its own age, and no slot of it is
/// above the host's memory. Catches a running job charged its remaining maximum at every slot
/// (the five builds would be charged their peaks now, and every job refused), and a queued job
/// tested at its flat booking.
#[test]
fn short_jobs_that_end_before_the_peaks_beside_them_place_now() {
    let (mut engine, tables) = world(Curves::On);
    let mut booked = Vec::new();
    for at in 1..=5 {
        let name = format!("build-{at}");
        booked.push(running_of(
            (&mut engine, &tables),
            (name.as_str(), "build"),
            10_000,
        ));
    }
    hear(&mut engine, "a", (1, 5 * 2_048 * MIB), NOW_MS - 1_000);
    let mut queue = queued(&tables, &["u-1", "u-2", "u-3"], "unit");
    queue.push(queued_of(&tables, "k-1", "check"));
    let open = open_of(&[("a", Some(LIMIT))]);
    let placed = walk(&mut engine, &queue, &open, &booked, NOW_MS);
    assert_eq!(placed_on(&placed), ["u-1@a", "u-2@a", "u-3@a"]);
    let peaks = 5 * margined(40_960);
    let check = Some(("k-1".to_owned(), peaks, margined(8_192), LIMIT));
    assert_eq!(refused(&mut engine, RefusalKind::MemoryCurve), check);
    let early = 5 * margined(2_048);
    let held = [
        slots(early + 3 * margined(8_192), 10),
        slots(early, 15),
        slots(peaks, 30),
        slots(0, CURVE_SLOTS - 55),
    ];
    let table = table(&engine, "a").unwrap();
    assert_eq!(table, held.concat());
    assert!(table.iter().all(|slot| *slot <= LIMIT), "{table:?}");
}

/// Asserts that two jobs whose memory peaks would fall on the same slots are never placed together
/// past the host's memory, and two whose peaks fall apart are. On a host of 64 GiB, a job of
/// `peaky` is charged 2 GiB with the margin over its first 15 slots and 40 GiB with the margin over
/// the next 15. With nothing running, the first of two queued jobs is placed and the second is
/// refused as `memory-curve` at slot 15 (the first's peak counted, its own new); beside a job
/// just started the queued job is refused the same way. Beside a job 32 s old, in its peak for 14
/// more slots, the first queued job is placed (its own peak comes after the running one's ends)
/// and the second, whose peak lines up with the first's, is refused at slot 15. No slot of the
/// host's table is above its memory. Catches a host that takes two peaks at once, and (the pair
/// that falls apart) a running job charged its remaining maximum at every slot.
#[test]
fn two_jobs_whose_memory_peaks_line_up_are_never_placed_together_past_memory() {
    let peak = margined(40_960);
    let second = |id: &str| Some((id.to_owned(), peak, peak, ROOM));
    for (age_ms, used, placed) in [
        (None, 0, vec!["p-1@a"]),
        (Some(0), 0, vec![]),
        (Some(32_000), 40_960 * MIB, vec!["p-1@a"]),
    ] {
        let (mut engine, tables) = world(Curves::On);
        let booked: Vec<(&str, Booked)> = age_ms
            .map(|age| running_of((&mut engine, &tables), ("run-1", "peaky"), age))
            .into_iter()
            .collect();
        hear(&mut engine, "a", (1, used), NOW_MS - 1_000);
        let queue = queued(&tables, &["p-1", "p-2"], "peaky");
        let open = open_of(&[("a", Some(ROOM))]);
        let decided = walk(&mut engine, &queue, &open, &booked, NOW_MS);
        assert_eq!(placed_on(&decided), placed, "{age_ms:?}");
        let latest = if placed.is_empty() { "p-1" } else { "p-2" };
        let refusal = refused(&mut engine, RefusalKind::MemoryCurve);
        assert_eq!(refusal, second(latest), "{age_ms:?}");
        let table = table(&engine, "a").unwrap();
        assert!(table.iter().all(|slot| *slot <= ROOM), "{table:?}");
    }
}

/// Asserts that a host with no reading behaves as it does with no curve: host `a`, named for
/// memory, runs a job of `peaky` 32 s old and has never been heard, so the walk keeps no table of
/// it and charges it nothing by remaining maximum; a queued job of `peaky` is refused by the flat
/// bookings as `booked-memory` (the running job's 49 408 MiB counted, the queued job's flat booking
/// new, 64 GiB the limit), exactly as with `--placement-curves off`, and the store is handed the
/// host's own memory. Catches a host judged by curve with no reading to net the curves against.
#[test]
fn a_host_with_no_reading_keeps_the_flat_memory_test() {
    let flat = flat_of("peaky");
    for curves in [Curves::On, Curves::Off] {
        let (mut engine, tables) = world(curves);
        let booked = vec![running_of(
            (&mut engine, &tables),
            ("run-1", "peaky"),
            32_000,
        )];
        let queue = queued(&tables, &["p-1"], "peaky");
        let open = open_of(&[("a", Some(ROOM))]);
        assert!(walk(&mut engine, &queue, &open, &booked, NOW_MS).is_empty());
        let refusal = refused(&mut engine, RefusalKind::BookedMemory);
        let figures = Some(("p-1".to_owned(), PEAK_FLAT, flat, ROOM));
        assert_eq!(refusal, figures, "{curves:?}");
        assert_eq!(table(&engine, "a"), None, "{curves:?}");
        assert!(engine.remaining.charges.is_empty(), "{curves:?}");
        let offered = Capacity {
            cpu_millis: 88_000,
            memory_bytes: ROOM,
            disk_bytes: 0,
            accelerators: 0,
        };
        let handed = engine.commit_capacity(&host("a"), Some(&offered));
        assert_eq!(handed.map(|capacity| capacity.memory_bytes), Some(ROOM));
    }
}

/// Asserts the two edges of a running job's row against the table and the reading, on a host of
/// 64 GiB heard 1 s before the walk. A job of `peaky` exactly 28 s old (on the edge of its 15th
/// slot) is charged 2 GiB with the margin at slot 0 and its peak from slot 1; one 29 s old,
/// partway into that slot, reaches its peak within the table's slot 0, so it is charged its peak
/// from slot 0, through the slot its runs end in. And a job started 500 ms ago, after the reading,
/// is not netted from it: a reading of 3 GiB held by something else is carried in full beside the
/// job's own charge. Catches a job charged a slot late, which lets a queued peak start beside its
/// peak for up to 2 s, and a reading netted of a job it never saw, which hides what the host holds.
#[test]
fn a_job_partway_into_a_slot_or_started_since_the_reading_is_charged_ahead_of_both() {
    let (early, peak) = (margined(2_048), margined(40_960));
    for (age_ms, held) in [
        (28_000, [slots(early, 1), slots(peak, 15)].concat()),
        (29_000, slots(peak, 16)),
    ] {
        let (mut engine, tables) = world(Curves::On);
        let booked = vec![running_of(
            (&mut engine, &tables),
            ("run-1", "peaky"),
            age_ms,
        )];
        hear(&mut engine, "a", (1, early), NOW_MS - 1_000);
        let open = open_of(&[("a", Some(ROOM))]);
        assert!(walk(&mut engine, &[], &open, &booked, NOW_MS).is_empty());
        let expected = [held, slots(0, CURVE_SLOTS - 16)].concat();
        assert_eq!(table(&engine, "a"), Some(expected), "{age_ms}");
    }
    let (mut engine, tables) = world(Curves::On);
    let booked = vec![running_of((&mut engine, &tables), ("run-1", "peaky"), 500)];
    hear(&mut engine, "a", (1, 3 * GIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(ROOM))]);
    assert!(walk(&mut engine, &[], &open, &booked, NOW_MS).is_empty());
    let first = table(&engine, "a").unwrap()[0];
    assert_eq!(first, early + 3 * GIB);
}
