//! The booked curve of a class: the slot an age falls in, the four checks, the margin, what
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

/// A slot that a single kept run reached books its mean (32 sixteenths, 2000 m),
/// as one that 8 reached does. With 8 runs the margin is one slot: slot 3, which no run
/// reached, books slot 2's; slot 4, whose neighbours no run reached either, books flat, as
/// does the tail no run lasted into.
#[test]
fn a_slot_books_its_mean_from_one_run() {
    let one = Curve::of(&two_cores(1), 1500, WIDE, E);
    assert_eq!(
        (one.booking(0), one.booking(1), one.booking(2)),
        (2000, 2000, 2000)
    );
    assert_eq!((one.reach(0), one.reach(2), one.reach(3)), (8, 1, 0));
    assert_eq!(one.margin(), 1);
    assert_eq!((one.booking(3), one.booking(4)), (2000, 1500));
    assert_eq!(one.booking(TAIL_SLOT), 1500);
    assert_eq!(one.reach(TAIL_SLOT), 0);
}

/// A slot books the decayed mean of the runs that reached it, not their 90th percentile: eight
/// runs at one core and a ninth at ten book (8 x 16 + 160) / 9 = 32 sixteenths, 2000 m, where the
/// 90th percentile by load is the ninth's 10 000 m. Nine runs leave no margin, and the ninth's
/// one overrun widens nothing.
#[test]
fn a_slot_books_the_mean_of_its_runs_not_their_percentile() {
    let mut p = class(&[16, 16], 8);
    learn(&mut p, &[160, 160], 1);
    assert_eq!((p.runs(), p.overruns(), margin_slots(&p)), (9, 1, 0));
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

/// A run of 0.5 cores, a burst of 6 cores at 20 s to 24 s (slots 10 and 11), and 0.5 cores
/// again to 60 s; `shift` seconds later in each run of `shifted`.
fn burst_at(shift: usize) -> Vec<u32> {
    let mut points = vec![8; 60];
    points[20 + shift..24 + shift].fill(96);
    points
}

/// A class's first clean run books a curve, not its flat number: its quiet slots book the
/// run's 0.5 cores and its burst 6 cores, widened by 8 slots on either side (16 s), so slots
/// 2 to 19 book the burst and slot 1 and slot 20 on do not; past the run's last slot (29) the
/// margin carries its quiet level to slot 37, and slot 38 books flat.
#[test]
fn a_class_with_one_clean_run_books_a_curve() {
    let c = Curve::of(&class(&burst_at(0), 1), 1500, WIDE, E);
    assert_eq!(c.margin(), WIDEN_RUNS);
    assert_eq!((c.booking(0), c.booking(1)), (500, 500));
    for slot in 2..=19 {
        assert_eq!(c.booking(slot), 6000, "slot {slot}");
    }
    assert_eq!((c.booking(20), c.booking(29)), (500, 500));
    assert_eq!(c.booking(37), 500);
    assert_eq!(
        c.booking(38),
        1500,
        "no run reached slot 38 or the 8 before it"
    );
    assert_eq!(c.peak(), 6000);
}

/// A second run whose burst lands 16 s later than the first's (slots 18 and 19) is still
/// covered by the curve of the first run alone; one 18 s later (slots 19 and 20) is covered
/// in slot 19 and not in slot 20, past the margin. Unwidened, the curve of one run would have
/// covered neither.
#[test]
fn a_shifted_burst_is_covered_by_the_one_run_curve() {
    let c = Curve::of(&class(&burst_at(0), 1), 1500, WIDE, E);
    let covered = |second: &[u32]| {
        second
            .chunks(2)
            .enumerate()
            .all(|(slot, two)| two.iter().all(|&v| millis(v) <= c.booking(slot)))
    };
    assert!(covered(&burst_at(16)));
    assert!(!covered(&burst_at(18)));
    assert_eq!((c.booking(19), c.booking(20)), (6000, 500));
}

/// Sixteenths of a core as millicores.
fn millis(sixteenths: u32) -> u64 {
    u64::from(sixteenths) * 1000 / 16
}

/// The margin narrows as runs are kept: 8 slots with one run, 4 with two, 2 with three and
/// four, 1 with five to eight, and none from nine; a profile with none reads as one. The burst
/// of one run widened by it books 6 cores over 18 slots with one run, 10 with two, 6 with three
/// and with four, 4 with five to eight, and its own 2 from nine.
#[test]
fn the_margin_narrows_as_runs_are_added() {
    assert_eq!(margin_slots(&Profile::new(CPU_UNIT)), WIDEN_RUNS);
    let mut p = Profile::new(CPU_UNIT);
    let mut seen = Vec::new();
    for _ in 0..10 {
        learn(&mut p, &burst_at(0), 1);
        let c = Curve::of(&p, 1500, WIDE, E);
        let wide = (0..START_SLOTS).filter(|&s| c.booking(s) == 6000).count();
        seen.push((margin_slots(&p), c.margin(), wide));
    }
    let want: Vec<(usize, usize, usize)> = [8, 4, 2, 2, 1, 1, 1, 1, 0, 0]
        .into_iter()
        .map(|m| (m, m, 2 + 2 * m))
        .collect();
    assert_eq!(seen, want);
}

/// A class whose scored runs keep overrunning their predicted peak widens its margin by a slot
/// for each overrun past 3, and keeps its curve: 3 overruns leave the margin of its 8 kept runs
/// (1 slot), 4 make it 2 and 5 make it 3, while check 3 fails. Its curve still books the burst
/// of its runs (180 sixteenths, 11 250 m, at slot 1) and carries it 3 slots on, to slot 4,
/// where with 3 overruns it carried it to slot 2; past that it books flat.
#[test]
fn an_overrunning_class_widens_its_margin_and_keeps_its_curve() {
    let margins: Vec<usize> = [(13, 3), (12, 4), (11, 5)]
        .into_iter()
        .map(|(fits, spikes)| margin_slots(&scored(fits, spikes)))
        .collect();
    assert_eq!(margins, [1, 2, 3]);
    let p = scored(11, 5);
    assert!(!Checks::of(&p, &series(16)).calibrated);
    let c = Curve::of(&p, 1500, WIDE, E);
    assert_eq!(c.margin(), 3);
    let wide = (c.booking(1), c.booking(4), c.booking(5));
    assert_eq!(wide, (11_250, 11_250, 1500));
    let calm = Curve::of(&scored(13, 3), 1500, WIDE, E);
    let narrow = (calm.booking(1), calm.booking(2), calm.booking(3));
    assert_eq!(narrow, (11_250, 11_250, 1500));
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
/// number at every slot ahead, the tail slot included. One whose own slot 1 to 3 kept runs
/// reached is charged each slot's booking unweighted: slot 2 and slot 3 (within the margin, a
/// slot) book 2000, slot 4 the flat 1500, the tail 1500. With 4 runs it is weighted, and a job
/// one slot younger sees the runs of its own slot.
#[test]
fn a_job_past_the_recorded_runs_is_charged_flat() {
    let gone = Curve::of(&two_cores(3), 1500, WIDE, E);
    for k in [0, 1, 5, TAIL_SLOT, TAIL_SLOT + 7] {
        assert_eq!(gone.charge(6000, k, 777), 777, "k {k}");
    }
    let three = Curve::of(&two_cores(3), 1500, WIDE, E);
    assert_eq!(three.reach(2), 3);
    assert_eq!(three.charge(4000, 0, 777), 2000);
    assert_eq!(three.charge(4000, 1, 777), 2000);
    assert_eq!(three.charge(4000, 2, 777), 1500);
    assert_eq!(three.charge(4000, TAIL_SLOT, 777), 1500);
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
