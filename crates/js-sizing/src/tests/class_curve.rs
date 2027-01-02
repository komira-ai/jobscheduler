//! A class's curve ([`ClassCurve`]): the kept runs' own series at one period, read for a job of
//! any age as, at each point, the weighted mean of the runs still running there for CPU, and for
//! memory the largest such mean over the runs at least as long as each length the point is reached
//! by.

use super::*;

/// When the runs of these tests end, and when every class is read: each run weighs the same.
const E: u64 = 10 * HALF_LIFE_MS;

/// A series of `points` of `every` seconds whose run lasts exactly its points.
fn whole(points: &[u32], every: u32) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: every,
        points,
        run_usec: points.len() as u64 * u64::from(every) * 1_000_000,
    }
}

/// A series of `points` of `every` seconds whose run lasts `run_usec`.
fn lasting(points: &[u32], every: u32, run_usec: u64) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: every,
        points,
        run_usec,
    }
}

/// A profile in `unit` that learned each of `runs` as ended at its time, and the series learned
/// beside it.
fn class(unit: Unit, runs: &[(RunSeries<'_>, u64)]) -> (Profile, RunCurves) {
    let mut profile = Profile::new(unit);
    let mut curves = RunCurves::default();
    for (series, ended_ms) in runs {
        assert!(profile.check_and_learn(*series, *ended_ms, true).learned);
        assert!(curves.learn(*series, *ended_ms));
    }
    (profile, curves)
}

/// The curve of `runs` in `unit`, read at `at_ms`.
fn curve_of(unit: Unit, runs: &[(RunSeries<'_>, u64)], at_ms: u64) -> ClassCurve {
    let (profile, curves) = class(unit, runs);
    ClassCurve::of(&profile, &curves, &TailSpans::default(), at_ms).expect("a class with runs")
}

/// `mib` MiB in bytes.
fn mib(mib: u64) -> u64 {
    mib * MIB
}

/// Asserts a class whose runs last 20 minutes has a period of 16 s (128 points of 16 s cover 2048
/// s, 128 of 8 s only 1024 s), reads its burst at minute 15 (point 56, 896 s to 912 s) at the
/// offset 900 s, and a host sum holding the job refuses a new job at minute 15 and not before or
/// after. Catches a curve that ends at 128 s or lumps the minutes after it into one slot, which
/// would let a new job in at the burst.
#[test]
fn a_class_of_twenty_minute_runs_has_a_16_second_period_and_its_burst_is_in_the_sum_at_minute_15() {
    let mut points = vec![16u32; 75];
    points[56] = 320;
    let curve = curve_of(CPU_UNIT, &[(whole(&points, 16), E)], E);
    assert_eq!(curve.period_secs(), 16);
    assert_eq!(curve.runs(), 1);
    let job = curve.at(0).expect("a new job has a curve");
    assert_eq!(job.period_ms(), 16_000);
    assert_eq!(job.value_at(0), 1_000);
    assert_eq!(job.value_at(895_999), 1_000);
    assert_eq!(job.value_at(896_000), 20_000, "the burst is at minute 15");
    assert_eq!(job.value_at(900_000), 20_000);
    assert_eq!(job.value_at(911_999), 20_000);
    assert_eq!(job.value_at(912_000), 1_000);
    assert_eq!(job.end_ms(), 1_200_000);
    assert_eq!(job.value_at(1_200_000), 0, "the job ends with its runs");

    let sum = HostSum::new(vec![JobTerm::new(job)], 0, 0);
    let new = JobCurve::held(1_000, 1_000);
    assert_eq!(sum.fit(&new, 0, 20_500), Ok(()), "now");
    assert_eq!(sum.fit(&new, 600_000, 20_500), Ok(()), "at minute 10");
    assert_eq!(sum.fit(&new, 912_000, 20_500), Ok(()), "after the burst");
    let refused = sum.fit(&new, 900_000, 20_500).expect_err("at minute 15");
    assert_eq!((refused.from_ms, refused.at_ms), (900_000, 900_000));
    assert_eq!((refused.total, refused.new_term), (20_000, 1_000));
    assert_eq!(sum.earliest_start_from(&new, 20_500, 0), Some(0));
    let burst = JobCurve::held(1_000, 1_000_000);
    assert_eq!(
        sum.earliest_start_from(&burst, 20_500, 0),
        Some(912_000),
        "a long job waits past the burst, which no 128 s horizon sees"
    );
}

/// Asserts a class of 3 s runs has a period of 1 s and three non-zero points, each held for its own
/// second: not one 2 s slot that smears the burst of the last second over the one before. A host
/// holding one job fits a second whose burst falls in a different second, which a 2 s slot
/// refused. Catches a curve cut into slots of 2 s.
#[test]
fn a_class_of_3_second_runs_has_a_1_second_period_and_three_non_zero_points() {
    let points = [32, 16, 48];
    let curve = curve_of(CPU_UNIT, &[(whole(&points, 1), E)], E);
    assert_eq!(curve.period_secs(), 1);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.values(), &[2_000, 1_000, 3_000]);
    assert_eq!(job.period_ms(), 1_000);
    assert_eq!(job.end_ms(), 3_000);

    let burst_early = curve_of(CPU_UNIT, &[(whole(&[32], 1), E)], E)
        .at(0)
        .expect("a curve");
    let burst_late = curve_of(CPU_UNIT, &[(whole(&[0, 32], 1), E)], E)
        .at(0)
        .expect("a curve");
    assert_eq!(burst_late.values(), &[0, 2_000]);
    let sum = HostSum::new(vec![JobTerm::new(burst_early)], 0, 0);
    assert_eq!(
        sum.fit(&burst_late, 0, 2_000),
        Ok(()),
        "two bursts of 2 cores in different seconds fit 2 cores"
    );
    let same = HostSum::new(vec![JobTerm::new(burst_late.clone())], 0, 0);
    assert!(same.fit(&burst_late, 0, 2_000).is_err());
}

/// Asserts the period is the smallest power of two that holds the longest kept run in 128 points
/// (a 128 s run: 1 s; a 129 s run: 2 s), and is never below the coarsest granularity among the
/// kept runs: a run of three 32 s points (96 s) gives 32 s. Catches a period that is too fine to
/// hold a kept run, or finer than a run's own points, which would have to be interpolated.
#[test]
fn the_period_is_the_smallest_power_of_two_that_holds_the_longest_run_and_its_coarsest_points() {
    let period = |points: &[u32], every: u32, run_usec: u64| {
        curve_of(MEMORY_UNIT, &[(lasting(points, every, run_usec), E)], E).period_secs()
    };
    assert_eq!(period(&[5; 128], 1, 128_000_000), 1);
    assert_eq!(period(&[5; 65], 2, 129_000_000), 2);
    assert_eq!(period(&[5; 3], 32, 96_000_000), 32);
    assert_eq!(period(&[5; 128], 1, 127_000_001), 1, "rounded up to 128 s");
    assert_eq!(period(&[5; 100], 4, 400_000_000), 4);
    assert_eq!(period(&[5; 128], 16, 2_048_000_000), 16);
    let (profile, curves) = class(MEMORY_UNIT, &[]);
    assert!(ClassCurve::of(&profile, &curves, &TailSpans::default(), E).is_none());
}

/// Asserts each point of a job's memory curve is the largest mean over the runs that go on,
/// whatever the job's age: of a 10 s run of 100 MiB and a 30 s run of 200 MiB, a new job is 200
/// MiB for the 30 s (for the first 10 s the long run alone, 200 MiB, is above both runs' mean, 150
/// MiB; for the last 20 s it is the only run still running); a job at exactly 10 s and one 1 ms
/// past it are 200 MiB for the rest, as the new job is at the same moments; a job exactly 30 s
/// old has no point left, so its curve is empty; a job past it has outlived every run and has no
/// curve. Catches a short run counted 0 after its end (100 MiB after 10 s), a job's own age
/// ignored, an outlived job given a curve, and a young job's first 10 s charged the mean of both
/// runs (150 MiB) instead of the long run it would be if it goes on.
#[test]
fn a_job_curve_is_at_each_point_the_largest_mean_of_the_runs_that_go_on_there() {
    let (short, long) = (vec![100u32; 10], vec![200u32; 30]);
    let runs = [(whole(&short, 1), E), (whole(&long, 1), E)];
    let curve = curve_of(MEMORY_UNIT, &runs, E);
    let at_zero = curve.at(0).expect("a curve");
    assert_eq!(at_zero.values(), vec![mib(200); 30].as_slice());
    assert_eq!(at_zero.period_ms(), 1_000);
    assert_eq!(at_zero.into_first_ms(), 0);
    let at_ten = curve.at(10_000).expect("the short run is 10 s long");
    assert_eq!(at_ten.values(), vec![mib(200); 20].as_slice());
    assert_eq!(at_ten.into_first_ms(), 0);
    let past_short = curve.at(10_001).expect("the long run");
    assert_eq!(past_short.values(), vec![mib(200); 20].as_slice());
    assert_eq!(past_short.into_first_ms(), 1, "1 ms into the 11th second");
    let at_the_end = curve.at(30_000).expect("exactly as old as the longest run");
    assert!(at_the_end.is_empty());
    assert!(curve.at(30_001).is_none(), "outlived every run");
    assert!(curve.at(u64::MAX).is_none());
}

/// Asserts a class of nine runs of 20 s at 100 MiB and one of 100 s at 1000 MiB charges a new job
/// 1000 MiB from its first second (the long run it would be if it goes on, above the ten runs'
/// mean of 190 MiB) to 100 s, and a job older than every short run the same 1000 MiB at the same
/// moments of its age; the reading placement once used ([`ClassCurve::at_ended0`]) charges the
/// new job the ten runs' 190 MiB for 20 s, then a tenth of the long run from 20 s on (the nine
/// ended runs counted 0), and the older job the long run. Catches a new job's charge diluted by the
/// short runs (190 MiB, which rises to 1000 MiB as the job outlives them), and an ended-0 reading
/// that no longer measures the old one.
#[test]
fn a_young_and_an_older_job_of_a_mixed_class_are_charged_the_same_at_each_moment_of_their_age() {
    let (short, long) = (vec![100u32; 20], vec![1_000u32; 100]);
    let mut runs: Vec<(RunSeries<'_>, u64)> = (0..9).map(|n| (whole(&short, 1), E + n)).collect();
    runs.push((whole(&long, 1), E + 9));
    let curve = curve_of(MEMORY_UNIT, &runs, E + 9);
    let young = curve.at(0).expect("a curve");
    assert_eq!(young.value_at(0), mib(1_000));
    assert_eq!(young.value_at(19_999), mib(1_000));
    assert_eq!(young.value_at(20_000), mib(1_000));
    assert_eq!(young.value_at(99_999), mib(1_000));
    assert_eq!(young.end_ms(), 100_000);
    let older = curve.at(30_000).expect("the long run is 100 s");
    assert_eq!(older.value_at(0), mib(1_000));
    assert_eq!(older.value_at(69_999), mib(1_000));
    assert_eq!(older.value_at(70_000), 0);
    let diluted = curve.at_ended0(0).expect("a curve");
    assert_eq!(diluted.value_at(0), mib(190));
    assert_eq!(diluted.value_at(20_000), mib(100));
    let ended0_older = curve.at_ended0(30_000).expect("the long run is 100 s");
    assert_eq!(ended0_older.value_at(0), mib(1_000));
    assert!(curve.at_ended0(100_001).is_none());
}

/// Asserts runs weigh by the age of their end (the profile's weights, halving every six hours):
/// a run of 100 MiB that ended a half-life before a run of 400 MiB counts half, so the mean is 300
/// MiB. Catches a curve whose runs weigh alike or by their order.
#[test]
fn the_runs_of_a_class_weigh_by_the_age_of_their_end() {
    let (old, new) = (vec![100u32; 4], vec![400u32; 4]);
    let runs = [(whole(&old, 1), E), (whole(&new, 1), E + HALF_LIFE_MS)];
    let curve = curve_of(MEMORY_UNIT, &runs, E + HALF_LIFE_MS);
    assert_eq!(curve.at(0).expect("a curve").values(), &[mib(300); 4]);
}

/// Asserts a curve made at one time and read again by the weights its class's runs have at a later
/// time is the curve the class makes then, for CPU and for memory, of a run of 12 s and one of 40 s
/// that ended 8 hours apart; and that read again by the weights it was made with it is itself.
/// Catches a curve read again that keeps a run's old weight, or reads its points by another rule
/// than the curve made anew.
#[test]
fn a_curve_read_again_by_later_weights_is_the_curve_made_then() {
    let (short, long) = ([16u32, 32, 48], [64u32; 10]);
    for unit in [CPU_UNIT, MEMORY_UNIT] {
        let runs = [(whole(&short, 4), E), (whole(&long, 4), E + 8 * 3_600_000)];
        let (profile, curves) = class(unit, &runs);
        let spans = TailSpans::default();
        let made = |at| ClassCurve::of(&profile, &curves, &spans, at).expect("a class with runs");
        let (then, later) = (E + 9 * 3_600_000, E + 30 * 3_600_000);
        assert_ne!(profile.weights(then), profile.weights(later));
        assert_ne!(made(then), made(later));
        assert_eq!(made(then).weighed(&profile.weights(later)), made(later));
        assert_eq!(made(then).weighed(&profile.weights(then)), made(then));
    }
}

/// Asserts runs too old to weigh weigh alike when all of them are (a class idle for 33 half-lives
/// still has its curve), and weigh nothing next to a run that has a weight. Catches a division by
/// no weight, and a stale run dragging a fresh class down.
#[test]
fn runs_too_old_to_weigh_weigh_alike_only_when_every_run_is() {
    let (a, b) = (vec![100u32; 4], vec![300u32; 4]);
    let late = 33 * HALF_LIFE_MS;
    let stale = [(whole(&a, 1), 0), (whole(&b, 1), 1)];
    let curve = curve_of(MEMORY_UNIT, &stale, late);
    assert_eq!(curve.at(0).expect("a curve").values(), &[mib(200); 4]);
    let one_fresh = [(whole(&a, 1), 0), (whole(&b, 1), late)];
    let curve = curve_of(MEMORY_UNIT, &one_fresh, late);
    assert_eq!(curve.at(0).expect("a curve").values(), &[mib(300); 4]);
}

/// Asserts the runs still running at a point weigh alike when none of them has a weight, and that
/// the reading placement once used counts an ended run 0: of a stale run of 30 s at 100 MiB and a
/// fresh one of 10 s at 200 MiB, a new job is 200 MiB while the fresh run lasts (the stale one has
/// no weight beside it), then the stale run alone at 100 MiB; the ended-0 reading is 0 from 10 s
/// on (the fresh run ended, the stale run has no weight). Catches a mean divided by no weight.
#[test]
fn runs_still_running_weigh_alike_when_none_has_a_weight() {
    let (stale, fresh) = (vec![100u32; 30], vec![200u32; 10]);
    let late = 33 * HALF_LIFE_MS;
    let runs = [(whole(&stale, 1), 0), (whole(&fresh, 1), late)];
    let curve = curve_of(MEMORY_UNIT, &runs, late);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.value_at(0), mib(200));
    assert_eq!(job.value_at(10_000), mib(100));
    assert_eq!(job.value_at(29_999), mib(100));
    assert!(curve.at(30_001).is_none());
    let ended0 = curve.at_ended0(0).expect("a curve");
    assert_eq!(ended0.value_at(0), mib(200));
    assert_eq!(
        ended0.value_at(10_000),
        0,
        "the fresh run ended, the stale run has no weight"
    );
}

/// Asserts CPU points are combined to the class period by the largest of the points each period
/// covers, as memory points are, the last point of a run counting though it covers only part of its
/// period. A run of 7 s in points of 2 s, the last 1 s long, at 2, 4, 6 and 12 sixteenths, read at
/// a 4 s period (a second run of one 4 s point makes it) has 4 sixteenths (250 m) for its first 4 s
/// and 12 sixteenths (750 m) for the last 3 s, not the time-weighted means (187.5 m and 500 m);
/// with the other run at 2000 m the class reads (250 + 2000) / 2 = 1125 m, then 750 m (the other run
/// has ended). Catches a pair averaged, which halves a burst the run recorded in one of its points.
#[test]
fn cpu_points_combine_to_the_period_by_their_largest_with_a_partial_last_point() {
    let (first, second) = ([2, 4, 6, 12], [32]);
    let runs = [
        (lasting(&first, 2, 7_000_000), E),
        (lasting(&second, 4, 4_000_000), E),
    ];
    let curve = curve_of(CPU_UNIT, &runs, E);
    assert_eq!(curve.period_secs(), 4);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.values(), &[1_125, 750]);
    assert_eq!(job.period_ms(), 4_000);
}

/// Asserts a CPU run that the agent folded several times is folded again to the period exactly:
/// a run of 149 s in 75 points of 2 s (the last covers 1 s), at (n % 5 + 1) sixteenths, and a run
/// of 400 s in 100 points of 4 s at 1 core, read at a 4 s period, gives for each 4 s the larger of
/// the run's two points in it, with the last point (point 37, second 148 only, 5 sixteenths =
/// 312.5 m) as it is, and the other run alone for the points after the run ended. Catches a point
/// read past the run's end or a pair that is not reduced to its larger point.
#[test]
fn cpu_of_a_run_folded_several_times_is_the_largest_of_its_points_in_each_period() {
    let points: Vec<u32> = (0..75).map(|n| n % 5 + 1).collect();
    let long = vec![16u32; 100];
    let runs = [
        (lasting(&points, 2, 149_000_000), E),
        (lasting(&long, 4, 400_000_000), E),
    ];
    let job = curve_of(CPU_UNIT, &runs, E).at(0).expect("a curve");
    // 4 s point k is the larger of 2 s points 2k and 2k + 1 (both whole), in sixteenths.
    let largest = |k: u32| f64::from(((2 * k) % 5 + 1).max((2 * k + 1) % 5 + 1));
    for k in 0..37u32 {
        let want = ((largest(k) * 1_000.0 / 16.0 + 1_000.0) / 2.0 + 0.5).floor() as u64;
        assert_eq!(job.values()[k as usize], want, "point {k}");
    }
    assert_eq!(job.values()[37], 656, "(312.5 + 1000) / 2, rounded half up");
    assert_eq!(
        job.values()[38],
        1_000,
        "the 149 s run ended: the other run alone"
    );
    assert_eq!(job.values()[99], 1_000);
    assert_eq!(job.values().len(), 100);
}

/// Asserts a mean that is exactly half a millicore rounds up: three runs of equal weight, two of
/// 151 s at 2 s points whose last 4 s point at the class's 4 s period covers 3 s, at 1 and 2
/// sixteenths in the one and 0 and 2 in the other (each period reads its larger point, 125 m), and
/// one of 400 s at 4 s points at 1 sixteenth (62.5 m) there, have a mean of 104.17 m, which reads
/// 104 m; with the long run at 5 sixteenths (312.5 m) the mean is exactly 187.5 m, which reads
/// 188 m. Catches a tie rounded down, or a mean rounded to the nearest before the weights sum.
#[test]
fn a_mean_of_exactly_half_a_millicore_over_points_folded_to_the_period_rounds_up() {
    for (long_at, want) in [(1u32, 104u64), (5, 188)] {
        let (mut one, mut other) = (vec![0u32; 76], vec![0u32; 76]);
        (one[74], one[75]) = (1, 2);
        (other[74], other[75]) = (0, 2);
        let mut long = vec![0u32; 100];
        long[37] = long_at;
        let runs = [
            (lasting(&one, 2, 151_000_000), E),
            (lasting(&other, 2, 151_000_000), E),
            (lasting(&long, 4, 400_000_000), E),
        ];
        let curve = curve_of(CPU_UNIT, &runs, E);
        assert_eq!(curve.period_secs(), 4);
        let job = curve.at(0).expect("a curve");
        assert_eq!(job.values().len(), 38);
        assert_eq!(job.values()[37], want, "{long_at}");
    }
}

/// Asserts jobs of a class at different ages are summed at their own ages for CPU and memory: a
/// class of one run of four 16 s points at 1, 2, 3 and 4 (cores, MiB) read for a job 20 s old (4 s
/// into its second point) and a new job totals 3, then 4 from 12 s, 5 from 16 s, 6 from 28 s, 7
/// from 32 s, 3 from 44 s, 4 from 48 s and 0 from 64 s. Catches a job's age not moving its steps
/// (the steps of the older job at 16 s, not 12 s) or a unit that is not summed.
#[test]
fn jobs_of_a_class_at_different_ages_are_summed_at_their_own_ages_in_cpu_and_in_memory() {
    for (unit, points, one) in [
        (CPU_UNIT, [16u32, 32, 48, 64], 1_000u64),
        (MEMORY_UNIT, [1, 2, 3, 4], MIB),
    ] {
        let curve = curve_of(unit, &[(whole(&points, 16), E)], E);
        let older = curve.at(20_000).expect("the run reached 20 s");
        assert_eq!(older.into_first_ms(), 4_000);
        assert_eq!(older.values(), &[2 * one, 3 * one, 4 * one]);
        let new = curve.at(0).expect("a curve");
        let sum = HostSum::new(vec![JobTerm::new(older), JobTerm::new(new)], 0, 0);
        for (from_ms, want) in [
            (0, 3),
            (11_999, 3),
            (12_000, 4),
            (15_999, 4),
            (16_000, 5),
            (27_999, 5),
            (28_000, 6),
            (31_999, 6),
            (32_000, 7),
            (43_999, 7),
            (44_000, 3),
            (47_999, 3),
            (48_000, 4),
            (63_999, 4),
            (64_000, 0),
        ] {
            assert_eq!(sum.total_at(from_ms), want * one, "at {from_ms} ms");
        }
    }
}

/// Asserts memory points are combined to the period by their maximum: a run of 6 s at 10, 50, 30,
/// 20, 40 and 5 MiB read at a 4 s period (a second run of one 4 s point makes it) has 50 MiB and
/// 40 MiB (the last two points; the 5 MiB point is not averaged in): with the second run of 8 MiB
/// the class reads 50 MiB, then 40 MiB (the first run alone, the longer, is above both runs' mean
/// of (50 + 8) / 2 = 29 MiB, and the second run has ended by the second point). Catches a mean
/// over a pair of memory points (30 MiB at the first point) and a first point read as the two
/// runs' mean.
#[test]
fn memory_points_combine_to_the_period_by_their_maximum() {
    let (first, second) = ([10, 50, 30, 20, 40, 5], [8]);
    let runs = [(whole(&first, 1), E), (lasting(&second, 4, 4_000_000), E)];
    let curve = curve_of(MEMORY_UNIT, &runs, E);
    assert_eq!(curve.period_secs(), 4);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.values(), &[mib(50), mib(40)]);
}

/// Asserts a CPU burst a run recorded in points finer than the class's period is held whole at the
/// period, as a memory peak is: a run of 200 s in 2 s points at 4 sixteenths (250 m) but for 640
/// (40 cores) at its points 11 and 12 (22 s to 26 s), beside a run of 300 s in 4 s points (which
/// makes the period 4 s) at 250 m but for 40 cores at its points 5 and 6 (20 s to 28 s), reads
/// 40 000 m at the class's points 5 and 6, each of which holds one 2 s point of the first run's
/// burst, and 250 m around them. Catches a fold that averages the burst with the idle point beside
/// it (20 125 m for the first run, 30 063 m for the class), under which a host's sum admits jobs
/// started together whose bursts then pass its cores.
#[test]
fn a_cpu_burst_recorded_finer_than_the_period_is_held_whole_at_the_period() {
    let mut fine = vec![4u32; 100];
    fine[11..13].fill(640);
    let mut coarse = vec![4u32; 75];
    coarse[5..7].fill(640);
    let runs = [(whole(&fine, 2), E), (whole(&coarse, 4), E)];
    let curve = curve_of(CPU_UNIT, &runs, E);
    assert_eq!(curve.period_secs(), 4);
    let job = curve.at(0).expect("a curve");
    assert_eq!(&job.values()[3..9], &[250, 250, 40_000, 40_000, 250, 250]);
    assert_eq!(job.values().len(), 75);
}

/// Asserts that jobs of a class started together are refused by a host's sum once their summed
/// burst passes its limit, for CPU and for memory alike: the class of the two runs of
/// [`a_cpu_burst_recorded_finer_than_the_period_is_held_whole_at_the_period`] (40 cores from 20 s
/// to 28 s, 250 m around it), and a memory class of the same shape (100 GiB, 1 GiB around it),
/// summed on a host of 88 cores and 256 GiB. The first two jobs fit; the third does not, at its
/// point 5 (20 s), where the sum holds the two bursts (80 000 m, 200 GiB) and it adds its own.
/// Catches a class curve whose burst is averaged with the idle point beside it, under which the
/// third job's CPU fits a sum that holds 60 126 m there.
#[test]
fn jobs_started_together_are_refused_once_their_summed_burst_passes_the_limit() {
    for (unit, (idle, burst), (one, limit)) in [
        (CPU_UNIT, (4u32, 640u32), (40_000u64, 88_000u64)),
        (
            MEMORY_UNIT,
            (1 << 10, 100 << 10),
            (mib(100 << 10), 256 * GIB),
        ),
    ] {
        let mut fine = vec![idle; 100];
        fine[11..13].fill(burst);
        let mut coarse = vec![idle; 75];
        coarse[5..7].fill(burst);
        let runs = [(whole(&fine, 2), E), (whole(&coarse, 4), E)];
        let job = curve_of(unit, &runs, E).at(0).expect("a curve");
        let mut sum = HostSum::new(Vec::new(), 0, 0);
        for _ in 0..2 {
            assert_eq!(sum.fit(&job, 0, limit), Ok(()), "{unit:?}");
            sum.add(JobTerm::new(job.clone()));
        }
        let refused = sum
            .fit(&job, 0, limit)
            .expect_err("the third burst is over");
        let want = Binding {
            point: 5,
            from_ms: 20_000,
            at_ms: 20_000,
            total: 2 * one,
            new_term: one,
            correction: 0,
            limit,
        };
        assert_eq!(refused, want, "{unit:?}");
    }
}

/// Asserts there is no floor, margin or step on a figure: a CPU point of 1 sixteenth (62.5 m) reads
/// 63 m (to the nearest, a half up), 3 sixteenths 188 m (187.5 up), and 8 sixteenths 500 m, where
/// the flat booking floors at 250 m and steps by 250 m; a memory point is its MiB exactly, with no
/// 1.2 x or 128 MiB; the mean of 1 and 2 sixteenths (93.75 m) reads 94 m. Catches a floor, a
/// step, a margin or a rounding down on the curve.
#[test]
fn a_figure_is_rounded_to_the_nearest_once_and_has_no_floor_or_margin() {
    let cpu = curve_of(CPU_UNIT, &[(whole(&[1, 3, 8], 1), E)], E);
    assert_eq!(cpu.at(0).expect("a curve").values(), &[63, 188, 500]);
    let memory = curve_of(MEMORY_UNIT, &[(whole(&[1, 7], 1), E)], E);
    assert_eq!(
        memory.at(0).expect("a curve").values(),
        &[MIB, 7 * MIB],
        "1 MiB is 1 MiB"
    );
    let (one, two) = ([1u32], [2u32]);
    let both = curve_of(CPU_UNIT, &[(whole(&one, 1), E), (whole(&two, 1), E)], E);
    assert_eq!(both.at(0).expect("a curve").values(), &[94]);
}

/// Asserts a job in the middle of a point of a long period reads the rest of it: a job 905 s into
/// the 20-minute class (point 56 from 896 s) holds the burst for the 7 s left of its point, then
/// the baseline, and its curve ends where the class's runs end. Catches a job's offset not
/// shifted by its age.
#[test]
fn a_job_inside_a_point_holds_it_to_where_the_point_ends() {
    let mut points = vec![16u32; 75];
    points[56] = 320;
    let curve = curve_of(CPU_UNIT, &[(whole(&points, 16), E)], E);
    let job = curve.at(905_000).expect("a curve");
    assert_eq!(job.into_first_ms(), 9_000);
    assert_eq!(job.value_at(0), 20_000);
    assert_eq!(job.value_at(6_999), 20_000);
    assert_eq!(job.value_at(7_000), 1_000);
    assert_eq!(job.end_ms(), 1_200_000 - 905_000);
}
