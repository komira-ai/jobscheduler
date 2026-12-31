//! A job whose own class has kept no run, under `--placement-curves on`, is charged by the curve of
//! the class it is read by (its target class here) at the 90th percentile of that class's kept runs
//! (the nearest rank: the `ceil(0.9 x n)`-th smallest): at each point, the largest, over the
//! lengths the runs reach past it, of that percentile over the runs at least that long; or at their
//! recency-weighted mean there, the class's own reading, where that is the larger.
//!
//! The rig: a target whose ten compiles each ran under a key of their own for 600 s, eight of them
//! at 2 GiB throughout and two at 2 GiB for 400 s and 20 GiB from then on. A new compile of the
//! target is as likely to be one of the two as one of the eight: at 400 s the 9th smallest of the
//! ten is 20 GiB, where their mean is 5.6 GiB.

use js_jobs::{Booked, JobRecord};

use super::super::Engine;
use super::tests::{hear, memory_refusal_at, naming, open_of, placed_on, walk, world};
use crate::engine::rig::Tables;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// The seconds of a point of the runs' memory series.
const EVERY: u32 = 8;

/// The `size-class` label of the target's compiles: its target and kind.
const TARGET: &str = "lib.mojo-compile.build";

/// The `size-fallback` label of the compiles: their kind.
const KIND: &str = "mojo-compile.build.kind";

/// The history key of the target's compile of `output`.
fn compile(output: &str) -> String {
    format!("komira//src/lib:lib mojo_compile {output}/lib.mojoc")
}

/// Teaches the engine's history the target's ten compiles (the module docs), the two that grow
/// first, so that the recency weights put their mean no higher than 5.6 GiB.
fn teach_target(engine: &mut Engine, tables: &Tables) {
    let light = vec![2_048; 75];
    let heavy = [vec![2_048; 50], vec![20_480; 25]].concat();
    let runs = std::iter::repeat_n(&heavy, 2).chain(std::iter::repeat_n(&light, 8));
    teach_runs(engine, tables, runs);
}

/// Teaches the engine's history the target's compiles of `runs`, each a memory series of a point
/// every [`EVERY`] seconds, in order: the last the most recent.
fn teach_runs<'a>(engine: &mut Engine, tables: &Tables, runs: impl Iterator<Item = &'a Vec<u32>>) {
    for (n, points) in runs.enumerate() {
        let spec = spec_of_action(&compile(&format!("old{n}")), (TARGET, KIND));
        let job = memory_run_of(tables, (&format!("old-{n}"), spec), (EVERY, points));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
}

/// Walks a new compile of the target, whose key has never run, over an empty host `a` held to
/// `room`, which shows 1 GiB in use: the placements and the engine.
fn place_new(room: u64) -> (Vec<String>, Engine) {
    place_new_after(room, teach_target)
}

/// [`place_new`] with the target's history taught by `teach`.
fn place_new_after(room: u64, teach: fn(&mut Engine, &Tables)) -> (Vec<String>, Engine) {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    teach(&mut engine, &tables);
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let new: JobRecord = queued_spec(
        &tables,
        "new",
        spec_of_action(&compile("new"), (TARGET, KIND)),
    );
    let open = open_of(&[("a", Some(room))]);
    let no_jobs: [(&str, Booked); 0] = [];
    let decided = walk(&mut engine, &[new], &open, &no_jobs, NOW_MS);
    (placed_on(&decided), engine)
}

/// Asserts a host held to 12 GiB, room for the ten compiles' mean at every point but not for
/// 20 GiB, refuses the new compile as `memory-curve` at 400 s ahead, where two of the ten grew to
/// 20 GiB: nothing else counted there (the reading has faded out of the sum), 20 GiB new. Catches
/// the target's curve read at its runs' mean (5.6 GiB at most), which placed it.
#[test]
fn a_host_with_room_for_the_mean_but_not_the_90th_percentile_refuses_a_new_compile() {
    let room = 12 * GIB;
    let (placed, mut engine) = place_new(room);
    assert_eq!(placed, Vec::<String>::new());
    let figures = ("new".to_owned(), 0, 20 * GIB, room);
    assert_eq!(
        memory_refusal_at(&mut engine, "a"),
        Some((figures, (400_000, 0)))
    );
}

/// Asserts a host held to 32 GiB, room for the 20 GiB the new compile is predicted at 400 s and for
/// its flat booking, places it. Catches a new compile charged more than any of the ten runs held at
/// a point.
#[test]
fn a_host_with_room_for_the_90th_percentile_places_a_new_compile() {
    let (placed, _) = place_new(32 * GIB);
    assert_eq!(placed, ["new@a"]);
}

/// Teaches the target nine compiles at 2 GiB throughout and then one, the most recent, at 2 GiB
/// for 400 s and 40 GiB from then on: at 400 s the 9th smallest of the ten is 2 GiB, and their
/// recency-weighted mean is at least their plain mean, 5.8 GiB.
fn teach_one_recent_heavy(engine: &mut Engine, tables: &Tables) {
    let light = vec![2_048; 75];
    let heavy = [vec![2_048; 50], vec![40_960; 25]].concat();
    let runs = std::iter::repeat_n(&light, 9).chain(std::iter::once(&heavy));
    teach_runs(engine, tables, runs);
}

/// Asserts a new compile is charged its target's recency-weighted mean where that is above the
/// 90th percentile: a host held to 5 GiB, room for the 2 GiB of the ten compiles' 9th smallest at
/// every point, refuses it as `memory-curve` at 400 s ahead, where the one recent run grew to
/// 40 GiB and lifts the mean to 5.8 GiB or more; a host held to 48 GiB, room for any mean of
/// the ten, places it. Catches the 90th percentile alone, which placed it on the 5 GiB host.
#[test]
fn a_new_compile_is_charged_its_targets_weighted_mean_where_that_is_above_the_90th_percentile() {
    let room = 5 * GIB;
    let (placed, mut engine) = place_new_after(room, teach_one_recent_heavy);
    assert_eq!(placed, Vec::<String>::new());
    let ((job, counted, predicted, held), at) =
        memory_refusal_at(&mut engine, "a").expect("a refusal");
    assert_eq!(
        (job.as_str(), counted, held, at),
        ("new", 0, room, (400_000, 0))
    );
    assert!(predicted >= 58 * GIB / 10, "the weighted mean, {predicted}");
    let (placed, _) = place_new_after(48 * GIB, teach_one_recent_heavy);
    assert_eq!(placed, ["new@a"]);
}
