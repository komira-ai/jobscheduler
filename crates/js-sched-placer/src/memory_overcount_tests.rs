//! A host's memory charge counts what its running jobs can still hold, not each job's peak at
//! every slot ahead (`memory_room`, `docs/design/memory-over-time.md`, section 2), and a host is
//! still not booked past what its jobs reach together.
//!
//! The farm's case: hosts that book memory by curve counted about 100 GiB more than their jobs
//! held and refused work as `memory-curve`. Most of a host's jobs were compiles of 128 s or more,
//! which a class's curve charged at one figure for every age from 128 s on: its runs' peak after
//! 128 s, at every slot ahead, whatever the job's age. So a job past the age at which its class's
//! runs peaked was charged that peak, and jobs whose peaks came at different times ahead were
//! charged all their peaks at once. The classes here, taught 24 runs each, 8 s a point:
//! - `early` holds 1 GiB to its 200th second, 10 GiB for the next 104 s, then 2 GiB to its 704th
//!   (its peak passes long before it ends);
//! - `late` holds 2 GiB to its 560th second, then 10 GiB to its 600th (its peak is its end, as a
//!   compile's is).

use std::collections::BTreeMap;

use js_jobs::{Booked, JobRecord};

use super::tests::{
    charge, hear, memory_of, memory_refusal, naming, open_of, placed_on, running, walk, world,
};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books beside the jobs of `late` and for the jobs placed together.
const ROOM: u64 = 32 * GIB;

/// What host `a` books beside the eight jobs of `early`: room for their tails and a queued job's
/// peak, not for eight peaks.
const ROOM_EARLY: u64 = 48 * GIB;

/// `mib` with the margin of the flat memory booking, in bytes: `mib + ceil(mib / 5) + 128 MiB`.
fn margined(mib: u64) -> u64 {
    let bytes = mib * MIB;
    bytes + bytes.div_ceil(5) + 128 * MIB
}

/// A series of `parts`, `(seconds, MiB)` each, 8 s a point.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs / 8))
        .collect()
}

/// Teaches `engine`'s history 24 runs of `early` and 24 of `late`.
fn teach(engine: &mut Engine, tables: &Tables) {
    let early = series(&[(200, 1_024), (104, 10_240), (400, 2_048)]);
    let late = series(&[(560, 2_048), (40, 10_240)]);
    for (class, points) in [("early", &early), ("late", &late)] {
        for at in 0..24 {
            let id = format!("{class}-{at:02}");
            let job = memory_run_at(tables, (&id, class), (8, points));
            assert!(engine.sizes().observe(&job, run_booking()), "{id}");
        }
    }
}

/// An engine under `curves` with `curve` over the hosts `names`, taught `early` and `late`.
fn taught((curves, curve): (Curves, CurveSettings), names: &[&str]) -> (Engine, Tables) {
    let (mut engine, tables) = world((curves, curve), names, BIG);
    teach(&mut engine, &tables);
    (engine, tables)
}

/// An engine under `on` over host `a` (named for memory) and `b`, taught `early` and `late`.
fn farm() -> (Engine, Tables) {
    taught((Curves::On, naming(&["a"])), &["a", "b"])
}

/// What a job of `class` books flat: the memory a walk in mode `off` gives it.
fn flat_of(class: &str) -> u64 {
    let (mut off, tables) = taught((Curves::Off, naming(&["a"])), &["a"]);
    let probe = queued_of(&tables, "probe", class);
    let open = open_of(&[("a", None)]);
    let decided = walk(&mut off, &[probe], &open, &[], NOW_MS);
    memory_of(decided[0].2)
}

/// Runs a job of `class` on `a` for each age of `ages_ms`, named `<class>-<n>`, each reporting
/// `held` 1 s before the walk, and hears `a` show `used` then: the room's bookings of the jobs.
fn running_on_a(
    (engine, tables): (&mut Engine, &Tables),
    (class, ages_ms): (&str, &[u64]),
    (held, used): (u64, u64),
) -> Vec<(&'static str, Booked)> {
    let model = queued_of(tables, "model", class);
    let flat = flat_of(class);
    let mut names = Vec::new();
    let mut booked = Vec::new();
    for (n, age_ms) in ages_ms.iter().enumerate() {
        let name = format!("{class}-{n}");
        let job = running(engine, ("a", &name), (Some(&model), flat), Some(*age_ms));
        booked.push(("a", job));
        names.push(name);
    }
    let memory: BTreeMap<String, u64> = names.into_iter().map(|name| (name, held)).collect();
    engine.jobs_memory_heard(&host("a"), &memory, at(NOW_MS - 1_000));
    hear(engine, "a", (1, used), NOW_MS - 1_000);
    booked
}

/// Asserts the rig: a job of `early` or `late` books flat the 10 GiB peak with the margin
/// (12,416 MiB), rounded up to less than 256 MiB more, so no figure of the classes' curves is
/// held to the flat booking and a running job is charged by its curve and what it reports.
/// Catches a rig whose numbers are not the ones the tests here reason from.
#[test]
fn the_classes_book_their_peak_flat() {
    for class in ["early", "late"] {
        let flat = flat_of(class);
        assert!(flat >= margined(10_240), "{class}: {flat}");
        assert!(flat < margined(10_240) + 256 * MIB, "{class}: {flat}");
    }
}

/// Asserts the over-count this change is for: eight jobs of `early`, 400 s to 470 s old (past
/// their runs' peak, which ended at 304 s) and each reporting 2 GiB on a host that shows 17 GiB in
/// use, are charged what the runs held after their peak, 2 GiB with the margin, until the runs'
/// end, and what they report after it: the host's charge at its fullest is the eight charges and
/// the 1 GiB the reading showed beyond what the jobs report, and a queued job of `early` (charged
/// 1 GiB, then its 10 GiB peak, then 2 GiB, with the margin) is placed on the host that books
/// 48 GiB. Before, each was charged the runs' peak after 128 s with the margin (12,416 MiB) at
/// every slot ahead, 8 x 12,416 MiB at every slot, more than the host books, and the queued job
/// was refused there as `memory-curve`. Catches a job in its tail charged its class's peak after
/// 128 s at every slot ahead, whatever its age.
#[test]
fn jobs_past_their_class_s_peak_are_charged_what_its_runs_held_after_it() {
    let (mut engine, tables) = farm();
    let ages: Vec<u64> = (0..8).map(|n| 400_000 + n * 10_000).collect();
    let used = 17 * GIB;
    let booked = running_on_a((&mut engine, &tables), ("early", &ages), (2 * GIB, used));
    let open = open_of(&[("a", Some(ROOM_EARLY))]);
    let held = walk(&mut engine, &[], &open, &booked, NOW_MS);
    assert!(held.is_empty());
    let host_charge = charge(&engine, "a").unwrap();
    assert_eq!(host_charge.residual, GIB);
    assert_eq!(host_charge.peak(), 8 * margined(2_048) + GIB);
    assert_eq!(host_charge.held_at(0), 8 * margined(2_048) + GIB);
    let queued = queued_of(&tables, "new-early", "early");
    let decided = walk(&mut engine, &[queued], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&decided), ["new-early@a"]);
    assert_eq!(memory_refusal(&mut engine, "a"), None);
}

/// Asserts that jobs whose peaks fall at different times ahead are charged each at its own time:
/// three jobs of `late`, 130 s, 280 s and 430 s old (their peaks 430 s, 280 s and 130 s ahead,
/// 150 s apart), each reporting 2 GiB on a host that shows 7 GiB in use, are charged at most one
/// peak at any slot: the host's charge at its fullest is one 12,416 MiB peak, the two others'
/// 2 GiB with the margin and the 1 GiB the reading showed beyond what the jobs report, and a queued
/// job of `late` is placed on the host that books 32 GiB. Before, each was charged its peak at
/// every slot ahead, 37,248 MiB on a host that books 32 GiB, and the queued job was refused.
/// Catches jobs of 128 s or more charged all their peaks at once, though their runs show the peaks
/// apart.
#[test]
fn jobs_whose_peaks_come_apart_are_charged_one_peak_at_a_time() {
    let (mut engine, tables) = farm();
    let ages = [130_000, 280_000, 430_000];
    let booked = running_on_a((&mut engine, &tables), ("late", &ages), (2 * GIB, 7 * GIB));
    let open = open_of(&[("a", Some(ROOM))]);
    let held = walk(&mut engine, &[], &open, &booked, NOW_MS);
    assert!(held.is_empty());
    let host_charge = charge(&engine, "a").unwrap();
    assert_eq!(host_charge.residual, GIB);
    let one_peak = margined(10_240) + 2 * margined(2_048) + GIB;
    assert_eq!(host_charge.peak(), one_peak);
    let queued = queued_of(&tables, "new-late", "late");
    let decided = walk(&mut engine, &[queued], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&decided), ["new-late@a"]);
    assert_eq!(memory_refusal(&mut engine, "a"), None);
}

/// Asserts that a host is still not booked past what its jobs reach together: four queued jobs of
/// `late` placed together peak together (from their 560th second to their 600th), so a host that
/// books 32 GiB and shows 1 GiB in use takes two (1 GiB and two 12,416 MiB peaks is 25,856 MiB)
/// and refuses the third at the slot of its peak, counting the two. Catches a charge that lets
/// jobs of one class placed together, whose peaks meet, overfill a host.
#[test]
fn jobs_placed_together_whose_peaks_meet_are_still_refused() {
    let (mut engine, tables) = farm();
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let queued: Vec<JobRecord> = (0..4)
        .map(|n| queued_of(&tables, &format!("burst-{n}"), "late"))
        .collect();
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut engine, &queued, &open, &[], NOW_MS);
    assert_eq!(placed_on(&decided), ["burst-0@a", "burst-1@a"]);
    let counted = GIB + 2 * margined(10_240);
    let refused = ("burst-2".to_owned(), counted, margined(10_240), ROOM);
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));
}
