//! A memory curve of a class whose runs end at different ages ([`ClassCurve`]): a point is the
//! largest, over the lengths the kept runs reach past it, of the weighted mean of the point over
//! the runs at least that long. A young job is charged at its first points what the runs that
//! go on to its later points held there, not a mean that the runs which end first pull down.
//! A CPU curve keeps the mean of the runs still running at each point.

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

/// `mib` MiB in bytes.
fn mib(mib: u64) -> u64 {
    mib * MIB
}

/// `count` points of `value`.
fn points(count: usize, value: u64) -> Vec<u64> {
    vec![value; count]
}

/// Asserts a job of a class of nine runs of 2 s at 1 GiB and one run of 40 s at 46.5 GiB (the
/// black-box placer test's young class) is charged 46.5 GiB at each of its 40 seconds when it is
/// new, and from where it is at 1 s old: the long run is the only run that reaches the job's
/// later points, so it is charged that run's figure at its first two too. Catches the mean of all
/// ten runs at the first two points (5,683.2 MiB), which put a sixth such job on a host whose
/// five held 46.5 GiB each until they ended.
#[test]
fn a_young_job_of_nine_short_small_runs_and_one_long_large_run_is_charged_the_long_run_from_its_start()
 {
    let (short, long) = (vec![1_024u32; 2], vec![47_616u32; 40]);
    let mut runs: Vec<(RunSeries<'_>, u64)> = (0..9).map(|_| (whole(&short, 1), E)).collect();
    runs.push((whole(&long, 1), E));
    let curve = curve_of(MEMORY_UNIT, &runs, E);
    assert_eq!(curve.period_secs(), 1);
    let new = curve.at(0).expect("a curve");
    assert_eq!(new.values(), points(40, mib(47_616)).as_slice());
    assert_eq!(new.end_ms(), 40_000);
    let second = curve.at(1_000).expect("the short runs reach 1 s");
    assert_eq!(second.values(), points(39, mib(47_616)).as_slice());
    let ended0 = curve.at_ended0(0).expect("a curve");
    assert_eq!(
        ended0.value_at(0),
        5_959_267_123,
        "(9 x 1024 + 47616) / 10 MiB"
    );
}

/// Asserts a point is the mean of the runs still running there when the runs that go on hold
/// less: of a 10 s run at 300 MiB and a 30 s run at 100 MiB, a new job is charged their mean,
/// 200 MiB, for 10 s, then 100 MiB. Catches a curve read by its longest runs alone (100 MiB from
/// the start) and the largest run at each point (300 MiB).
#[test]
fn a_point_is_the_mean_of_the_runs_still_running_there_when_the_longer_runs_hold_less() {
    let (short, long) = (vec![300u32; 10], vec![100u32; 30]);
    let runs = [(whole(&short, 1), E), (whole(&long, 1), E)];
    let new = curve_of(MEMORY_UNIT, &runs, E).at(0).expect("a curve");
    let mut want = points(10, mib(200));
    want.extend(points(20, mib(100)));
    assert_eq!(new.values(), want.as_slice());
}

/// Asserts a point takes, of the lengths the runs reach past it, the mean that asks the most: of
/// runs of 10 s at 100 MiB, 20 s at 400 MiB and 30 s at 100 MiB, a new job is charged 250 MiB for
/// 20 s (the mean of the two runs at least 20 s long, above the three runs' 200 MiB and the
/// longest run's 100 MiB) and 100 MiB for the last 10. Catches the mean of the runs still running
/// at each point (200 MiB for the first 10 s), the largest run (400 MiB) and the longest run
/// alone (100 MiB).
#[test]
fn a_point_is_the_largest_mean_over_the_runs_at_least_as_long_as_a_later_point() {
    let (a, b, c) = (vec![100u32; 10], vec![400u32; 20], vec![100u32; 30]);
    let runs = [(whole(&a, 1), E), (whole(&b, 1), E), (whole(&c, 1), E)];
    let new = curve_of(MEMORY_UNIT, &runs, E).at(0).expect("a curve");
    let mut want = points(20, mib(250));
    want.extend(points(10, mib(100)));
    assert_eq!(new.values(), want.as_slice());
    let older = curve_of(MEMORY_UNIT, &runs, E)
        .at(15_000)
        .expect("two runs reach 15 s");
    assert_eq!(older.values()[..5], points(5, mib(250))[..]);
    assert_eq!(older.values()[5..], points(10, mib(100))[..]);
}

/// Asserts the runs that go on are weighed by the age of their end: of a 5 s run at 100 MiB and
/// two runs of 20 s, one at 400 MiB that ended a half-life before the other at 100 MiB, a new job
/// is charged the two long runs' weighted mean, (0.5 x 400 + 100) / 1.5 = 200 MiB, at every
/// point. Catches the long runs weighed alike (250 MiB) and the mean of the three runs still
/// running at the first points ((100 + 200 + 100) / 2.5 = 160 MiB).
#[test]
fn the_runs_that_go_on_weigh_by_the_age_of_their_end() {
    let (short, old, new) = (vec![100u32; 5], vec![400u32; 20], vec![100u32; 20]);
    let at = E + HALF_LIFE_MS;
    let runs = [
        (whole(&old, 1), E),
        (whole(&short, 1), at),
        (whole(&new, 1), at),
    ];
    let job = curve_of(MEMORY_UNIT, &runs, at).at(0).expect("a curve");
    assert_eq!(job.values(), points(20, mib(200)).as_slice());
}

/// Asserts the runs that go on weigh alike when none of them has a weight: of a fresh 10 s run at
/// 100 MiB and two stale runs of 30 s at 200 and 400 MiB, too old to weigh, a new job is charged
/// the stale runs' plain mean, 300 MiB, from its start (above the fresh run alone, which is all
/// the three runs' weighted mean is at the first points). Catches a mean divided by no weight.
#[test]
fn the_runs_that_go_on_weigh_alike_when_none_has_a_weight() {
    let (fresh, low, high) = (vec![100u32; 10], vec![200u32; 30], vec![400u32; 30]);
    let late = 33 * HALF_LIFE_MS;
    let runs = [
        (whole(&low, 1), 0),
        (whole(&high, 1), 1),
        (whole(&fresh, 1), late),
    ];
    let job = curve_of(MEMORY_UNIT, &runs, late).at(0).expect("a curve");
    assert_eq!(job.values(), points(30, mib(300)).as_slice());
}

/// Asserts a class whose runs end together keeps the survivor mean at every point: of two runs of
/// 20 s, one at 100 MiB that ended a half-life before the other at 400 MiB, a new job is charged
/// their weighted mean, (0.5 x 100 + 400) / 1.5 = 300 MiB, at each of its 20 seconds, and a job
/// 10 s old the same at each of its last 10, which is what the recorder's comparison reading
/// (each point the weighted mean over every kept run) gives too. Catches a reading that charges
/// such a class more than the mean of its runs, such as their largest run (400 MiB) or their
/// runs weighed alike (250 MiB).
#[test]
fn a_class_whose_runs_end_together_is_charged_the_mean_of_its_runs_at_every_point() {
    let (low, high) = (vec![100u32; 20], vec![400u32; 20]);
    let at = E + HALF_LIFE_MS;
    let runs = [(whole(&low, 1), E), (whole(&high, 1), at)];
    let curve = curve_of(MEMORY_UNIT, &runs, at);
    let new = curve.at(0).expect("a curve");
    assert_eq!(new.values(), points(20, mib(300)).as_slice());
    let older = curve.at(10_000).expect("both runs reach 10 s");
    assert_eq!(older.values(), points(10, mib(300)).as_slice());
    let compared = curve.at_ended0(0).expect("a curve");
    assert_eq!(compared.values(), new.values());
}

/// Asserts a CPU curve of runs of different lengths is still the mean of the runs still running
/// at each point: of a 10 s run at one core and a 30 s run at two, a new job is charged 1,500 m
/// for 10 s, then 2,000 m. Catches the memory reading applied to CPU (2,000 m from the start).
#[test]
fn a_cpu_point_is_the_mean_of_the_runs_still_running_there() {
    let (short, long) = (vec![16u32; 10], vec![32u32; 30]);
    let runs = [(whole(&short, 1), E), (whole(&long, 1), E)];
    let new = curve_of(CPU_UNIT, &runs, E).at(0).expect("a curve");
    let mut want = points(10, 1_500);
    want.extend(points(20, 2_000));
    assert_eq!(new.values(), want.as_slice());
}

/// Asserts a CPU point weighs the runs still running there alike when none of them has a weight:
/// of a fresh 5 s run at three cores and two stale runs of 10 s at one core and 30 s at two, too
/// old to weigh, a new job is charged 3,000 m for 5 s (the fresh run alone), then the stale runs'
/// plain mean, 1,500 m, to 10 s, then 2,000 m. Catches a CPU mean divided by no weight.
#[test]
fn a_cpu_point_weighs_the_runs_still_running_there_alike_when_none_has_a_weight() {
    let (fresh, short, long) = (vec![48u32; 5], vec![16u32; 10], vec![32u32; 30]);
    let late = 33 * HALF_LIFE_MS;
    let runs = [
        (whole(&short, 1), 0),
        (whole(&long, 1), 1),
        (whole(&fresh, 1), late),
    ];
    let new = curve_of(CPU_UNIT, &runs, late).at(0).expect("a curve");
    let mut want = points(5, 3_000);
    want.extend(points(5, 1_500));
    want.extend(points(20, 2_000));
    assert_eq!(new.values(), want.as_slice());
}
