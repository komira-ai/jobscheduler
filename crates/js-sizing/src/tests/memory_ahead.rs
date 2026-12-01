//! A running job's full memory curve from its age ([`MemoryCurve::ahead`]): at each slot ahead,
//! the 90th percentile by run of what the kept runs that reached its age held there.

use super::*;

/// When the runs of these tests end, and when every profile is read: each run weighs the same.
const E: u64 = 10 * HALF_LIFE_MS;

/// The flat memory booking of the classes of these tests: above every figure with its margin.
const FLAT: u64 = 64 * GIB;

/// A series of one-second points in MiB whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// A memory profile that learned each `(points, n)` as `n` clean runs ending at `E`, in order.
fn class(runs: &[(&Vec<u32>, usize)]) -> Profile {
    let mut p = Profile::new(MEMORY_UNIT);
    for &(points, n) in runs {
        for _ in 0..n {
            p.check_and_learn(pts(points), E, true);
        }
    }
    p
}

/// `secs` seconds as the parts `(seconds, MiB)` in order.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect()
}

/// `mib` with the margin of the flat memory booking, in bytes: `1.2 x mib + 128 MiB`.
fn margined(mib: u64) -> u64 {
    (mib + mib.div_ceil(5) + 128) * MIB
}

/// The curve the placer books for `p`, booked flat at [`FLAT`].
fn curve(p: &Profile) -> MemoryCurve {
    MemoryCurve::from_first_run(p, FLAT, E).unwrap()
}

/// `n` slots of `value`.
fn slots(value: u64, n: usize) -> Vec<u64> {
    vec![value; n]
}

/// Asserts a class whose runs hold 1000 MiB for 20 s, then 8000 MiB until their 40th second,
/// charges a new job 1000 MiB (with the margin) over the 10 slots ahead, 8000 MiB over the next
/// 10 and nothing from the 20th slot on, where its remaining maximum charged 8000 MiB at every
/// slot; and a job 25 s old 8000 MiB over the 8 slots left of its runs and nothing after. Catches
/// a curve that charges the peak at every slot, one read from the job's age 0 whatever its age,
/// and one that charges a run after it ended.
#[test]
fn a_job_is_charged_its_peak_only_at_the_slots_its_class_held_it() {
    let p = class(&[(&series(&[(20, 1_000), (20, 8_000)]), 24)]);
    let c = curve(&p);
    let young = [
        slots(margined(1_000), 10),
        slots(margined(8_000), 10),
        slots(0, CURVE_SLOTS - 20),
    ]
    .concat();
    assert_eq!(c.ahead(0), young);
    assert_eq!(c.remaining_max(0), margined(8_000));
    let older = [slots(margined(8_000), 8), slots(0, CURVE_SLOTS - 8)].concat();
    assert_eq!(c.ahead(25_000), older);
}

/// Asserts the runs are chosen as the remaining maximum chooses them: of 58 runs that hold 3000
/// MiB for 30 s and 6 that then hold 40 GiB until their 200th second, a new job is charged 3000
/// MiB over the 15 slots ahead and nothing after (the 6 large runs are under one in ten of the
/// 64), and a job 40 s old, which only the large runs reached, 40 GiB at every slot. No slot of
/// any age is above that age's remaining maximum. Catches a percentile taken over every kept run
/// whatever the job's age, and one taken over the runs that reached each slot ahead.
#[test]
fn the_runs_that_reached_the_jobs_age_are_the_ones_charged() {
    let small = series(&[(30, 3_000)]);
    let large = series(&[(30, 3_000), (170, 40_960)]);
    let p = class(&[(&small, 58), (&large, 6)]);
    let c = curve(&p);
    let young = [slots(margined(3_000), 15), slots(0, CURVE_SLOTS - 15)].concat();
    assert_eq!(c.ahead(0), young);
    assert_eq!(c.ahead(40_000), slots(margined(40_960), CURVE_SLOTS));
    for age_ms in (0..=140_000).step_by(1_000) {
        let most = c.remaining_max(age_ms);
        let ahead = c.ahead(age_ms);
        assert_eq!(ahead.len(), CURVE_SLOTS, "age {age_ms} ms");
        let above = ahead.iter().position(|held| *held > most);
        assert_eq!(above, None, "age {age_ms} ms");
    }
}

/// Asserts the tail: runs that hold 1000 MiB for 100 s and 6000 MiB until their 200th second
/// charge a new job 1000 MiB over its first 50 slots, 6000 MiB over the rest of its start slots
/// and at the slot from 128 s ahead on (their peak after 128 s), and a job 130 s old its remaining
/// maximum, that peak, at every slot. Catches a tail slot charged 0 or from the start slots, and
/// a job in the tail charged by start slots.
#[test]
fn the_slot_from_128_s_on_and_a_job_in_the_tail_are_charged_the_peak_after_128_s() {
    let p = class(&[(&series(&[(100, 1_000), (100, 6_000)]), 24)]);
    let c = curve(&p);
    let young = [
        slots(margined(1_000), 50),
        slots(margined(6_000), CURVE_SLOTS - 50),
    ]
    .concat();
    assert_eq!(c.ahead(0), young);
    assert_eq!(c.ahead(130_000), slots(margined(6_000), CURVE_SLOTS));
    assert_eq!(c.remaining_max(130_000), margined(6_000));
}

/// Asserts a job older than every kept run (they end at 20 s) is charged its flat booking at
/// every slot, as its remaining maximum charges it, and a figure is never above the flat
/// booking: runs that hold 70 GiB charge a new job 64 GiB. Catches an outlived job charged 0
/// and a figure above flat.
#[test]
fn an_outlived_job_is_charged_flat_and_no_figure_is_above_flat() {
    let p = class(&[(&series(&[(20, 1_000)]), 24)]);
    let c = curve(&p);
    assert_eq!(c.ahead(30_000), slots(FLAT, CURVE_SLOTS));
    let p = class(&[(&series(&[(20, 70 * 1_024)]), 24)]);
    let young = [slots(FLAT, 10), slots(0, CURVE_SLOTS - 10)].concat();
    assert_eq!(curve(&p).ahead(0), young);
}

/// Asserts that with fewer than ten runs of equal weight a slot is charged the largest of them:
/// of two runs holding 1000 MiB and one holding 5000 MiB over 10 s, a new job is charged 5000
/// MiB. Catches a median or a mean taken in place of the 90th percentile by run.
#[test]
fn with_fewer_than_ten_runs_a_slot_is_charged_the_largest() {
    let light = series(&[(10, 1_000)]);
    let heavy = series(&[(10, 5_000)]);
    let p = class(&[(&light, 2), (&heavy, 1)]);
    let young = [slots(margined(5_000), 5), slots(0, CURVE_SLOTS - 5)].concat();
    assert_eq!(curve(&p).ahead(0), young);
}
