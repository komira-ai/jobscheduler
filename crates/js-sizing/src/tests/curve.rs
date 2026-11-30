//! The booked curve of a class: the slot an age falls in, the four checks, what
//! each slot books and what a running job is still charged ahead of it.

use super::*;

/// When the runs of these tests end.
const E: u64 = 10 * HALF_LIFE_MS;

/// The clamp of most tests: wide, so only the test of the clamp sees it.
const WIDE: Clamp = Clamp {
    least_millis: 0,
    most_millis: 100_000,
};

/// A series of one-second points whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// Feeds `points` as `n` clean runs ending at `E`.
fn learn(p: &mut Profile, points: &[u32], n: usize) {
    for _ in 0..n {
        p.check_and_learn(pts(points), E, true);
    }
}

/// A profile of the CPU unit that learned `n` clean runs of `points`.
fn class(points: &[u32], n: usize) -> Profile {
    let mut p = Profile::new(CPU_UNIT);
    learn(&mut p, points, n);
    p
}

/// A window of 16 runs of which `usable` were usable.
fn series(usable: usize) -> SeriesWindow {
    let mut w = SeriesWindow::default();
    for i in 0..CHECK_RUNS {
        w.push(i < usable);
    }
    w
}

/// A class of 8 runs that each used 0 for 2 s then 180 for 2 s, then `fits` scored runs
/// whose error is 800 per mille of flat's and `spikes` scored runs that overran its
/// predicted peak of 180. The scored runs are not learned: their mean is not above the
/// level.
fn scored(fits: usize, spikes: usize) -> Profile {
    let mut p = class(&[0, 0, 180, 180], 8);
    for _ in 0..fits {
        p.check_and_learn(pts(&[40, 40, 140, 140]), E, false);
    }
    let spike = [0, 0, 226, 226, 0, 0, 0, 0, 0, 0, 0, 0];
    for _ in 0..spikes {
        p.check_and_learn(pts(&spike), E, false);
    }
    p
}

/// A job's slot is its age over 2 s, until 128 s: 1999 ms is still slot 0, 2000 ms slot 1,
/// 127 999 ms slot 63, and 128 000 ms and later the tail slot.
#[test]
fn an_age_falls_in_its_two_second_slot() {
    assert_eq!(age_slot(0), 0);
    assert_eq!(age_slot(1999), 0);
    assert_eq!(age_slot(2000), 1);
    assert_eq!(age_slot(127_999), 63);
    assert_eq!(age_slot(128_000), TAIL_SLOT);
    assert_eq!(age_slot(u64::MAX), TAIL_SLOT);
    assert_eq!((TAIL_SLOT, CURVE_SLOTS), (64, 65));
}

/// The series window keeps the last 16 runs: the 17th push drops the first, and `usable`
/// counts the usable ones left.
#[test]
fn the_series_window_keeps_the_last_16_runs() {
    let mut w = SeriesWindow::default();
    assert_eq!((w.runs(), w.usable()), (0, 0));
    w.push(true);
    for _ in 1..CHECK_RUNS {
        w.push(false);
    }
    assert_eq!((w.runs(), w.usable()), (CHECK_RUNS, 1));
    w.push(false);
    assert_eq!((w.runs(), w.usable()), (CHECK_RUNS, 0));
    w.push(true);
    assert_eq!((w.runs(), w.usable()), (CHECK_RUNS, 1));
}

/// A class that scored 16 runs, fits at 800 per mille, overran 3 times and has 12 usable
/// series passes all four checks.
#[test]
fn a_class_that_meets_every_bound_passes_the_checks() {
    let p = scored(13, 3);
    assert_eq!(p.overruns(), 3);
    let c = Checks::of(&p, &series(12));
    assert_eq!(
        c,
        Checks {
            scored: true,
            shaped: true,
            calibrated: true,
            usable: true,
        }
    );
    assert!(c.pass());
}

/// Check 1: 16 scored runs pass, 15 do not.
#[test]
fn check_one_needs_sixteen_scored_runs() {
    assert!(Checks::of(&scored(16, 0), &series(16)).scored);
    let c = Checks::of(&scored(15, 0), &series(16));
    assert!(!c.scored);
    assert!(!c.pass());
}

/// Check 2 is the profile's shape rule: a window whose error is exactly 800 per mille of
/// flat's passes, one whose first run is a little better passes, and one run a little
/// worse (802 per mille) fails.
#[test]
fn check_two_is_the_fit_at_800_per_mille() {
    let fit = |d: u32| {
        let mut c = class(&[0, 0, 180, 180], 8);
        for i in 0..CHECK_RUNS {
            let d = if i == 0 { d } else { 40 };
            c.check_and_learn(pts(&[d, d, 180 - d, 180 - d]), E, false);
        }
        c
    };
    assert_eq!(fit(40).window().fit_permille(), Some(800));
    assert!(Checks::of(&fit(40), &series(16)).shaped);
    assert!(Checks::of(&fit(39), &series(16)).shaped);
    let over = fit(41);
    assert_eq!(over.window().fit_permille(), Some(802));
    let c = Checks::of(&over, &series(16));
    assert!(!c.shaped);
    assert!(c.scored && c.calibrated && c.usable);
    assert!(!c.pass());
}

/// Check 3: 3 overruns among the 16 scored runs pass, 4 do not.
#[test]
fn check_three_allows_three_overruns() {
    assert!(Checks::of(&scored(13, 3), &series(16)).calibrated);
    let c = Checks::of(&scored(12, 4), &series(16));
    assert!(!c.calibrated);
    assert!(!c.pass());
}

/// Check 4: 12 usable series among the last 16 runs pass, 11 do not.
#[test]
fn check_four_needs_twelve_usable_series() {
    let p = scored(16, 0);
    assert!(Checks::of(&p, &series(12)).usable);
    let c = Checks::of(&p, &series(11));
    assert!(!c.usable);
    assert!(!c.pass());
    assert!(!Checks::of(&p, &SeriesWindow::default()).usable);
}

/// A class passes only when every check does: each one false alone fails it.
#[test]
fn a_class_passes_only_when_all_four_checks_hold() {
    let all = Checks {
        scored: true,
        shaped: true,
        calibrated: true,
        usable: true,
    };
    assert!(all.pass());
    assert!(
        !Checks {
            scored: false,
            ..all
        }
        .pass()
    );
    assert!(
        !Checks {
            shaped: false,
            ..all
        }
        .pass()
    );
    assert!(
        !Checks {
            calibrated: false,
            ..all
        }
        .pass()
    );
    assert!(
        !Checks {
            usable: false,
            ..all
        }
        .pass()
    );
}

/// A class of runs of 2 cores: `long` runs of 6 s and the rest of 8 of 4 s. Slots 0 and
/// 1 are reached by 8 runs, slot 2 by `long`.
fn two_cores(long: usize) -> Profile {
    let mut p = class(&[32; 4], 8 - long);
    learn(&mut p, &[32; 6], long);
    p
}

/// A slot that a single kept run reached books its mean (32 sixteenths, 2000 m), as one that 8
/// reached does: nothing falls back to flat for want of runs. A slot no run reached books flat,
/// as does the tail no run lasted into.
#[test]
fn a_slot_books_its_mean_from_one_run() {
    let one = Curve::of(&two_cores(1), 1500, WIDE, E);
    assert_eq!(
        (one.booking(0), one.booking(1), one.booking(2)),
        (2000, 2000, 2000)
    );
    assert_eq!((one.reach(0), one.reach(2), one.reach(3)), (8, 1, 0));
    assert_eq!(one.booking(3), 1500);
    assert_eq!(one.booking(TAIL_SLOT), 1500);
    assert_eq!(one.reach(TAIL_SLOT), 0);
}

/// A slot books the decayed mean of the runs that reached it, not their 90th percentile: eight
/// runs at one core and a ninth at ten book (8 x 16 + 160) / 9 = 32 sixteenths, 2000 m, where the
/// 90th percentile by load is the ninth's 10 000 m; the ninth overran, which changes nothing.
#[test]
fn a_slot_books_the_mean_of_its_runs_not_their_percentile() {
    let mut p = class(&[16, 16], 8);
    learn(&mut p, &[160, 160], 1);
    assert_eq!((p.runs(), p.overruns()), (9, 1));
    assert_eq!(p.slot_p90(0, E), Some(160));
    let c = Curve::of(&p, 1500, WIDE, E);
    assert_eq!(c.booking(0), 2000);
}

/// The tail books its mean past 128 s from the first run that lasted that long, flat while
/// none has; a run of exactly 128 s is not one of them.
#[test]
fn the_tail_books_its_mean_from_one_run() {
    let tail = |long: usize, exact: usize| {
        let mut p = class(&[32; 128], exact);
        learn(&mut p, &[32; 130], long);
        Curve::of(&p, 1500, WIDE, E)
    };
    let one = tail(1, 7);
    assert_eq!(one.booking(TAIL_SLOT), 2000);
    assert_eq!(one.reach(TAIL_SLOT), 1);
    assert_eq!(tail(0, 8).booking(TAIL_SLOT), 1500);
    assert_eq!(tail(0, 8).reach(TAIL_SLOT), 0);
    assert_eq!(one.booking(63), 2000);
    assert_eq!(one.reach(63), 8);
}

/// A run of `len` seconds at 0.5 cores but for a burst of 6 cores in the four seconds from
/// second `at`.
fn burst(at: usize, len: usize) -> Vec<u32> {
    let mut points = vec![8; len];
    points[at..at + 4].fill(96);
    points
}

/// A class's first clean run books a curve, not its flat number: the run's 0.5 cores in its
/// quiet slots, its 6 cores in the two slots of its burst (20 s to 24 s, slots 10 and 11), and
/// flat only past the run's last slot (29), which no run reached.
#[test]
fn a_class_with_one_clean_run_books_a_curve() {
    let c = Curve::of(&class(&burst(20, 60), 1), 1500, WIDE, E);
    let slots: Vec<u64> = [0, 9, 10, 11, 12, 29, 30, TAIL_SLOT]
        .map(|slot| c.booking(slot))
        .to_vec();
    assert_eq!(slots, [500, 500, 6000, 6000, 500, 500, 1500, 1500]);
    assert_eq!(c.peak(), 6000);
}

/// Adding a run changes the slots, each from the runs that reached it: a second run of 80 s
/// bursting 16 s later makes slots 10 and 18 the mean of a burst and a quiet second, (96 + 8) / 2
/// = 52 sixteenths, 3250 m, and books slot 35, which only it reached, at its 500 m where the one
/// run left it flat.
#[test]
fn adding_runs_changes_the_slots() {
    let mut p = class(&burst(20, 60), 1);
    let before = Curve::of(&p, 1500, WIDE, E);
    learn(&mut p, &burst(36, 80), 1);
    let after = Curve::of(&p, 1500, WIDE, E);
    let at = |c: &Curve| [10, 12, 18, 35].map(|slot| c.booking(slot));
    assert_eq!(at(&before), [6000, 500, 500, 1500]);
    assert_eq!(at(&after), [3250, 500, 3250, 500]);
    assert_eq!((after.reach(10), after.reach(35)), (2, 1));
}

/// A class whose scored runs overran their predicted peak (check 3 fails) keeps its curve as it
/// is: the burst of its runs (180 sixteenths, 11 250 m) at slot 1, its quiet 0 at slot 0, and flat
/// at slot 2, which none of its runs reached. Catches a check that still turns a class flat, and
/// a curve widened for its overruns.
#[test]
fn an_overrunning_class_keeps_its_curve() {
    let p = scored(11, 5);
    assert!(!Checks::of(&p, &series(16)).calibrated);
    let c = Curve::of(&p, 1500, WIDE, E);
    let slots = (c.booking(0), c.booking(1), c.booking(2));
    assert_eq!(slots, (0, 11_250, 1500));
    assert_eq!(Curve::of(&scored(13, 3), 1500, WIDE, E), c);
}

/// A slot past the tail slot reads the tail slot, for the booking and for the reach.
#[test]
fn a_slot_past_the_tail_reads_the_tail() {
    let mut p = class(&[32; 128], 4);
    learn(&mut p, &[32; 130], 4);
    let c = Curve::of(&p, 1500, WIDE, E);
    assert_eq!(c.booking(TAIL_SLOT + 1), c.booking(TAIL_SLOT));
    assert_eq!(c.booking(usize::MAX), 2000);
    assert_eq!(c.reach(TAIL_SLOT + 1), 4);
    assert_eq!(c.reach(usize::MAX), 4);
}

/// Every slot is held to the clamp: a mean above the most books the most, one
/// below the least books the least, equal to either bound books it, and the flat number
/// is held to the clamp as well.
#[test]
fn every_slot_is_held_to_the_clamp() {
    let p = two_cores(4);
    let clamp = |least_millis, most_millis| Clamp {
        least_millis,
        most_millis,
    };
    let c = Curve::of(&p, 5000, clamp(250, 1800), E);
    assert_eq!((c.booking(0), c.booking(2)), (1800, 1800));
    assert_eq!((c.booking(3), c.booking(TAIL_SLOT)), (1800, 1800));
    let c = Curve::of(&p, 100, clamp(2500, 9000), E);
    assert_eq!((c.booking(0), c.booking(3)), (2500, 2500));
    assert_eq!(Curve::of(&p, 100, clamp(2000, 2000), E).booking(0), 2000);
    assert_eq!(Curve::of(&p, 100, clamp(250, 2000), E).booking(0), 2000);
    assert_eq!(Curve::of(&p, 100, clamp(250, 1999), E).booking(0), 1999);
    assert_eq!(Curve::of(&p, 100, clamp(2001, 9000), E).booking(0), 2001);
    assert_eq!(Curve::of(&p, 100, clamp(2000, 9000), E).booking(0), 2000);
}

/// Sixteenths become millicores rounded up: 1 is 62.5 and books 63, 2 is exactly 125,
/// 3 is 187.5 and books 188, 16 is exactly 1000, 17 is 1062.5 and books 1063.
#[test]
fn sixteenths_round_up_to_millicores() {
    for (v, m) in [(1, 63), (2, 125), (3, 188), (16, 1000), (17, 1063)] {
        let c = Curve::of(&class(&[v; 4], 4), 0, WIDE, E);
        assert_eq!(c.booking(0), m, "{v} sixteenths");
    }
}

/// The peak is the largest booking of any slot: a start slot's when it is the largest, the
/// tail's when that is, and the flat number's when the runs did not reach most slots.
#[test]
fn the_peak_is_the_largest_booking() {
    let p = class(&[16, 16, 48, 48], 8);
    assert_eq!(Curve::of(&p, 100, WIDE, E).peak(), 3000);
    let quiet = class(&[16; 4], 4);
    assert_eq!(Curve::of(&quiet, 4000, WIDE, E).peak(), 4000);
    let mut burst = vec![16; 128];
    burst.extend([160; 2]);
    let c = Curve::of(&class(&burst, 4), 100, WIDE, E);
    assert_eq!(c.booking(0), 1000);
    assert_eq!(c.booking(TAIL_SLOT), 10_000);
    assert_eq!(c.peak(), 10_000);
}

/// A running job is charged by survival: with 4 of 8 runs ending by 40 s and the rest by
/// 80 s, a job at age 0 is charged all of its booking while all 8 reach, half from 40 s
/// to 80 s and nothing where no run reached. A class whose runs all end by 40 s charges 0
/// past 40 s.
#[test]
fn a_running_job_is_charged_by_survival() {
    let mut p = class(&[32; 40], 4);
    learn(&mut p, &[32; 80], 4);
    let c = Curve::of(&p, 1500, WIDE, E);
    assert_eq!(c.charge(0, 0, 777), 2000);
    assert_eq!(c.charge(0, 19, 777), 2000);
    assert_eq!(c.charge(0, 20, 777), 1000);
    assert_eq!(c.charge(0, 39, 777), 1000);
    assert_eq!(c.charge(0, 40, 777), 0);
    assert_eq!(c.charge(0, 45, 777), 0);
    let all = Curve::of(&class(&[32; 40], 8), 1500, WIDE, E);
    assert_eq!(all.charge(0, 19, 777), 2000);
    assert_eq!(all.charge(0, 20, 777), 0);
    assert_eq!(all.charge(0, TAIL_SLOT, 777), 0);
}

/// A charge is rounded up: a slot of 63 m that 5 of the 8 runs at the job's age reach is
/// charged 39.375, which rounds up to 40.
#[test]
fn the_charge_rounds_up() {
    let mut p = class(&[1; 4], 3);
    learn(&mut p, &[1; 6], 5);
    let c = Curve::of(&p, 1500, WIDE, E);
    assert_eq!(c.booking(2), 63);
    assert_eq!(c.charge(0, 2, 777), 40);
    assert_eq!(c.charge(0, 1, 777), 63);
}

/// A job whose own slot no kept run reached has outlived the record and is charged its flat
/// number at every slot ahead, the tail slot included. One whose own slot 3 kept runs reached
/// is weighted by survival from them, as with 4: its own slot charges 2000, the slots no run
/// reached 0; and a job one slot younger sees the runs of its own slot.
#[test]
fn a_job_past_the_recorded_runs_is_charged_flat() {
    let gone = Curve::of(&two_cores(3), 1500, WIDE, E);
    for k in [0, 1, 5, TAIL_SLOT, TAIL_SLOT + 7] {
        assert_eq!(gone.charge(6000, k, 777), 777, "k {k}");
    }
    let three = Curve::of(&two_cores(3), 1500, WIDE, E);
    assert_eq!(three.reach(2), 3);
    assert_eq!(three.charge(4000, 0, 777), 2000);
    assert_eq!(three.charge(4000, 1, 777), 0);
    assert_eq!(three.charge(4000, TAIL_SLOT, 777), 0);
    let four = Curve::of(&two_cores(4), 1500, WIDE, E);
    assert_eq!(four.charge(4000, 0, 777), 2000);
    assert_eq!(four.charge(4000, 1, 777), 0);
    assert_eq!(four.charge(4000, TAIL_SLOT, 777), 0);
    assert_eq!(four.charge(3999, 0, 777), 2000);
    assert_eq!(four.charge(3999, 1, 777), 1000);
    assert_eq!(four.charge(8000, 0, 777), 777);
}

/// A job past 128 s is charged the class's tail booking at every slot, unweighted; with
/// fewer than 4 runs past 128 s that booking is the clamped flat number.
#[test]
fn a_job_past_128_seconds_is_charged_the_tail() {
    let mut p = class(&[32; 128], 4);
    learn(&mut p, &[32; 130], 4);
    let c = Curve::of(&p, 1500, WIDE, E);
    for age in [128_000, 500_000] {
        for k in [0, 1, 40, TAIL_SLOT, TAIL_SLOT + 3] {
            assert_eq!(c.charge(age, k, 777), 2000, "age {age} k {k}");
        }
    }
    let thin = Curve::of(&class(&[32; 130], 1), 1500, WIDE, E);
    assert_eq!(thin.charge(200_000, 0, 777), 2000);
    let short = Curve::of(&class(&[32; 100], 1), 1500, WIDE, E);
    assert_eq!(
        short.charge(200_000, 0, 777),
        1500,
        "no run lasted past 128 s"
    );
}

/// The slot ahead is the tail from slot 64 on, weighted by the share of the runs at the
/// job's slot that lasted past 128 s: from slot 1, 62 slots ahead is still a start slot
/// and 63 is the tail; `k` of the tail slot and beyond is the tail, the largest `k` included
/// (no overflow of the job's slot plus `k`).
#[test]
fn a_slot_ahead_past_the_start_slots_is_the_tail() {
    let mut p = class(&[32; 128], 4);
    learn(&mut p, &[32; 130], 4);
    let c = Curve::of(&p, 1500, WIDE, E);
    assert_eq!(c.charge(0, 63, 777), 2000);
    assert_eq!(c.charge(2000, 62, 777), 2000);
    assert_eq!(c.charge(2000, 63, 777), 1000);
    assert_eq!(c.charge(126_000, 0, 777), 2000);
    assert_eq!(c.charge(126_000, 1, 777), 1000);
    assert_eq!(c.charge(0, TAIL_SLOT, 777), 1000);
    assert_eq!(c.charge(0, TAIL_SLOT + 5, 777), 1000);
    assert_eq!(c.charge(2000, usize::MAX, 777), 1000, "no overflow");
}

/// A class of 4 runs of 40 s, 4 of 80 s and `long` of 130 s, all clean: 12 runs with `long` at
/// 4, whose slots 0 to 19 all reached, slots 20 to 39 8 of them, slots 40 to 63 and the tail
/// the `long`.
fn lasting(long: usize) -> Profile {
    let mut p = class(&[32; 40], 4);
    learn(&mut p, &[32; 80], 4);
    learn(&mut p, &[32; 130], long);
    p
}

/// Asserts that the level curve of a class books the flat number it is given, 1000, at every
/// one of the 65 slots (and for a slot past the tail), whatever the runs used (the runs here
/// used 2000 m), and reaches what the profile's runs reached: 12 at slots 0 to 19, 8 at 20 to
/// 39, 4 at 40 to 63 and 4 in the tail, each the profile's own count of runs that lasted to it.
/// Catches a level that books the profile's percentiles, one whose reach is not the profile's
/// (so a charge weights by the wrong share), and a tail slot that books nothing.
#[test]
fn a_level_books_its_flat_number_at_every_slot_and_reaches_what_the_runs_reached() {
    let p = lasting(4);
    let c = Curve::level(&p, 1000);
    for s in 0..CURVE_SLOTS {
        assert_eq!(c.booking(s), 1000, "slot {s}");
    }
    assert_eq!(c.booking(usize::MAX), 1000);
    assert_eq!(c.peak(), 1000);
    for s in 0..TAIL_SLOT {
        assert_eq!(c.reach(s), p.slot_runs(s), "slot {s}");
    }
    assert_eq!(c.reach(TAIL_SLOT), p.tail_runs());
    let reach = |s| c.reach(s);
    assert_eq!((reach(0), reach(19), reach(20), reach(39)), (12, 12, 8, 8));
    assert_eq!((reach(40), reach(63), reach(TAIL_SLOT)), (4, 4, 4));
    assert_eq!(reach(TAIL_SLOT + 9), 4);
}

/// Asserts that a running job of a level is charged its flat number weighted by the share of the
/// runs at its slot that lasted to the slot ahead, rounded up. With flat 1000 over the 12 runs
/// of `lasting(4)`: a job at age 0 is charged 1000 while all 12 reach (k 0 to 19), 1000 x 8 / 12
/// = 666.67 so 667 where 8 reach (k 20, 39), 1000 x 4 / 12 = 333.33 so 334 where 4 reach (k 40,
/// 63) and in the tail (k 64 and past it); a job at 40 s (slot 20, 8 reach) is charged 1000
/// at k 0 and 1000 x 4 / 8 = 500 from k 20 on, the tail included.
/// Catches a level charged flat at every slot ahead (the old rule), a share that rounds down,
/// and a weight taken against the runs of slot 0 instead of the job's own slot.
#[test]
fn a_running_job_of_a_level_is_charged_its_flat_number_by_the_share_that_lasted() {
    let c = Curve::level(&lasting(4), 1000);
    let at_start = |k| c.charge(0, k, 555);
    assert_eq!((at_start(0), at_start(19)), (1000, 1000));
    assert_eq!((at_start(20), at_start(39)), (667, 667));
    assert_eq!((at_start(40), at_start(63)), (334, 334));
    assert_eq!((at_start(TAIL_SLOT), at_start(TAIL_SLOT + 5)), (334, 334));
    let at_40s = |k| c.charge(40_000, k, 555);
    assert_eq!((at_40s(0), at_40s(19)), (1000, 1000));
    assert_eq!((at_40s(20), at_40s(43)), (500, 500));
    assert_eq!(at_40s(TAIL_SLOT), 500);
}

/// Asserts that a job of a level whose own slot no run reached is charged the flat number the
/// caller gives (555, not the level's 1000) at every slot ahead, the tail slot included; that one
/// whose own slot 3 runs reached is weighted by them as by more (all 3 lasted past 128 s, so 1000
/// throughout); and that the job one slot younger (slot 39, reached by 7 of the 11 runs) is
/// weighted: 1000 at k 0 and 1000 x 3 / 7 = 428.57 so 429 at k 1, where 3 runs reach slot 40. A
/// class with no runs reaches no slot, so its jobs are charged the caller's flat number.
/// Catches a level that needs more runs than reached a slot to weight by them, and one that
/// charges the level's own number where the runs have run out.
#[test]
fn a_job_of_a_level_past_the_recorded_runs_is_charged_the_flat_it_is_given() {
    let gone = Curve::level(&lasting(0), 1000);
    let c = Curve::level(&lasting(3), 1000);
    for k in [0, 1, 24, TAIL_SLOT, TAIL_SLOT + 3] {
        assert_eq!(gone.charge(80_000, k, 555), 555, "k {k}");
        assert_eq!(c.charge(80_000, k, 555), 1000, "k {k}");
    }
    assert_eq!(c.charge(78_000, 0, 555), 1000);
    assert_eq!(c.charge(78_000, 1, 555), 429);
    let empty = Curve::level(&Profile::new(CPU_UNIT), 1000);
    assert_eq!((empty.reach(0), empty.reach(TAIL_SLOT)), (0, 0));
    assert_eq!(empty.booking(0), 1000);
    for k in [0, 7, TAIL_SLOT] {
        assert_eq!(empty.charge(0, k, 555), 555, "k {k}");
    }
}

/// Asserts that a job past 128 s of a level is charged the level's flat number at every slot,
/// unweighted (1000 whatever the share of runs that lasted, and whatever the flat the caller
/// gives, 555): the tail slot books the flat number.
/// Catches a tail charge that is weighted or falls back to the caller's flat number.
#[test]
fn a_job_of_a_level_in_the_tail_is_charged_the_flat_number() {
    let c = Curve::level(&lasting(4), 1000);
    for age in [128_000, 500_000] {
        for k in [0, 1, 40, TAIL_SLOT, TAIL_SLOT + 3] {
            assert_eq!(c.charge(age, k, 555), 1000, "age {age} k {k}");
        }
    }
}
