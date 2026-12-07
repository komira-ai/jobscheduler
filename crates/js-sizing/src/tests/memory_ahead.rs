//! What a running job is charged as still to hold at each slot ahead of it
//! ([`MemoryCurve::ahead`]): the 90th percentile by run, at each slot, of what the kept runs that
//! reached its own slot held there.

use super::*;

/// When the runs of these tests end, and when every profile is read: each run weighs the same.
const E: u64 = 10 * HALF_LIFE_MS;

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

/// The curve of `p` for a class booked flat at 4 GiB, from its first kept run.
fn curve(p: &Profile) -> MemoryCurve {
    MemoryCurve::from_first_run((p, &TailSpans::default()), 4 * GIB, E).unwrap()
}

/// `n` slots of `value`.
fn slots(n: usize, value: u64) -> Vec<u64> {
    vec![value; n]
}

/// Asserts that a job whose runs peak late is charged its peak where the runs held it and what
/// they held before it, not its peak from its first second: 24 runs hold 1000 MiB for 10 s and
/// then 3000 MiB for 10 s, so a new job is charged 1328 MiB for its first five slots, 3728 MiB
/// for the next five and nothing from 20 s on (every run had ended); a job 12 s old is charged
/// 3728 MiB for the four slots its runs still held the peak and nothing after; at every slot the
/// charge is at most the remaining maximum (3728 MiB from age 0). Catches a running job charged
/// one remaining peak at every slot (5 x 3728 MiB on a host that holds them early, when they hold
/// 5 x 1328 MiB), and a charge kept after every run ended.
#[test]
fn a_job_whose_runs_peak_late_is_charged_its_peak_only_where_they_held_it() {
    let p = class(&[(&series(&[(10, 1000), (10, 3000)]), 24)]);
    let c = curve(&p);
    let young = [
        slots(5, margined(1000)),
        slots(5, margined(3000)),
        slots(MEMORY_SLOTS - 10, 0),
    ]
    .concat();
    assert_eq!(c.ahead(0), young);
    let older = [slots(4, margined(3000)), slots(MEMORY_SLOTS - 4, 0)].concat();
    assert_eq!(c.ahead(12_000), older);
    for age in [0, 4_000, 12_000, 18_000] {
        let most = c.remaining_max(age);
        assert!(c.ahead(age).iter().all(|held| *held <= most), "{age}");
    }
}

/// Asserts the runs a job is charged by at each slot are those that reached its own slot and were
/// still running at that slot: 22 runs hold 2000 MiB for 10 s and two more hold 2000 MiB for
/// 10 s and then 3000 MiB for 20 s. A new job is charged 2528 MiB (2000 MiB with the margin) for
/// its first five slots and the two long runs' 3728 MiB for the ten after (a job charged there is
/// still running, so the 22 runs that ended do not count as holding nothing), and nothing from
/// 30 s on; a job 12 s old, which only the two long runs reached, is charged their 3728 MiB until
/// 30 s and nothing after. Catches a run that ended counted as holding nothing (the young job
/// charged 0 from 10 s while the two long runs held 3000 MiB), a charge taken from every kept
/// run whatever its length, and a run that ended counted at its last value.
#[test]
fn a_job_is_charged_by_the_runs_still_running_at_each_slot() {
    let short = series(&[(10, 2000)]);
    let long = series(&[(10, 2000), (20, 3000)]);
    let p = class(&[(&short, 22), (&long, 2)]);
    let c = curve(&p);
    let young = [
        slots(5, margined(2000)),
        slots(10, margined(3000)),
        slots(MEMORY_SLOTS - 15, 0),
    ]
    .concat();
    assert_eq!(c.ahead(0), young);
    let older = [slots(9, margined(3000)), slots(MEMORY_SLOTS - 9, 0)].concat();
    assert_eq!(c.ahead(12_000), older);
}

/// Asserts the ends of the rule: a run that held more than the flat booking is charged the flat
/// booking there; a job past 128 s is charged what its runs held in the span of 32 s it is in
/// (their 2000 MiB after 128 s with the margin) and nothing from the span after, which none of
/// them reached; a job whose own slot no kept run reached is charged the flat booking at every
/// slot; and a slot 128 s ahead reads what the runs held after 128 s. Runs of 140 s hold 1000
/// MiB, then 5000 MiB for the 10 s from 60 s, then 2000 MiB from 128 s on. Catches a charge above
/// the flat booking, a tail charged by its start slots, a job in its tail charged after every run
/// had ended, and a job that outlived its runs charged nothing.
#[test]
fn the_tail_the_flat_booking_and_a_job_past_its_runs() {
    let long = series(&[(60, 1000), (10, 5000), (58, 1000), (12, 2000)]);
    let p = class(&[(&long, 24)]);
    let c = curve(&p);
    let young = c.ahead(0);
    assert_eq!(young[0], margined(1000));
    assert_eq!(
        young[30],
        4 * GIB,
        "5000 MiB is above the 4 GiB flat booking"
    );
    assert_eq!(young[TAIL_SLOT], margined(2000));
    let tail = [slots(15, margined(2000)), slots(MEMORY_SLOTS - 15, 0)].concat();
    assert_eq!(c.ahead(130_000), tail);
    let short = class(&[(&series(&[(10, 1000)]), 24)]);
    assert_eq!(curve(&short).ahead(20_000), slots(MEMORY_SLOTS, 4 * GIB));
}
