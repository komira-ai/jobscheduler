//! A class a server kept before it kept the runs' series: its curve is converted from the profile's
//! own record of each kept run ([`RunCurves::completed`]), and replaced run by run as new runs are
//! learned with their series.

use super::*;

/// When the runs of these tests end, and when every class is read.
const E: u64 = 10 * HALF_LIFE_MS;

/// A series of one-second `points` whose run lasts exactly its points.
fn secs(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// `n` seconds at `value`, in order, for each `(n, value)`.
fn parts(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(n, value)| std::iter::repeat_n(value, n))
        .collect()
}

/// A profile in `unit` that learned each series as ended at `ended`, and the memory tail spans
/// learned beside it.
fn profile_of(unit: Unit, runs: &[(&[u32], u64)]) -> (Profile, TailSpans) {
    let (mut profile, mut spans) = (Profile::new(unit), TailSpans::default());
    for (points, ended) in runs {
        assert!(profile.check_and_learn(secs(points), *ended, true).learned);
        spans.learn(secs(points), *ended);
    }
    (profile, spans)
}

/// `mib` MiB in bytes.
fn mib(mib: u64) -> u64 {
    mib * MIB
}

/// Asserts a memory run the profile kept with its tail spans is converted to points of 2 s then
/// folded by maximum to 4 s: a 300 s run of 100 MiB for 128 s, 300 MiB for 32 s and 200 MiB after
/// reads 100 MiB for 128 s, 300 MiB for the next 32 s, 200 MiB to its end at 300 s, at the period
/// 4 s its length makes, with no series kept. Catches an old row that loses its run's shape after
/// 128 s, or reads it past its end.
#[test]
fn a_memory_class_with_no_series_is_read_from_its_start_slots_and_its_tail_spans() {
    let run = parts(&[(128, 100), (32, 300), (140, 200)]);
    let (profile, spans) = profile_of(MEMORY_UNIT, &[(&run, E)]);
    let curve = ClassCurve::of(&profile, &RunCurves::default(), &spans, E).expect("a curve");
    assert_eq!(curve.period_secs(), 4);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.period_ms(), 4_000);
    let expected: Vec<u64> = (0..75)
        .map(|k| match k {
            0..32 => mib(100),
            32..40 => mib(300),
            _ => mib(200),
        })
        .collect();
    assert_eq!(job.values(), expected.as_slice());
    assert_eq!(job.end_ms(), 300_000);
}

/// Asserts a memory run with no tail spans is converted with its peak after 128 s over every point
/// it reached past 128 s, and a run whose spans are shorter than it holds its last span to its end.
/// Catches an old row read without its peak after 128 s.
#[test]
fn a_memory_run_with_no_tail_spans_holds_its_tail_peak_over_its_tail() {
    let run = parts(&[(128, 100), (32, 300), (140, 200)]);
    let (profile, _) = profile_of(MEMORY_UNIT, &[(&run, E)]);
    let curve = ClassCurve::of(&profile, &RunCurves::default(), &TailSpans::default(), E);
    let job = curve.expect("a curve").at(0).expect("a curve");
    assert_eq!(job.value_at(127_999), mib(100));
    assert_eq!(job.value_at(128_000), mib(300));
    assert_eq!(job.value_at(299_999), mib(300), "its peak, to its end");
    let short = {
        let mut spans = TailSpans::default();
        spans.learn(secs(&parts(&[(128, 1), (32, 250)])), E);
        spans
    };
    let curve = ClassCurve::of(&profile, &RunCurves::default(), &short, E);
    let job = curve.expect("a curve").at(0).expect("a curve");
    assert_eq!(job.value_at(128_000), mib(250));
    assert_eq!(
        job.value_at(299_999),
        mib(250),
        "the last span held to the end"
    );
}

/// Asserts a CPU run the profile kept is converted with its mean after 128 s (rounded half up to a
/// sixteenth) held over its tail: 128 s at 1 core, then 32 s at 2 cores and 140 s at 1 core have a
/// mean of (32 x 32 + 140 x 16) / 172 = 18.98, 19 sixteenths, which is 1187.5 m, 1188 m after 128
/// s. Catches an old CPU row read as flat, or without its tail.
#[test]
fn a_cpu_class_with_no_series_holds_its_mean_after_128_s_over_its_tail() {
    let run = parts(&[(128, 16), (32, 32), (140, 16)]);
    let (profile, spans) = profile_of(CPU_UNIT, &[(&run, E)]);
    let curve = ClassCurve::of(&profile, &RunCurves::default(), &spans, E).expect("a curve");
    assert_eq!(curve.period_secs(), 4);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.value_at(0), 1_000);
    assert_eq!(job.value_at(127_999), 1_000);
    assert_eq!(job.value_at(128_000), 1_188);
    assert_eq!(job.value_at(299_999), 1_188);
    assert_eq!(job.end_ms(), 300_000);
}

/// Asserts a run of under 128 s keeps its 2 s slots as points of 2 s, its last slot covering only
/// the second the run lived: a CPU run of 5 s at 4 sixteenths for 4 s and 12 for the last second
/// has period 2 s, 250 m, 250 m and the last 750 m. Catches an old row stretched to a whole slot.
#[test]
fn a_short_old_run_keeps_its_slots_and_its_partial_last_slot() {
    let run = parts(&[(4, 4), (1, 12)]);
    let (profile, spans) = profile_of(CPU_UNIT, &[(&run, E)]);
    let curve = ClassCurve::of(&profile, &RunCurves::default(), &spans, E).expect("a curve");
    assert_eq!(curve.period_secs(), 2);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.values(), &[250, 250, 750]);
    assert_eq!(job.period_ms(), 2_000);
    assert_eq!(job.end_ms(), 6_000);
    assert!(curve.at(5_001).is_none(), "outlived the 5 s run");
    let last = curve.at(5_000).expect("exactly as old as the run");
    assert_eq!(last.values(), &[750], "the run's last point, 1 s into it");
    assert_eq!(last.into_first_ms(), 1_000);
}

/// Asserts a run a series is kept for is read from the series, a run with none from the profile's
/// record, side by side, each by the end time it ended at: of two runs ended together and one
/// series kept for that time, the first run reads it (300 MiB for its 6 s) and the second is
/// converted from the profile (200 MiB, alone once the first has ended), so a series is read for
/// one run only. A series kept for
/// a run the profile no longer keeps is not read and completing drops it. Catches a series matched
/// to the wrong run, or one run's series read for two.
#[test]
fn a_kept_series_is_read_for_its_own_run_and_the_others_are_converted() {
    let (short, long) = (vec![100u32; 6], vec![200u32; 40]);
    let (profile, spans) = profile_of(MEMORY_UNIT, &[(&short, E), (&long, E)]);
    let mut curves = RunCurves::default();
    let own = RunSeries {
        granularity_secs: 2,
        points: &[300, 300, 300],
        run_usec: 6_000_000,
    };
    assert!(curves.learn(own, E));
    let curve = ClassCurve::of(&profile, &curves, &spans, E).expect("a curve");
    let job = curve.at(0).expect("a curve");
    // The first run ended at E reads its series (300 MiB), the second is converted (200 MiB).
    assert_eq!(job.value_at(0), mib(250));
    assert_eq!(
        job.value_at(6_000),
        mib(200),
        "the 6 s run ended: the 40 s run alone"
    );
    assert_eq!(job.end_ms(), 40_000);
    // A series kept for a run the profile no longer keeps is not read, and completed drops it.
    let mut stale = RunCurves::default();
    assert!(stale.learn(own, E + 1));
    let completed = stale.completed(&profile, &spans);
    assert_eq!(
        completed.len(),
        2,
        "one series for each run the profile keeps"
    );
    let again = curves.completed(&profile, &spans);
    assert_eq!(
        again,
        again.completed(&profile, &spans),
        "completing is stable"
    );
    assert_eq!(
        ClassCurve::of(&profile, &completed, &spans, E),
        ClassCurve::of(&profile, &RunCurves::default(), &spans, E),
        "a stale series changes nothing"
    );
}

/// Asserts two series kept for runs that ended together are taken in the order they were learned,
/// each by one run: a class of a 6 s and a 40 s run ended together, with series of 300 MiB for 6 s
/// and 400 MiB for 40 s, reads 400 MiB at the start (the largest of the 40 s run alone, 400 MiB,
/// and the mean of the two, 350 MiB: the runs that go on weigh in first), then the 40 s run's 400
/// MiB alone (the 6 s run ended) and the curve ends at 40 s. Catches the second run reading the
/// first's series (300 MiB for both runs, or 350 MiB at the start with the series swapped).
#[test]
fn two_series_of_runs_that_ended_together_are_read_each_for_one_run_in_learning_order() {
    let (short, long) = (vec![100u32; 6], vec![200u32; 40]);
    let (profile, spans) = profile_of(MEMORY_UNIT, &[(&short, E), (&long, E)]);
    let mut curves = RunCurves::default();
    let (first, second) = ([300u32; 3], [400u32; 20]);
    for (points, run_usec) in [(&first[..], 6_000_000), (&second[..], 40_000_000)] {
        let series = RunSeries {
            granularity_secs: 2,
            points,
            run_usec,
        };
        assert!(curves.learn(series, E));
    }
    let job = ClassCurve::of(&profile, &curves, &spans, E)
        .expect("a curve")
        .at(0)
        .expect("a curve");
    assert_eq!(job.value_at(0), mib(400));
    assert_eq!(job.value_at(6_000), mib(400));
    assert_eq!(job.end_ms(), 40_000);
}

/// Asserts a run of more than 256 s converts to at most 128 points by folding pairs, as the agent
/// does: a 1000 s run of one value reads 1000 s at a 8 s period. Catches an old row that would
/// need more points than a class keeps.
#[test]
fn a_long_old_run_is_folded_to_128_points() {
    let run = vec![64u32; 1_000];
    let (profile, spans) = profile_of(MEMORY_UNIT, &[(&run, E)]);
    let curve = ClassCurve::of(&profile, &RunCurves::default(), &spans, E).expect("a curve");
    assert_eq!(curve.period_secs(), 8);
    let job = curve.at(0).expect("a curve");
    assert_eq!(job.values().len(), 125);
    assert_eq!(job.value_at(999_999), mib(64));
    assert_eq!(job.end_ms(), 1_000_000);
}
