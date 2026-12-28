//! What a queued job is tested by on a host whose memory the walk judges by its sum, under
//! `--placement-curves on` (`docs/design/curve-sum.md`, section 3): the host's sum with the job in
//! it at every offset from now on, past the end of the job's own curve too, each job in it charged
//! at each age what the walks after charge it at that age, past every run of its class too.
//!
//! The rig is `memory_room`'s (its `tests` module): host `a` held to 20 GiB, and classes taught 24
//! alike runs each, a point a second: `compile` holds 10 GiB for 20 s, then 1 GiB to its 60th
//! second; `link` 1 GiB for 40 s, then 10 GiB to its 60th; `short` 2 GiB for 20 s. A job that has
//! outlived its class's runs is charged its flat figure, the mean of its class's peaks, for as long
//! as it runs: 10 GiB for `compile` and `link`, 2 GiB for `short`. No host is read, so no sum has a
//! host term.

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
    let model = queued_of(tables, "model", class);
    let held = |engine: &mut Engine, name: &str| {
        let booked = running(engine, ("a", name), (Some(&model), flat), Some(age_ms));
        ("a", booked)
    };
    names.iter().map(|name| held(engine, name)).collect()
}

/// Asserts a host whose sum is over what it books only after a short job's curve has ended is
/// refused the job: with three jobs of `link` 10 s old on `a`, its sum is 3 GiB for 30 s, then
/// 30 GiB (their 10 GiB each from their 40th second, and their flat 10 GiB each once past their
/// runs), over the 20 GiB it books; a queued job of `short`, whose curve is 2 GiB for 20 s and
/// then its flat 2 GiB, is refused as `memory-curve` at 30 s ahead (30 GiB counted, 2 GiB new),
/// and nothing is placed. Catches a fit that tests only the offsets where the new job's curve is
/// above 0 (its first 20 s, 3 + 2 GiB), which placed it on a host its own jobs put over 10 s
/// after the job's curve ended.
#[test]
fn a_host_over_its_memory_after_a_short_jobs_curve_ends_is_refused_the_job() {
    let (mut engine, tables) = farm();
    let links = ["l-1", "l-2", "l-3"];
    let booked = run_on_a((&mut engine, &tables), ("link", &links), (12 * GIB, 10_000));
    let open = open_of(&[("a", Some(ROOM))]);
    let short = queued_of(&tables, "s-1", "short");
    let placed = walk(&mut engine, &[short], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&placed), Vec::<String>::new());
    let held = charge(&engine, "a").unwrap();
    let at = [0, 29_999, 30_000, 49_999, 50_000, 3_600_000];
    let expected = [3 * GIB, 3 * GIB, 30 * GIB, 30 * GIB, 30 * GIB, 30 * GIB];
    assert_eq!(totals(&held, &at), expected);
    let refused = memory_refusal_at(&mut engine, "a");
    let figures = ("s-1".to_owned(), 30 * GIB, 2 * GIB, ROOM);
    assert_eq!(refused, Some((figures, (30_000, 0))));
}

/// Asserts a job of a class whose runs end before it does is charged at placement what the walks
/// after charge it once it is that old: a job of `compile` placed on `a` is charged, at ages 0,
/// 19.999 s, 20 s, 59.999 s, 60 s and an hour, 10 GiB, 10 GiB, 1 GiB, 1 GiB and then its flat
/// 10 GiB past its class's runs, by the walk that places it; and the walks when it is 30 s, 60 s
/// and an hour old charge it the same at each of those ages still ahead of it. Catches a curve
/// that ends where the class's runs end (0 from 60 s at the walk that places it), while every walk
/// once the job is 60 s old charges it 10 GiB for as long as it runs: a charge that rises with no
/// new placement, which no placement tested.
#[test]
fn a_job_is_charged_at_placement_what_it_is_charged_once_it_outlives_its_class_s_runs() {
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
    let then = [10 * GIB, 10 * GIB, GIB, GIB, 10 * GIB, 10 * GIB];
    let held = charge(&engine, "a").unwrap();
    let placed = ages.map(|age| held.job_at(&job, age).unwrap());
    assert_eq!(placed, then, "placed");
    let flat = memory_of(decided[0].2);
    for age_ms in [30_000, 60_000, 3_600_000] {
        let booked = running(
            &mut engine,
            ("a", "c-1"),
            (Some(&compile), flat),
            Some(age_ms),
        );
        walk(&mut engine, &[], &open, &[("a", booked)], NOW_MS);
        let held = charge(&engine, "a").unwrap();
        let ahead = ages.map(|age| age.checked_sub(age_ms));
        let now = ahead.map(|s| s.map(|s| held.job_at(&job, s).unwrap()));
        let still = ages.iter().zip(then);
        let expected = still.map(|(age, charged)| (*age >= age_ms).then_some(charged));
        assert_eq!(
            now.to_vec(),
            expected.collect::<Vec<_>>(),
            "{age_ms} ms old"
        );
    }
}

/// Asserts a host whose jobs will be charged their flat figures once they outlive their class's
/// runs is refused a job those figures leave no room for: with two jobs of `compile` 30 s old on
/// `a`, its sum is 2 GiB for 30 s, then their flat 10 GiB each for as long as they run, the 20 GiB
/// it books; a queued job of `short` (2 GiB for 20 s, then its flat 2 GiB) is refused as
/// `memory-curve` at 30 s ahead (20 GiB counted, 2 GiB new), and nothing is placed. Catches a sum
/// whose jobs end with their class's runs (2 GiB for 30 s, then nothing), which placed the job, and
/// whose walks, 40 s later, with no placement between, charged the three jobs 22 GiB of the 20 GiB
/// the host books.
#[test]
fn a_host_is_refused_a_job_its_jobs_leave_no_room_for_once_they_outlive_their_runs() {
    let (mut engine, tables) = farm();
    let compiles = ["c-1", "c-2"];
    let flat = 12 * GIB;
    let booked = run_on_a(
        (&mut engine, &tables),
        ("compile", &compiles),
        (flat, 30_000),
    );
    let open = open_of(&[("a", Some(ROOM))]);
    let short = queued_of(&tables, "s-1", "short");
    let placed = walk(&mut engine, &[short], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&placed), Vec::<String>::new());
    let held = charge(&engine, "a").unwrap();
    let at = [0, 29_999, 30_000, 3_600_000];
    assert_eq!(totals(&held, &at), [2 * GIB, 2 * GIB, ROOM, ROOM]);
    let refused = memory_refusal_at(&mut engine, "a");
    let figures = ("s-1".to_owned(), ROOM, 2 * GIB, ROOM);
    assert_eq!(refused, Some((figures, (30_000, 0))));
}
