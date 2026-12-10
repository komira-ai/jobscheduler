//! A class whose runs are mostly short and a few long and large, under `--placement-curves on`
//! (`memory_room`): a running job is charged at each slot ahead the 90th percentile of what the
//! runs that reached its own age held at the age it will be there, a run that had ended by then
//! counting as holding nothing (`js_sizing::MemoryCurve::ahead`), and a host's charge is the sum
//! of those rows slot by slot.
//!
//! The farm's case: one Linux host refused about 1,200 placements a pass as `memory-curve`,
//! counting 220,488 MiB against the 219,119 MiB it books while its jobs held 82,962 MiB. Its
//! compiles were charged at each slot ahead what their class's runs still running at that age
//! held there; for a class of many short compiles and a few long, large ones, that is the large
//! ones from the age the short ones end on, so a compile two minutes old was charged a large
//! compile's 39,860 MiB at 23 minutes ahead, though 3 of its class's 71 runs that day held that
//! much and the rest had ended by 19 minutes. Every young job of such a class on the host was
//! charged that at once.
//!
//! The class here, `mixed`, is taught 24 runs, 8 s a point, the two long ones first (so they
//! weigh least):
//! - 22 short runs hold 1 GiB to their 96th second, 8 GiB for the next 32 s, then 1 GiB to their
//!   256th second, and end;
//! - 2 long runs hold the same to their 256th second, then 24 GiB to their 800th.
//!
//! So a job younger than 256 s is charged the short runs' row and nothing from its 256th second,
//! when more than nine in ten of the runs that reached its age had ended; one 256 s old or more,
//! which only the long runs reached, is charged their 24 GiB with the margin.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobRecord};
use js_sizing::MEMORY_SLOTS;

use super::super::Engine;
use super::tests::{
    charge, hear, memory_of, memory_refusal, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books beside the nineteen running jobs: more than their peaks charged where
/// each comes, less than each job's own peak charged at once.
const ROOM: u64 = 128 * GIB;

/// What host `a` books for the jobs placed together.
const ROOM_BURST: u64 = 32 * GIB;

/// How many jobs of the class run on `a` in the farm's case.
const RUNNING: u64 = 19;

/// What each running job reports holding: the 1 GiB of its runs' first 96 s.
const HELD: u64 = GIB;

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

/// Teaches `engine`'s history the 2 long runs of `mixed`, then its 22 short ones.
fn teach(engine: &mut Engine, tables: &Tables) {
    let start = [(96, 1_024), (32, 8_192), (128, 1_024)];
    let short = series(&start);
    let long = series(&[start.as_slice(), &[(544, 24_576)]].concat());
    let runs = std::iter::repeat_n(&long, 2).chain(std::iter::repeat_n(&short, 22));
    for (at, points) in runs.enumerate() {
        let id = format!("mixed-{at:02}");
        let job = memory_run_at(tables, (&id, "mixed"), (8, points));
        assert!(engine.sizes().observe(&job, run_booking()), "{id}");
    }
}

/// An engine under `curves` over host `a` (named for memory), taught `mixed`.
fn taught(curves: Curves) -> (Engine, Tables) {
    let (mut engine, tables) = world((curves, naming(&["a"])), &["a"], BIG);
    teach(&mut engine, &tables);
    (engine, tables)
}

/// What a job of `mixed` books flat: the memory a walk in mode `off` gives it.
fn flat() -> u64 {
    let (mut off, tables) = taught(Curves::Off);
    let probe = queued_of(&tables, "probe", "mixed");
    let open = open_of(&[("a", None)]);
    let decided = walk(&mut off, &[probe], &open, &[], NOW_MS);
    memory_of(decided[0].2)
}

/// Runs a job of `mixed` on `a` for each age of `ages_ms`, named `mixed-run-<n>`, each reporting
/// [`HELD`] 1 s before the walk, and hears `a` show `used` then: the room's bookings of the jobs.
fn running_on_a(
    (engine, tables): (&mut Engine, &Tables),
    ages_ms: &[u64],
    used: u64,
) -> Vec<(&'static str, Booked)> {
    let model = queued_of(tables, "model", "mixed");
    let flat = flat();
    let mut names = Vec::new();
    let mut booked = Vec::new();
    for (n, age_ms) in ages_ms.iter().enumerate() {
        let name = format!("mixed-run-{n:02}");
        let job = running(engine, ("a", &name), (Some(&model), flat), Some(*age_ms));
        booked.push(("a", job));
        names.push(name);
    }
    let memory: BTreeMap<String, u64> = names.into_iter().map(|name| (name, HELD)).collect();
    engine.jobs_memory_heard(&host("a"), &memory, at(NOW_MS - 1_000));
    hear(engine, "a", (1, used), NOW_MS - 1_000);
    booked
}

/// What one job of `mixed` `age_ms` old, alone on `a` and reporting nothing, is charged at each
/// slot ahead.
fn row_at(age_ms: u64) -> Vec<u64> {
    let (mut engine, tables) = taught(Curves::On);
    let model = queued_of(&tables, "model", "mixed");
    let held = (Some(&model), flat());
    let booked = [("a", running(&mut engine, ("a", "one"), held, Some(age_ms)))];
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(ROOM))]);
    assert!(walk(&mut engine, &[], &open, &booked, NOW_MS).is_empty());
    charge(&engine, "a").unwrap().jobs
}

/// The slots ahead at which a job `age_ms` old will be at least `from_ms` old for all of the
/// slot: from the first such slot to the last.
fn from_age(age_ms: u64, from_ms: u64) -> std::ops::Range<usize> {
    let first = (0..MEMORY_SLOTS).find(|slot| {
        let (start, _) = js_sizing::memory_slot_ms(*slot);
        age_ms + start >= from_ms
    });
    first.unwrap_or(MEMORY_SLOTS)..MEMORY_SLOTS
}

/// Asserts the rig: `mixed` books flat its long runs' 24 GiB with the margin (the 95th percentile
/// of its runs' peaks), rounded up to less than 256 MiB more, so the long runs' figures are not
/// held to the flat booking; and a new job's row is its short runs' 8 GiB peak with the margin
/// at its 96th to 128th second. Catches a rig whose numbers are not the ones the tests here reason
/// from.
#[test]
fn the_class_books_its_long_runs_peak_flat() {
    let flat = flat();
    assert!(flat >= margined(24_576), "{flat}");
    assert!(flat < margined(24_576) + 256 * MIB, "{flat}");
    let mut engine = taught(Curves::On).0;
    let tables = Tables::new();
    let key = JobSizes::key_of(&queued_of(&tables, "probe", "mixed"));
    let fresh = engine.age0_charge(Some(&key), flat, at(NOW_MS));
    assert_eq!(fresh[0], margined(1_024));
    assert_eq!(fresh[50], margined(8_192));
    assert_eq!(*fresh.iter().max().unwrap(), margined(8_192));
}

/// Asserts the farm's case, the over-count this change is for: nineteen jobs of `mixed`, 2 s to 74
/// s old (4 s apart) and each reporting 1 GiB on a host that shows 20 GiB in use, are each charged
/// their short runs' 8 GiB peak with the margin only around their 96th to 128th second and 1 GiB
/// with the margin before it and after it to their 256th, and after it only the 1 GiB each reports
/// holding now (a job is charged at least that at every slot), as nine in ten of the runs that
/// reached their age had ended by then: the host's charge at its fullest is the peaks of the jobs
/// whose peaks meet there, far below nineteen peaks, and a queued job of `mixed` (its own peak 96 s
/// to 128 s ahead) is placed on the host that books 128 GiB. The sum of each job's own peak
/// (nineteen of about 9,958 MiB and the queued one's) is above what the host books: only the charge
/// slot by slot places it. Before, each job was charged the two long runs' 24 GiB with the margin
/// at every slot from its 256th second on, nineteen of about 29,619 MiB at once from 254 s ahead,
/// and the queued job was refused there as `memory-curve`. Catches a young job of a class with rare
/// long runs charged as one of them at the ages only they reached, and a host's charge that adds
/// its jobs' peaks whatever the slot.
#[test]
fn jobs_of_a_class_with_rare_long_runs_are_charged_what_most_of_its_runs_held() {
    let (mut engine, tables) = taught(Curves::On);
    let ages: Vec<u64> = (0..RUNNING).map(|n| 2_000 + n * 4_000).collect();
    let used = RUNNING * HELD + GIB;
    let booked = running_on_a((&mut engine, &tables), &ages, used);
    let open = open_of(&[("a", Some(ROOM))]);
    let held = walk(&mut engine, &[], &open, &booked, NOW_MS);
    assert!(held.is_empty());
    let host_charge = charge(&engine, "a").unwrap();
    assert_eq!(host_charge.residual, GIB);
    let peak = margined(8_192);
    assert!(host_charge.jobs.iter().all(|slot| *slot < 11 * peak));
    assert_eq!(host_charge.jobs[MEMORY_SLOTS - 1], RUNNING * HELD);
    assert!((RUNNING + 1) * peak > ROOM);
    let queued = queued_of(&tables, "new-mixed", "mixed");
    let decided = walk(&mut engine, &[queued], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&decided), ["new-mixed@a"]);
    assert_eq!(memory_refusal(&mut engine, "a"), None);
}

/// Asserts that jobs placed together whose peaks meet are still refused: four queued jobs of
/// `mixed`, each charged its short runs' 8 GiB peak with the margin at its 96th to 128th second,
/// peak together, so a host that books 32 GiB and shows 1 GiB in use takes three (1 GiB and three
/// times about 9,958 MiB is about 30,899 MiB) and refuses the fourth at the slot of its peak,
/// counting the three. Catches a charge that lets jobs of one class placed together, whose peaks
/// meet, overfill a host.
#[test]
fn jobs_of_the_class_placed_together_whose_peaks_meet_are_still_refused() {
    let (mut engine, tables) = taught(Curves::On);
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let queued: Vec<JobRecord> = (0..4)
        .map(|n| queued_of(&tables, &format!("burst-{n}"), "mixed"))
        .collect();
    let open = open_of(&[("a", Some(ROOM_BURST))]);
    let decided = walk(&mut engine, &queued, &open, &[], NOW_MS);
    assert_eq!(placed_on(&decided), ["burst-0@a", "burst-1@a", "burst-2@a"]);
    let counted = GIB + 3 * margined(8_192);
    let refused = ("burst-3".to_owned(), counted, margined(8_192), ROOM_BURST);
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));
}

/// Asserts that a job past the age at which its class's runs peaked is charged what they held
/// after it: a job of `mixed` 140 s old (past the short runs' peak, which ended at its 128th
/// second) is charged 1 GiB with the margin at every slot to its 256th second and nothing after,
/// not the long runs' 24 GiB from its 256th second, since nine in ten of the runs that reached
/// its age held at most 1 GiB from it on. Before, it was charged 24 GiB with the margin at every
/// slot from 116 s ahead to 660 s ahead. Catches a job charged at a slot more than the runs that
/// reached its own age went on to hold.
#[test]
fn a_job_past_its_class_s_peak_is_charged_what_its_runs_held_after_it() {
    let row = row_at(140_000);
    assert!(row.iter().all(|slot| *slot <= margined(1_024)), "{row:?}");
    assert_eq!(row[0], margined(1_024));
    let late = from_age(140_000, 256_000);
    assert!(row[late].iter().all(|slot| *slot == 0));
}

/// Asserts the other end of the rule: a job of `mixed` 300 s old has outlived every short run, so
/// the runs that reached its age are the two long ones, and it is charged their 24 GiB with the
/// margin at every slot to their 800th second and nothing after. Catches a job held to the short
/// runs' figures once only the long runs reached its age.
#[test]
fn a_job_that_outlived_the_short_runs_is_charged_what_the_long_runs_held() {
    let row = row_at(300_000);
    assert_eq!(row[0], margined(24_576));
    let before_end = 0..from_age(300_000, 800_000).start;
    assert!(row[before_end].iter().all(|slot| *slot == margined(24_576)));
    assert_eq!(row[MEMORY_SLOTS - 1], 0);
}
