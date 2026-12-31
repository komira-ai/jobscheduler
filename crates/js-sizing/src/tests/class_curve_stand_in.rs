//! A class's curve read for a job of another class with no run of its own
//! ([`ClassCurve::stand_in_at`]): each point the larger of the nearest-rank 90th percentile of the
//! kept runs still running there, unweighted (for memory, the largest such percentile over the
//! runs at least as long as one of them), and the point the class's own reading
//! ([`ClassCurve::at`]) gives there.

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

/// The curve in `unit` of a class that learned each of `runs` as ended at its time, read at
/// `at_ms`.
fn curve_of(unit: Unit, runs: &[(RunSeries<'_>, u64)], at_ms: u64) -> ClassCurve {
    let mut profile = Profile::new(unit);
    let mut curves = RunCurves::default();
    for (series, ended_ms) in runs {
        assert!(profile.check_and_learn(*series, *ended_ms, true).learned);
        assert!(curves.learn(*series, *ended_ms));
    }
    ClassCurve::of(&profile, &curves, &TailSpans::default(), at_ms).expect("a class with runs")
}

/// `count` points of `value`.
fn points(count: usize, value: u64) -> Vec<u64> {
    vec![value; count]
}

/// `light` runs of `small` and `heavy` runs of `small` for 6 s then `large` for 4 s, of 1 s a
/// point, each ended at `E`.
fn ten_seconds<'a>(
    (light, heavy): (usize, usize),
    (small, grown): (&'a [u32], &'a [u32]),
) -> Vec<(RunSeries<'a>, u64)> {
    let runs = std::iter::repeat_n(whole(small, 1), light);
    runs.chain(std::iter::repeat_n(whole(grown, 1), heavy))
        .map(|series| (series, E))
        .collect()
}

/// Asserts a new job read by a class of ten 10 s runs, eight at 2 GiB and two at 2 GiB for 6 s
/// then 20 GiB, is predicted 2 GiB for 6 s and 20 GiB from then to the runs' end, where their mean
/// there is 5.6 GiB; and a job 3 s old reads the same figures from its own point on. Catches the
/// weighted mean read for a stand-in, and a curve that depends on the job's age.
#[test]
fn a_stand_in_memory_point_is_the_9th_smallest_of_ten_runs_still_running() {
    let small = vec![2_048u32; 10];
    let grown = [vec![2_048u32; 6], vec![20_480; 4]].concat();
    let curve = curve_of(MEMORY_UNIT, &ten_seconds((8, 2), (&small, &grown)), E);
    let new = curve.stand_in_at(0).expect("a curve");
    let mut want = points(6, 2 * GIB);
    want.extend(points(4, 20 * GIB));
    assert_eq!(new.values(), want.as_slice());
    assert_eq!(new.end_ms(), 10_000);
    let mean = curve.at(0).expect("a curve");
    assert_eq!(
        mean.value_at(6_000),
        6_012_954_214,
        "(8 x 2 + 2 x 20) / 10 GiB"
    );
    let older = curve.stand_in_at(3_000).expect("the runs reach 3 s");
    assert_eq!(older.values(), &want[3..]);
}

/// Asserts the rank: of twenty runs, three that grow put the 18th smallest at their figure; two
/// leave it at the others' 2 GiB, below the twenty's mean, 3.8 GiB, which the point is then; one
/// run alone is its own figure. Catches a rank one too low (the 17th, 2 GiB, with three grown) or
/// one too high (the 19th, 20 GiB, with two).
#[test]
fn a_stand_in_point_is_the_ceiling_of_nine_tenths_of_its_runs() {
    let small = vec![2_048u32; 10];
    let grown = [vec![2_048u32; 6], vec![20_480; 4]].concat();
    let at_six = |runs: (usize, usize)| {
        let curve = curve_of(MEMORY_UNIT, &ten_seconds(runs, (&small, &grown)), E);
        curve.stand_in_at(0).expect("a curve").value_at(6_000)
    };
    assert_eq!(at_six((17, 3)), 20 * GIB);
    assert_eq!(at_six((18, 2)), 4_080_218_931, "(18 x 2 + 2 x 20) / 20 GiB");
    assert_eq!(at_six((0, 1)), 20 * GIB);
}

/// Asserts a point is over the runs still running there, and a job that has outlived every run
/// has no curve: of nine 2 s CPU runs at 40 cores and one 40 s run at one core, a new job is
/// predicted 40,000 m for 2 s (the 9th smallest of ten, above their mean, 36,100 m) and 1,000 m
/// from then to 40 s (the one run left); a job 41 s old has none. Catches a run that ended
/// counted at its last point, which kept the 9th smallest of ten at 40,000 m past the short
/// runs' end. And of eight 2 s runs at one core and two 40 s runs, one at one core and one at 40,
/// a new job is predicted their mean, 4,900 m, for 2 s (the 9th smallest of ten is 1,000 m) and
/// the 2nd smallest of the two left, 40,000 m, after (their mean is 20,500 m). Catches an ended
/// run counted 0 (the 9th smallest of ten would be 1,000 m, the point their mean) or at its last
/// point.
#[test]
fn a_stand_in_point_leaves_out_the_runs_that_ended() {
    let (short, long) = (vec![640u32; 2], vec![16u32; 40]);
    let mut runs: Vec<(RunSeries<'_>, u64)> = (0..9).map(|_| (whole(&short, 1), E)).collect();
    runs.push((whole(&long, 1), E));
    let curve = curve_of(CPU_UNIT, &runs, E);
    let new = curve.stand_in_at(0).expect("a curve");
    let mut want = points(2, 40_000);
    want.extend(points(38, 1_000));
    assert_eq!(new.values(), want.as_slice());
    assert_eq!(curve.stand_in_at(41_000), None);

    let (light, heavy) = (vec![16u32; 40], vec![640u32; 40]);
    let (short, mut runs) = (vec![16u32; 2], Vec::new());
    runs.extend((0..8).map(|_| (whole(&short, 1), E)));
    runs.extend([(whole(&light, 1), E), (whole(&heavy, 1), E)]);
    let new = curve_of(CPU_UNIT, &runs, E)
        .stand_in_at(0)
        .expect("a curve");
    let mut want = points(2, 4_900);
    want.extend(points(38, 40_000));
    assert_eq!(new.values(), want.as_slice());
}

/// Asserts a memory point is the largest, over the lengths the runs reach past it, of the 90th
/// percentile over the runs at least that long: of eighteen 2 s runs at 1 GiB, one 20 s run at
/// 10 GiB and one 40 s run at 1 GiB, a new job is predicted 10 GiB for 20 s (the 90th percentile
/// of the two runs at least 20 s long; that of all twenty, the 18th smallest, is 1 GiB) and 1 GiB
/// from then to 40 s, where the class's own reading is the mean of those two, 5.5 GiB, for 20 s.
/// Catches a memory stand-in read over all the runs still running alone, which charged a new job
/// 1 GiB for its first 2 s.
#[test]
fn a_stand_in_memory_point_is_the_largest_90th_percentile_over_the_runs_lengths() {
    let (short, middle, long) = (vec![1_024u32; 2], vec![10_240u32; 20], vec![1_024u32; 40]);
    let mut runs: Vec<(RunSeries<'_>, u64)> = (0..18).map(|_| (whole(&short, 1), E)).collect();
    runs.push((whole(&middle, 1), E));
    runs.push((whole(&long, 1), E));
    let curve = curve_of(MEMORY_UNIT, &runs, E);
    let new = curve.stand_in_at(0).expect("a curve");
    let mut want = points(20, 10 * GIB);
    want.extend(points(20, GIB));
    assert_eq!(new.values(), want.as_slice());
    let own = curve.at(0).expect("a curve");
    assert_eq!(own.value_at(0), 11 * GIB / 2, "(10 + 1) / 2 GiB");
}

/// Asserts the runs weigh alike: two heavy runs that ended four half-lives before eight light ones
/// still put the 9th smallest of ten at their figure, where the recency-weighted mean is near the
/// light runs'. Catches a weighted percentile.
#[test]
fn a_stand_in_point_weighs_every_run_alike() {
    let small = vec![2_048u32; 10];
    let grown = [vec![2_048u32; 6], vec![20_480; 4]].concat();
    let old = E - 4 * HALF_LIFE_MS;
    let mut runs: Vec<(RunSeries<'_>, u64)> = (0..2).map(|_| (whole(&grown, 1), old)).collect();
    runs.extend((0..8).map(|_| (whole(&small, 1), E)));
    let curve = curve_of(MEMORY_UNIT, &runs, E);
    assert_eq!(
        curve.stand_in_at(0).expect("a curve").value_at(6_000),
        20 * GIB
    );
    assert!(curve.at(0).expect("a curve").value_at(6_000) < 3 * GIB);
}

/// Asserts a CPU curve is read the same way, in millicores: of eight runs at one core and two at
/// one core for 6 s then 40 cores, a new job is predicted 1,000 m for 6 s and 40,000 m after,
/// where the mean is 8,800 m. Catches the CPU mean read for a stand-in.
#[test]
fn a_stand_in_cpu_point_is_the_9th_smallest_of_ten_runs_still_running() {
    let small = vec![16u32; 10];
    let grown = [vec![16u32; 6], vec![640; 4]].concat();
    let curve = curve_of(CPU_UNIT, &ten_seconds((8, 2), (&small, &grown)), E);
    let new = curve.stand_in_at(0).expect("a curve");
    let mut want = points(6, 1_000);
    want.extend(points(4, 40_000));
    assert_eq!(new.values(), want.as_slice());
    assert_eq!(curve.at(0).expect("a curve").value_at(6_000), 8_800);
}

/// Asserts a point is never below the class's own reading: one heavy run among ten, the most
/// recent, leaves the 9th smallest of ten at the light runs' figure, and the recency-weighted mean
/// there, above it, is the point; for memory (2 GiB light, 20 GiB heavy from 6 s) and for CPU (one
/// core light, 40 cores heavy). Catches a stand-in charged the 90th percentile alone, below what a
/// job of the class itself is charged.
#[test]
fn a_stand_in_point_is_the_weighted_mean_where_that_is_above_the_90th_percentile() {
    for (unit, light, heavy) in [(MEMORY_UNIT, 2_048u32, 20_480u32), (CPU_UNIT, 16, 640)] {
        let small = vec![light; 10];
        let grown = [vec![light; 6], vec![heavy; 4]].concat();
        let old = E - 4 * HALF_LIFE_MS;
        let mut runs: Vec<(RunSeries<'_>, u64)> = (0..9).map(|_| (whole(&small, 1), old)).collect();
        runs.push((whole(&grown, 1), E));
        let curve = curve_of(unit, &runs, E);
        let (new, own) = (
            curve.stand_in_at(0).expect("a curve"),
            curve.at(0).expect("a curve"),
        );
        assert_eq!(new.values(), own.values());
        let light_figure = new.value_at(0);
        assert!(
            new.value_at(6_000) > 5 * light_figure,
            "the recent heavy run weighs the most: {} against {light_figure}",
            new.value_at(6_000)
        );
    }
}
