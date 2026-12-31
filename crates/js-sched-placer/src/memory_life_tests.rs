//! What a queued job is tested by on a host whose memory the walk judges by its sum, under
//! `--placement-curves on` (`docs/design/curve-sum.md`, section 3): the host's sum with the job in
//! it at every offset of the job's own predicted life, from its start to the end of its memory
//! curve, and at no offset after it; each job in the sum charged at each offset what the walk
//! predicts it holds there: a job within its class's runs its curve, and nothing past the curve's
//! end; a job that has outlived every run of its class its flat figure at every offset, since no
//! end of it is predicted.
//!
//! The rig is `memory_room`'s (its `tests` module): host `a` held to 20 GiB, and classes taught 24
//! alike runs each, a point a second: `compile` holds 10 GiB for 20 s, then 1 GiB to its 60th
//! second; `link` 1 GiB for 40 s, then 10 GiB to its 60th; `short` 2 GiB for 20 s. A job that has
//! outlived its class's runs is charged its class's flat figure, the mean of its class's peaks:
//! 10 GiB for `compile`. No host is read, so no sum has a host term.

use js_jobs::{Booked, JobId};

use super::super::Engine;
use super::tests::{
    charge, memory_of, memory_refusal_at, naming, open_of, placed_on, running, totals, walk, world,
};
use crate::engine::rig::Tables;
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// The memory the room holds host `a` to.
const ROOM: u64 = 20 * GIB;

/// An engine over host `a`, its memory judged by curve.
fn farm() -> (Engine, Tables) {
    world((Curves::On, naming(&["a"])), &["a"], BIG)
}

/// Puts the jobs `names` of `class` on `a`, each `age_ms` old and booking `flat`: what each books.
fn run_on_a(
    (engine, tables): (&mut Engine, &Tables),
    (class, names): (&str, &[&str]),
    (flat, age_ms): (u64, u64),
) -> Vec<(&'static str, Booked)> {
    let model = queued_of(tables, &format!("model-{class}"), class);
    let held = |engine: &mut Engine, name: &str| {
        let booked = running(engine, ("a", name), (Some(&model), flat), Some(age_ms));
        ("a", booked)
    };
    names.iter().map(|name| held(engine, name)).collect()
}

/// Asserts a host whose sum is over what it books only after a short job's curve has ended takes
/// the job: with three jobs of `link` 10 s old on `a`, its sum is 3 GiB for 30 s, then 30 GiB
/// (their 10 GiB each from their 40th second) to 50 s, and nothing once their runs end; a queued
/// job of `short`, whose curve is 2 GiB for 20 s, is placed, since over its life the sum with it is
/// 5 GiB, and the 30 GiB from 30 s on, which comes whether or not it runs, is no offset of its
/// life; the sum then holds it for those 20 s. Catches a fit that tests the offsets after the new
/// job's end, which refused it for an overrun it adds nothing to.
#[test]
fn a_host_over_its_memory_only_after_a_short_jobs_curve_ends_takes_the_job() {
    let (mut engine, tables) = farm();
    let links = ["l-1", "l-2", "l-3"];
    let booked = run_on_a((&mut engine, &tables), ("link", &links), (12 * GIB, 10_000));
    let open = open_of(&[("a", Some(ROOM))]);
    let short = queued_of(&tables, "s-1", "short");
    let placed = walk(&mut engine, &[short], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&placed), ["s-1@a"]);
    let held = charge(&engine, "a").unwrap();
    let at = [0, 19_999, 20_000, 29_999, 30_000, 49_999, 50_000];
    let expected = [5 * GIB, 5 * GIB, 3 * GIB, 3 * GIB, 30 * GIB, 30 * GIB, 0];
    assert_eq!(totals(&held, &at), expected);
    assert_eq!(memory_refusal_at(&mut engine, "a"), None);
}

/// Asserts a job is charged at each age its class's curve, nothing past the curve's end while it is
/// within its class's runs, and its flat figure at every offset once it has outlived them: a job
/// of `compile` placed on `a` is charged, at ages 0, 19.999 s, 20 s, 59.999 s, 60 s and an hour,
/// 10 GiB, 10 GiB, 1 GiB, 1 GiB, then nothing, by the walk that places it; the walk when it is
/// 30 s old charges it the same at each of those ages still ahead of it; and the walks when it is
/// 60 s and an hour old, with no end of it predicted, charge it its flat 10 GiB at 0, 1 s, a minute
/// and an hour ahead.
#[test]
fn a_job_is_charged_its_curve_then_nothing_and_once_it_outlives_its_runs_its_flat_figure() {
    let (mut engine, tables) = farm();
    let compile = queued_of(&tables, "c-1", "compile");
    let job = JobId::parse("c-1").unwrap();
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(
        &mut engine,
        std::slice::from_ref(&compile),
        &open,
        &[],
        NOW_MS,
    );
    assert_eq!(placed_on(&decided), ["c-1@a"]);
    let ages = [0, 19_999, 20_000, 59_999, 60_000, 3_600_000];
    let curve = [10 * GIB, 10 * GIB, GIB, GIB, 0, 0];
    let held = charge(&engine, "a").unwrap();
    let placed = ages.map(|age| held.job_at(&job, age).unwrap());
    assert_eq!(placed, curve, "placed");
    let flat = memory_of(decided[0].2);
    let walked_at = |engine: &mut Engine, age_ms: u64| {
        let booked = running(engine, ("a", "c-1"), (Some(&compile), flat), Some(age_ms));
        walk(engine, &[], &open, &[("a", booked)], NOW_MS);
        charge(engine, "a").unwrap()
    };
    let held = walked_at(&mut engine, 30_000);
    let ahead = ages.map(|age| age.checked_sub(30_000));
    let now = ahead.map(|s| s.map(|s| held.job_at(&job, s).unwrap()));
    let still = ages.iter().zip(curve);
    let expected = still.map(|(age, charged)| (*age >= 30_000).then_some(charged));
    assert_eq!(now.to_vec(), expected.collect::<Vec<_>>(), "30 s old");
    for age_ms in [60_000, 3_600_000] {
        let held = walked_at(&mut engine, age_ms);
        let ahead = [0, 1_000, 60_000, 3_600_000].map(|s| held.job_at(&job, s).unwrap());
        assert_eq!(ahead, [10 * GIB; 4], "{age_ms} ms old");
    }
}

/// Asserts a job that has outlived its class's runs is tested at its flat figure within a queued
/// job's life: with a job of `compile` 90 s old (past its class's 60 s of runs, so charged its flat
/// 10 GiB at every offset) and a job of `link` 30 s old on `a`, its sum is 11 GiB for 10 s, then
/// 20 GiB to 30 s, then the compile's 10 GiB for as long as it runs; a queued job of `short`
/// (2 GiB for 20 s) is refused as `memory-curve` at 10 s ahead (20 GiB counted, 2 GiB new), and
/// nothing is placed. Without the compile the link and the job come to 12 GiB at their fullest,
/// which the host books. Catches a sum that charges a job past its class's runs nothing, which
/// placed the job where the compile's flat figure and the link's growth put the host 2 GiB over.
#[test]
fn a_job_past_its_class_s_runs_is_tested_at_its_flat_figure_within_a_new_jobs_life() {
    let (mut engine, tables) = farm();
    let compiles = ["c-1"];
    let mut booked = run_on_a(
        (&mut engine, &tables),
        ("compile", &compiles),
        (12 * GIB, 90_000),
    );
    let links = ["l-1"];
    booked.extend(run_on_a(
        (&mut engine, &tables),
        ("link", &links),
        (12 * GIB, 30_000),
    ));
    let open = open_of(&[("a", Some(ROOM))]);
    let short = queued_of(&tables, "s-1", "short");
    let placed = walk(&mut engine, &[short], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&placed), Vec::<String>::new());
    let held = charge(&engine, "a").unwrap();
    let at = [0, 9_999, 10_000, 29_999, 30_000, 3_600_000];
    let expected = [11 * GIB, 11 * GIB, ROOM, ROOM, 10 * GIB, 10 * GIB];
    assert_eq!(totals(&held, &at), expected);
    let refused = memory_refusal_at(&mut engine, "a");
    let figures = ("s-1".to_owned(), ROOM, 2 * GIB, ROOM);
    assert_eq!(refused, Some((figures, (10_000, 0))));
}
