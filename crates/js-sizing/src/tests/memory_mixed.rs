//! The remaining maximum of a class whose many runs hold little and few hold much (one build
//! target's many small compile actions and its few large ones): a job is charged the 90th
//! percentile, by run, of what the kept runs that reached its age still held, not the largest.

use super::*;

/// When the runs of these tests end, and when every profile is read unless a test says otherwise.
const E: u64 = 10 * HALF_LIFE_MS;

/// A series of one-second points in MiB whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// `secs` seconds as the parts `(seconds, MiB)` in order.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect()
}

/// A memory profile that learned each `(points, n, ended_ms)` as `n` clean runs ending at
/// `ended_ms`, in order.
fn class_ended(runs: &[(&Vec<u32>, usize, u64)]) -> Profile {
    let mut p = Profile::new(MEMORY_UNIT);
    for &(points, n, ended_ms) in runs {
        for _ in 0..n {
            p.check_and_learn(pts(points), ended_ms, true);
        }
    }
    p
}

/// A memory profile that learned each `(points, n)` as `n` clean runs ending at `E`, in order.
fn class(runs: &[(&Vec<u32>, usize)]) -> Profile {
    let ended: Vec<(&Vec<u32>, usize, u64)> = runs.iter().map(|&(p, n)| (p, n, E)).collect();
    class_ended(&ended)
}

/// `mib` with the margin of the flat memory booking, in bytes: `1.2 x mib + 128 MiB`.
fn margined(mib: u64) -> u64 {
    (mib + mib.div_ceil(5) + 128) * MIB
}

/// A small compile: 3000 MiB for 30 s.
fn small() -> Vec<u32> {
    series(&[(30, 3_000)])
}

/// A large compile: 3000 MiB for its first 30 s, then 40 GiB until its 200th second.
fn large() -> Vec<u32> {
    series(&[(30, 3_000), (170, 40_960)])
}

/// A class of 58 small compiles and 6 large ones, the large one run in ten after nine small ones
/// as a build runs them.
fn mixed() -> Profile {
    let (small, large) = (small(), large());
    let mut runs = Vec::new();
    for _ in 0..6 {
        runs.push((&small, 9));
        runs.push((&large, 1));
    }
    runs.push((&small, 4));
    class(&runs)
}

/// Asserts what a mixed class of 58 small compiles (3000 MiB for 30 s) and 6 large ones (40 GiB
/// from 30 s to 200 s) charges, under a flat booking of 64 GiB: a new job and one 28 s old are
/// charged the 3000 MiB of the small runs with the margin (3728 MiB), since 58 of the 64 runs held
/// that from then on; a job 30 s old, which only the large runs reached, is charged their 40 GiB
/// with the margin (49 280 MiB), as is one in the tail; and under a flat booking of 48 GiB that
/// charge is held to 48 GiB while a new job is still charged 3728 MiB. Catches the remaining
/// maximum taken as the largest of the kept runs (every job of the class would be charged
/// 49 280 MiB from its first second) and a charge that does not rise once a job outlives the
/// small runs.
#[test]
fn a_mixed_class_charges_a_new_job_what_most_runs_held_and_rises_once_they_end() {
    let p = mixed();
    assert_eq!(p.runs(), 64);
    let c = MemoryCurve::from_first_run((&p, &TailSpans::default()), 64 * GIB, E).unwrap();
    assert_eq!(c.age0(), margined(3_000));
    assert_eq!(c.remaining_max(28_000), margined(3_000));
    assert_eq!(c.remaining_max(30_000), margined(40_960));
    assert_eq!(c.remaining_max(130_000), margined(40_960));
    assert_eq!(c.remaining_max(600_000), margined(40_960));
    let capped = MemoryCurve::from_first_run((&p, &TailSpans::default()), 48 * GIB, E).unwrap();
    assert_eq!(capped.age0(), margined(3_000));
    assert_eq!(capped.remaining_max(30_000), 48 * GIB);
}

/// Asserts the percentile at its boundary, runs of 10 s at 1000 MiB or 9000 MiB under a flat
/// booking of 16 GiB: with 2 heavy runs in 20 (one in ten) a new job is charged the small runs'
/// value, with 3 in 20 the heavy one; with 1 heavy run in 9 (fewer than ten runs) the heavy one,
/// so a class of few runs is charged the largest of them. Catches a percentile taken at the wrong
/// rank, or with a strict comparison, and a class of few runs charged below its largest.
#[test]
fn one_heavy_run_in_ten_is_under_the_percentile_and_more_is_not() {
    let (light, heavy) = (series(&[(10, 1_000)]), series(&[(10, 9_000)]));
    for ((lights, heavies), charged) in [
        ((18, 2), margined(1_000)),
        ((17, 3), margined(9_000)),
        ((8, 1), margined(9_000)),
    ] {
        let p = class(&[(&light, lights), (&heavy, heavies)]);
        let c = MemoryCurve::from_first_run((&p, &TailSpans::default()), 16 * GIB, E).unwrap();
        assert_eq!(c.age0(), charged, "{lights} light, {heavies} heavy");
    }
}

/// Asserts that each run weighs its decay weight: 17 light runs (1000 MiB for 10 s) and 3 heavy
/// ones (9000 MiB) all ended at the read charge the heavy value (3 in 20 is more than one in ten),
/// but when the heavy runs ended ten half-lives before the light ones they weigh 1/1024 each and
/// a new job is charged the light value; and when every run is too old to weigh (40 half-lives),
/// the largest is charged. Catches runs counted unweighted, a weight by load (value x weight,
/// which would let the heavy runs carry the percentile), and a class whose runs all weigh 0
/// charged 0 or the smallest.
#[test]
fn each_run_weighs_its_decay_weight_and_a_class_too_old_to_weigh_is_charged_its_largest() {
    let (light, heavy) = (series(&[(10, 1_000)]), series(&[(10, 9_000)]));
    let recent = class_ended(&[(&light, 17, E), (&heavy, 3, E)]);
    let c = MemoryCurve::from_first_run((&recent, &TailSpans::default()), 16 * GIB, E).unwrap();
    assert_eq!(c.age0(), margined(9_000));
    let old = E - 10 * HALF_LIFE_MS;
    let faded = class_ended(&[(&heavy, 3, old), (&light, 17, E)]);
    let c = MemoryCurve::from_first_run((&faded, &TailSpans::default()), 16 * GIB, E).unwrap();
    assert_eq!(c.age0(), margined(1_000));
    let later = E + 40 * HALF_LIFE_MS;
    let c = MemoryCurve::from_first_run((&recent, &TailSpans::default()), 16 * GIB, later).unwrap();
    assert_eq!(c.age0(), margined(9_000));
    let loaded = class(&[(&light, 18), (&heavy, 2)]);
    let c = MemoryCurve::from_first_run((&loaded, &TailSpans::default()), 16 * GIB, E).unwrap();
    assert_eq!(c.age0(), margined(1_000));
}

/// Asserts that a job's present figure is never above its remaining maximum: in a class of 18
/// runs at 1000 MiB and 2 at 10 000 MiB, each 10 s, the booking of slot 0 is the light value
/// (the 90th percentile by run, as a new job is charged, though the two heavy runs carry more
/// than half the load), and a new job is charged the light one, so its present figure is the
/// light one too, and both equal at every age the runs reached. Catches a present figure above
/// the charge, which would let a host's charge `H` fall below its reading, and a booking that
/// weighs each run by its load.
#[test]
fn the_present_figure_is_never_above_the_remaining_maximum() {
    let (light, heavy) = (series(&[(10, 1_000)]), series(&[(10, 10_000)]));
    let p = class(&[(&light, 18), (&heavy, 2)]);
    let c = MemoryCurve::from_first_run((&p, &TailSpans::default()), 16 * GIB, E).unwrap();
    assert_eq!(c.booking(0), margined(1_000));
    assert_eq!(c.remaining_max(0), margined(1_000));
    assert_eq!(c.present(0), margined(1_000));
    for age in (0..10_000).step_by(2_000) {
        assert!(c.present(age) <= c.remaining_max(age), "{age}");
    }
}

/// Asserts check 3 against a mixed class's charge: a small compile does not miss, and a large
/// one does, since at 30 s it holds 40 GiB, above the 3728 MiB it was charged as a new job; a run
/// that holds the small value a little longer (32 s) does not. Catches a miss test still read
/// against the largest of the kept runs, which no large compile of the class would miss.
#[test]
fn a_large_compile_of_a_mixed_class_misses_the_charge_it_had_as_a_new_job() {
    let c = MemoryCurve::from_first_run((&mixed(), &TailSpans::default()), 64 * GIB, E).unwrap();
    assert!(!c.misses(pts(&small())));
    assert!(c.misses(pts(&large())));
    assert!(!c.misses(pts(&series(&[(32, 3_000)]))));
}

/// Asserts the profile's reading of what its runs still held: a run of 500 MiB for 2 s then 100
/// MiB for 2 s still holds 500 MiB from slot 0 and 100 MiB from slot 1, reaches no later slot and
/// no tail; a run of 50 MiB for 130 s then 700 MiB for 10 s still holds 700 MiB from every start
/// slot (its tail peak counts) and 700 MiB in the tail. Catches a remaining peak that leaves out
/// the tail, one read from the slot's own value alone, and a slot no run reached read as 0.
#[test]
fn the_profile_reads_what_its_runs_still_held_from_each_slot() {
    let short = class(&[(&series(&[(2, 500), (2, 100)]), 1)]);
    let (starts, tail) = short.remaining_p90s(E);
    assert_eq!(starts.len(), START_SLOTS);
    assert_eq!(&starts[..3], &[Some(500), Some(100), None]);
    assert_eq!(tail, None);
    let long = class(&[(&series(&[(130, 50), (10, 700)]), 1)]);
    let (starts, tail) = long.remaining_p90s(E);
    assert!(starts.iter().all(|slot| *slot == Some(700)));
    assert_eq!(tail, Some(700));
}
