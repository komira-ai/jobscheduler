//! The remaining maximum of a memory curve and the six memory checks of a class.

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

/// The curve of `p` for a class booked flat at 4 GiB.
fn curve(p: &Profile) -> MemoryCurve {
    MemoryCurve::of((p, &TailSpans::default()), 4 * GIB, E).unwrap()
}

/// Asserts a job past its class's peak is charged less than flat after it and its peak before:
/// the runs hold 3000 MiB for 10 s, then 1000 MiB until 20 s, so a new job is charged 3728 MiB
/// (the peak with the margin), a job in the second half 1328 MiB, both under the 4 GiB flat
/// booking, and `age0` is the remaining maximum at age 0. Catches a remaining maximum that stays
/// at the peak after it, and one that is flat.
#[test]
fn a_job_past_its_peak_is_charged_less_than_flat() {
    let p = class(&[(&series(&[(10, 3000), (10, 1000)]), 24)]);
    let c = curve(&p);
    assert_eq!(c.remaining_max(0), margined(3000));
    assert_eq!(c.age0(), margined(3000));
    assert_eq!(c.remaining_max(12_000), margined(1000));
    assert_eq!(c.remaining_max(18_000), margined(1000));
    assert!(c.age0() < 4 * GIB);
}

/// Asserts the sparse end: the first 24 runs end at 20 s and two last to 30 s holding 1500 MiB
/// there, so slots 10 to 14 are reached by two runs. A job at 24 s is charged those runs' own value
/// with the margin (1628 MiB), not flat, while the booking there is nothing (24 of the 26 runs that
/// reached age 0 had ended); a run that held 3500 MiB is charged flat there, never above it, while
/// a new job is charged the 3728 MiB that 24 of the 26 runs held (the two heavier runs are under
/// one in ten); and `reach` reads 2 there, 26 at slot 0, and the tail slot for a slot past it.
/// Catches a sparse slot charged flat, one charged above flat, a reach that reads past the tail,
/// and an age-0 charge taken from the two heavier runs alone.
#[test]
fn a_slot_one_to_three_runs_reached_is_charged_their_own_value_at_most_flat() {
    let base = series(&[(10, 1000), (10, 3000)]);
    let long = series(&[(10, 1000), (10, 3000), (10, 1500)]);
    let p = class(&[(&base, 24), (&long, 2)]);
    let c = curve(&p);
    assert_eq!(c.reach(0), 26);
    assert_eq!(c.reach(12), 2);
    assert_eq!(c.reach(TAIL_SLOT + 9), c.reach(TAIL_SLOT));
    assert_eq!(c.booking(12), 0);
    assert_eq!(c.present(24_000), margined(1500));
    assert_eq!(c.remaining_max(24_000), margined(1500));
    assert_eq!(c.present(4_000), margined(1000));
    let heavy = series(&[(10, 1000), (10, 3000), (10, 3500)]);
    let p = class(&[(&base, 24), (&heavy, 2)]);
    assert_eq!(curve(&p).present(24_000), 4 * GIB);
    assert_eq!(curve(&p).remaining_max(24_000), 4 * GIB);
    assert_eq!(curve(&p).remaining_max(0), margined(3000));
}

/// Asserts that two heavy runs past 128 s among 26 charge flat only the jobs that outlive the
/// short runs: 24 runs end at 20 s and two last 140 s holding 8000 MiB after 128 s (above the
/// flat booking with the margin), so a job at age 0 and at 4 s is charged the 3728 MiB that the
/// 24 short runs held, a job at 20 s (which only the two long runs reached) and at 100 s is
/// charged the flat 4 GiB, and the tail slot's present figure is flat. Catches a sparse tail
/// dropped once a job reaches it, and two heavy runs in 26 charging every job of the class flat
/// from its start.
#[test]
fn a_few_heavy_runs_past_128_s_charge_flat_once_the_short_runs_are_outlived() {
    let short = series(&[(10, 1000), (10, 3000)]);
    let long = series(&[(130, 1000), (10, 8000)]);
    let p = class(&[(&short, 24), (&long, 2)]);
    let c = curve(&p);
    assert_eq!(c.remaining_max(0), margined(3000));
    assert_eq!(c.remaining_max(4_000), margined(3000));
    assert_eq!(c.remaining_max(20_000), 4 * GIB);
    assert_eq!(c.remaining_max(100_000), 4 * GIB);
    assert_eq!(c.present(200_000), 4 * GIB);
}

/// Asserts present() at each reach: 4 s into a class of 24 runs it is the booking (1328 MiB);
/// with three runs that last to 30 s the slot only they reached reads their own value; and a job
/// that outlived every kept run is at the flat booking. Catches a present figure that reads the
/// booking where fewer than four runs reached, and one that is 0 once outlived.
#[test]
fn present_is_the_booking_the_runs_own_value_or_flat() {
    let base = series(&[(10, 1000), (10, 3000)]);
    let long = series(&[(10, 1000), (10, 3000), (10, 2000)]);
    let p = class(&[(&base, 24), (&long, 3)]);
    let c = curve(&p);
    assert_eq!(c.present(4_000), margined(1000));
    assert_eq!(c.present(24_000), margined(2000));
    assert_eq!(c.present(40_000), 4 * GIB);
}

/// Asserts a late peak of more than one run in ten: 20 runs hold 1000 MiB for 20 s and four hold
/// 1000 then 3000 MiB for 40 s. The four long runs are a sixth of the class, so a new job is
/// charged the 3728 MiB they reached later; for this class the charge does not rise with age while
/// some kept run reached it, and a job past 40 s, outliving every kept run, is charged flat. Catches a remaining
/// maximum that reads only its own slot's values (a job at 0 would be charged 1328 MiB), and one
/// that falls to 0 or to a smaller value after the last kept run.
#[test]
fn a_late_peak_of_more_than_one_run_in_ten_is_charged_from_the_start() {
    let short = series(&[(20, 1000)]);
    let long = series(&[(20, 1000), (20, 3000)]);
    let p = class(&[(&short, 20), (&long, 4)]);
    let c = curve(&p);
    assert_eq!(c.age0(), margined(3000));
    let ages: Vec<u64> = (0..20).map(|i| i * 2000).collect();
    for pair in ages.windows(2) {
        assert!(c.remaining_max(pair[1]) <= c.remaining_max(pair[0]));
    }
    assert_eq!(c.remaining_max(38_000), margined(3000));
    assert_eq!(c.remaining_max(40_000), 4 * GIB);
}

/// Asserts what a run misses against a class whose runs hold 1000 MiB for 10 s then 3000 MiB
/// until 20 s (charged 3728 MiB at the start): the same run does not; one that holds 3800 MiB in
/// its 12th second does, since that is above what the curve charged from any age before it; one
/// that holds less early and 2000 MiB after the peak slot of a class that peaks early does; and a
/// series with no point does not. Catches a miss test against the booking of a slot instead of
/// the remaining maximum, and a run with no point counted.
#[test]
fn a_run_misses_when_it_holds_more_than_the_remaining_maximum_charged() {
    let base = series(&[(10, 1000), (10, 3000)]);
    let c = curve(&class(&[(&base, 24)]));
    assert!(!c.misses(pts(&base)));
    assert!(c.misses(pts(&series(&[(10, 1000), (2, 3800), (8, 3000)]))));
    assert!(!c.misses(pts(&[])));
    let early = series(&[(10, 3000), (10, 1000)]);
    let c = curve(&class(&[(&early, 24)]));
    assert!(!c.misses(pts(&early)));
    assert!(c.misses(pts(&series(&[(10, 1000), (10, 2000)]))));
}

/// Asserts the outlived rule: a run of 24 s against a class that ended at 20 s misses only if its
/// memory then rose above the charge it had just before: 3000 MiB after the 3000 MiB it held
/// does not (charge 3728 MiB), 3800 MiB does. Catches an outlived slot charged flat, which would
/// never miss, and one charged 0, which would always.
#[test]
fn a_run_that_outlives_the_class_misses_only_if_it_then_rose_above_its_charge() {
    let base = series(&[(10, 1000), (10, 3000)]);
    let c = curve(&class(&[(&base, 24)]));
    assert!(!c.misses(pts(&series(&[(10, 1000), (10, 3000), (4, 3000)]))));
    assert!(c.misses(pts(&series(&[(10, 1000), (10, 3000), (4, 3800)]))));
}

/// Asserts the tail: against a class whose runs hold 2000 MiB then 8000 MiB after 130 s (flat 16
/// GiB), a run holding 9000 MiB after 128 s does not miss and one holding 10000 MiB does (the
/// tail is charged 9728 MiB); against a class that ended at 20 s a run that reaches 128 s and
/// rose to 3800 MiB there misses, and one that stays at 3000 MiB does not. Catches a tail left
/// out of the walk, and a tail slot no run reached charged flat.
#[test]
fn a_run_past_128_s_is_walked_to_the_tail_slot() {
    let tailed = series(&[(130, 2000), (10, 8000)]);
    let p = class(&[(&tailed, 24)]);
    let c = MemoryCurve::of((&p, &TailSpans::default()), 16 * GIB, E).unwrap();
    assert!(!c.misses(pts(&series(&[(130, 2000), (10, 9000)]))));
    assert!(c.misses(pts(&series(&[(130, 2000), (10, 10_000)]))));
    let base = series(&[(10, 1000), (10, 3000)]);
    let c = curve(&class(&[(&base, 24)]));
    assert!(!c.misses(pts(&series(&[(10, 1000), (118, 3000), (12, 3000)]))));
    assert!(c.misses(pts(&series(&[(10, 1000), (118, 3000), (12, 3800)]))));
}

/// Asserts the slot reads of a profile: the largest value of the kept runs at a start slot and
/// in the tail, `None` where none reached, and each run's peak oldest first. Catches a weighted
/// or averaged maximum and peaks in the wrong order.
#[test]
fn the_profile_reads_its_largest_slot_tail_and_run_peaks() {
    let a = series(&[(10, 100), (10, 300)]);
    let b = series(&[(130, 50), (10, 700)]);
    let p = class(&[(&a, 1), (&b, 1)]);
    assert_eq!(p.slot_max(0), Some(100));
    assert_eq!(p.slot_max(5), Some(300));
    assert_eq!(p.slot_max(20), Some(50));
    assert_eq!(p.slot_max(TAIL_SLOT), None);
    assert_eq!(p.tail_max(), Some(700));
    assert_eq!(p.peaks(), vec![300, 700]);
    assert_eq!(class(&[(&a, 2)]).tail_max(), None);
    assert_eq!(Profile::new(MEMORY_UNIT).peaks(), Vec::<u32>::new());
}

/// A series window with `usable` usable runs of 16.
fn window(usable: usize) -> SeriesWindow {
    let mut w = SeriesWindow::default();
    for i in 0..16 {
        w.push(i < usable);
    }
    w
}

/// A held-out window with `misses` misses and `over` over-peaks, the rest clean, 16 runs.
fn held(misses: usize, over: usize) -> HeldOutWindow {
    let mut w = HeldOutWindow::default();
    for i in 0..16 {
        w.push(i >= misses, i >= over);
    }
    w
}

/// Asserts the held-out window keeps the last 16 runs and counts: 20 pushes keep 16, the oldest
/// misses fall out, and the counts are of the runs that did not hold and of those over their
/// peak. Catches a window that grows without bound and counts that are swapped.
#[test]
fn the_held_out_window_keeps_the_last_sixteen_runs() {
    let mut w = HeldOutWindow::default();
    w.push(false, true);
    w.push(true, false);
    assert_eq!((w.runs(), w.misses(), w.over_peaks()), (2, 1, 1));
    for _ in 0..15 {
        w.push(true, true);
    }
    assert_eq!((w.runs(), w.misses(), w.over_peaks()), (16, 0, 1));
    w.push(true, true);
    assert_eq!((w.runs(), w.misses(), w.over_peaks()), (16, 0, 0));
}

/// Asserts the spread at its boundary: with a median of 100, a 95th percentile of 200 is
/// within 2.0 times it and 201 is not; no peak is not within; one peak is. Twenty peaks with one outlier are
/// within (the 95th percentile is the 19th). Catches a strict comparison and a percentile taken
/// at the wrong rank.
#[test]
fn the_spread_is_within_twice_the_median_and_no_more() {
    let mut peaks = vec![100u32; 9];
    peaks.push(200);
    assert!(spread_within(&peaks));
    peaks[9] = 201;
    assert!(!spread_within(&peaks));
    assert!(spread_within(&[7]));
    assert!(!spread_within(&[]));
    let mut twenty = vec![100u32; 19];
    twenty.push(9000);
    assert!(spread_within(&twenty));
}

/// Asserts the checks of a class that passes all six and what each failing one does: 24 identical
/// runs with 12 whole series, no held-out miss and no over-peak pass; one held-out miss, one
/// over-peak, 11 whole series, a wide spread, an unshaped profile and too little history each
/// fail exactly their check and `pass`. Catches a check that is not wired and a boundary off by
/// one.
#[test]
fn each_memory_check_fails_alone_at_its_boundary() {
    let runs = series(&[(10, 1000), (10, 3000)]);
    let p = class(&[(&runs, 24)]);
    let ok = MemoryChecks::of(&p, &window(12), &held(0, 0));
    assert!(ok.pass());
    assert!(ok.scored && ok.shaped && ok.held_out && ok.exact_peak);
    assert!(ok.series_whole && ok.spread);

    let miss = MemoryChecks::of(&p, &window(12), &held(1, 0));
    assert!(!miss.held_out && miss.exact_peak && !miss.pass());
    let over = MemoryChecks::of(&p, &window(12), &held(0, 1));
    assert!(over.held_out && !over.exact_peak && !over.pass());
    let thin = MemoryChecks::of(&p, &window(11), &held(0, 0));
    assert!(!thin.series_whole && thin.held_out && !thin.pass());

    let wide = class(&[(&runs, 12), (&series(&[(20, 9000)]), 12)]);
    let spread = MemoryChecks::of(&wide, &window(12), &held(0, 0));
    assert!(!spread.spread && !spread.pass());

    let flat = class(&[(&series(&[(20, 1000)]), 24)]);
    let unshaped = MemoryChecks::of(&flat, &window(12), &held(0, 0));
    assert!(unshaped.scored && !unshaped.shaped && !unshaped.pass());
}

/// Asserts the first check at its boundary: 15 scored runs (23 runs, the first eight are not
/// scored) are not scored and fail `pass`, 16 (24 runs) are. Catches a class with too little
/// history passing.
#[test]
fn fifteen_scored_runs_are_too_little_history_and_sixteen_are_enough() {
    let runs = series(&[(10, 1000), (10, 3000)]);
    let few = MemoryChecks::of(&class(&[(&runs, 23)]), &window(12), &held(0, 0));
    assert!(!few.scored && !few.pass());
    let enough = MemoryChecks::of(&class(&[(&runs, 24)]), &window(12), &held(0, 0));
    assert!(enough.scored && enough.pass());
}

/// Asserts the remaining maxima read alone ([`RemainingMax::from_first_run`]) are the curve's:
/// for the runs of the sparse end above, from one run to many, at every age from 0 to 40 s (past
/// every run), and for runs that miss and runs that do not; and that a profile with no kept run
/// has none, as it has no curve. Catches remaining maxima read alone that differ from the curve a
/// class's held-out checks were scored against.
#[test]
fn the_remaining_maxima_read_alone_are_the_curves() {
    let base = series(&[(10, 1000), (10, 3000)]);
    let long = series(&[(10, 1000), (10, 3000), (10, 1500)]);
    let (low, high) = (series(&[(20, 900)]), series(&[(25, 3600)]));
    for runs in [1, 3, 24] {
        let p = class(&[(&base, runs), (&long, 2)]);
        let spans = TailSpans::default();
        let curve = MemoryCurve::from_first_run((&p, &spans), 4 * GIB, E).unwrap();
        let alone = RemainingMax::from_first_run(&p, 4 * GIB, E).unwrap();
        assert_eq!(alone.age0(), curve.age0());
        for age_ms in (0..=40_000).step_by(1_000) {
            assert_eq!(alone.remaining_max(age_ms), curve.remaining_max(age_ms));
        }
        for run in [&low, &high, &base, &long] {
            assert_eq!(alone.misses(pts(run)), curve.misses(pts(run)));
        }
        assert!(alone.misses(pts(&high)));
        assert!(!alone.misses(pts(&low)));
    }
    let none = Profile::new(MEMORY_UNIT);
    assert_eq!(RemainingMax::from_first_run(&none, 4 * GIB, E), None);
}
