//! A class's curve for CPU and memory ([`ClassCurve`]): what a job of a given age is predicted to
//! use at each offset ahead of it, from the kept runs that lasted that long, a run that had ended
//! counting 0.

use super::*;

/// When the runs of these tests end, and when every profile is read: each run weighs the same.
const E: u64 = 10 * HALF_LIFE_MS;

/// A series of `points` of one second whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// `secs` seconds as the parts `(seconds, value)` in order.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, value)| std::iter::repeat_n(value, secs))
        .collect()
}

/// The profile and spans that learned each `(points, n)` as `n` clean runs ending at `E`, in
/// order, in `unit`; the spans learn the runs only when `spans` is set.
fn class(unit: Unit, runs: &[(&Vec<u32>, usize)], spans: bool) -> (Profile, TailSpans) {
    let mut profile = Profile::new(unit);
    let mut tail = TailSpans::new(unit.combine);
    for &(points, n) in runs {
        for _ in 0..n {
            profile.check_and_learn(pts(points), E, true);
            if spans {
                tail.learn(pts(points), E);
            }
        }
    }
    (profile, tail)
}

fn memory_curve(runs: &[(&Vec<u32>, usize)]) -> ClassCurve {
    let (profile, spans) = class(MEMORY_UNIT, runs, true);
    ClassCurve::of((&profile, &spans), E).unwrap()
}

fn cpu_curve(runs: &[(&Vec<u32>, usize)]) -> ClassCurve {
    let (profile, spans) = class(CPU_UNIT, runs, true);
    ClassCurve::of((&profile, &spans), E).unwrap()
}

/// `mib` MiB in bytes.
fn mib(mib: u64) -> u64 {
    mib * MIB
}

/// Asserts that a job is charged by the runs that reached its age and that an ended run counts 0:
/// of a run of 10 s at 1000 MiB and a run of 20 s at 3000 MiB, a new job is charged their mean,
/// 2000 MiB, to 10 s and then the long run's 3000 MiB over two (1500 MiB); a job of 4 s is charged
/// the same shifted by its age; a job of 12 s, past the short run, is charged the long run's
/// 3000 MiB to its end; a job as old as the long run has an empty row, and one older outlived both.
#[test]
fn a_job_is_charged_the_mean_of_the_runs_that_reached_its_age_an_ended_run_counting_0() {
    let short = series(&[(10, 1_000)]);
    let long = series(&[(20, 3_000)]);
    let curve = memory_curve(&[(&short, 1), (&long, 1)]);
    let both = [vec![mib(2_000); 5], vec![mib(1_500); 5]].concat();
    assert_eq!(curve.ahead(0), Some(both));
    let shifted = [vec![mib(2_000); 3], vec![mib(1_500); 5]].concat();
    assert_eq!(curve.ahead(4_000), Some(shifted));
    assert_eq!(curve.ahead(12_000), Some(vec![mib(3_000); 4]));
    assert_eq!(curve.ahead(20_000), Some(Vec::new()));
    assert_eq!(curve.ahead(20_001), None);
    assert_eq!(curve.end_ms(0), 20_000);
    assert_eq!(curve.end_ms(4_000), 16_000);
    assert_eq!(curve.end_ms(12_000), 8_000);
    assert_eq!(curve.end_ms(20_000), 0);
    assert_eq!(
        curve.end_ms(20_001),
        0,
        "a job that outlived every run ends nowhere"
    );
}

/// Asserts a job that outlived every run gets no curve and an empty profile gets none: a class
/// of one run of 10 s has `None` for a job of 10.001 s, and a profile that kept no run has no
/// curve.
#[test]
fn a_job_that_outlived_every_run_has_no_curve() {
    let run = series(&[(10, 1_000)]);
    let curve = memory_curve(&[(&run, 1)]);
    assert_eq!(curve.ahead(10_000), Some(Vec::new()));
    assert_eq!(curve.ahead(10_001), None);
    assert_eq!(curve.ahead_survivors(10_001), None);
    assert_eq!(
        ClassCurve::of((&Profile::new(CPU_UNIT), &TailSpans::new(Combine::Mean)), E),
        None
    );
}

/// Asserts the mixed class: nine runs of 10 s at 1000 MiB and one of 30 s at 11 000 MiB. A new
/// job is charged the weighted mean, 2000 MiB, while the short runs run and the long run's
/// share, 1100 MiB, after them; a job older than the short runs is charged the long run's 11 000
/// MiB to the end of its run, not the mean the short ones pulled down.
#[test]
fn a_young_job_of_a_mixed_class_is_charged_the_mean_and_an_older_job_the_long_run() {
    let short = series(&[(10, 1_000)]);
    let long = series(&[(30, 11_000)]);
    let curve = memory_curve(&[(&short, 9), (&long, 1)]);
    let young = [vec![mib(2_000); 5], vec![mib(1_100); 10]].concat();
    assert_eq!(curve.ahead(0), Some(young));
    assert_eq!(curve.ahead(12_000), Some(vec![mib(11_000); 9]));
}

/// Asserts that a burst is read where it happens: three runs of 20 minutes at 2 cores with a
/// burst of 8 cores from minute 15 to 16. The row has the 64 slots of 2 s at 2000 m, then a span
/// of 32 s each: 2000 m up to the span from 864 s, 7250 m in the span from 896 s (the burst starts
/// at 900 s, so 28 of its 32 seconds are 8 cores: (4 x 2 + 28 x 8) / 32 cores), 8000 m in the one
/// from 928 s, 2000 m after the burst, and it ends with the span that holds the runs' last second
/// (1216 s), of which the runs lasted 16 s: 1000 m.
#[test]
fn a_burst_at_minute_15_of_a_20_minute_cpu_class_shows_at_minute_15() {
    let run = series(&[(900, 32), (60, 128), (240, 32)]);
    let curve = cpu_curve(&[(&run, 3)]);
    let row = curve.ahead(0).unwrap();
    assert_eq!(row.len(), 98);
    assert!(row[..88].iter().all(|m| *m == 2_000));
    assert_eq!(&row[88..91], &[7_250, 8_000, 2_000]);
    assert!(row[91..97].iter().all(|m| *m == 2_000));
    assert_eq!(row[97], 1_000);
    assert_eq!(curve.end_ms(0), 1_216_000);
    // A job of 10 minutes sees the burst 300 s ahead: the offset slots from 288 s to 352 s are
    // the first to reach it, mixing the span before the burst, the one it begins in and the
    // one it fills, by the milliseconds each covers: 5937.5 m (half up: 5938), 7812.5 m (7813).
    let later = curve.ahead(600_000).unwrap();
    assert_eq!(later.len(), 79);
    assert_eq!(&later[67..73], &[2_000, 2_000, 5_938, 7_813, 3_500, 2_000]);
}

/// Asserts that nothing is floored or stepped: a class of six runs of 20 s, one at 1/16 core and
/// five idle, reads 10 m (1000 / 16 / 6 = 10.4, to nearest) and not 250 m; a run of one sixteenth
/// reads 63 m (62.5, half up); two runs of 1/16 core and 0 read 31 m.
#[test]
fn a_cpu_class_of_10_millicores_reads_10_millicores_to_the_nearest_with_no_floor() {
    let idle = vec![0; 20];
    let busy = vec![1; 20];
    assert_eq!(
        cpu_curve(&[(&idle, 5), (&busy, 1)]).ahead(0).unwrap(),
        vec![10; 10]
    );
    assert_eq!(cpu_curve(&[(&busy, 1)]).ahead(0).unwrap(), vec![63; 10]);
    assert_eq!(
        cpu_curve(&[(&idle, 1), (&busy, 1)]).ahead(0).unwrap(),
        vec![31; 10]
    );
}

/// Asserts that memory keeps the most within a slot and CPU the mean weighted by overlap: a run of
/// 6 s with its two-second slots at 100, 300 and 100 MiB (CPU 16, 48 and 16 sixteenths). A job 1 s
/// old is charged, at its first offset slot (ages 1 s to 3 s), the larger of 100 and 300 MiB, and
/// for CPU their mean 32 sixteenths = 2000 m; at its second (3 s to 5 s) the same; at its third
/// (5 s to 7 s, of which the last second is past the run's end) memory the larger of 100 MiB and
/// 0, and CPU 1 s of 16 sixteenths over 2 s: 500 m.
#[test]
fn memory_keeps_the_most_within_a_slot_and_cpu_the_overlap_weighted_mean() {
    let memory = series(&[(2, 100), (2, 300), (2, 100)]);
    let cpu = series(&[(2, 16), (2, 48), (2, 16)]);
    assert_eq!(
        memory_curve(&[(&memory, 1)]).ahead(1_000),
        Some(vec![mib(300), mib(300), mib(100)])
    );
    assert_eq!(
        cpu_curve(&[(&cpu, 1)]).ahead(1_000),
        Some(vec![2_000, 2_000, 500])
    );
}

/// Asserts a run past 24 hours: a run of 25 hours at 500 MiB is taken to have ended at 24 hours,
/// so a new job is charged 500 MiB over all 2760 slots of the layout and ends at 86 400 s; a job
/// of 24 hours has an empty row and an older one outlived the run.
#[test]
fn a_run_past_24_hours_is_taken_to_have_ended_at_24_hours() {
    let run = vec![500; 90_000];
    let curve = memory_curve(&[(&run, 1)]);
    assert_eq!(curve.ahead(0), Some(vec![mib(500); MAX_SLOTS]));
    assert_eq!(curve.end_ms(0), 86_400_000);
    assert_eq!(curve.ahead(86_400_000), Some(Vec::new()));
    assert_eq!(curve.ahead(86_400_001), None);
}

/// Asserts that runs all too old to weigh weigh alike, and that a run that weighs outweighs one
/// that does not: two runs of 10 s (1000 MiB) and 20 s (3000 MiB) read 60 half-lives after they
/// ended read as their plain mean; of an old run at 1000 MiB and a fresh one at 3000 MiB, the fresh
/// one alone is read.
#[test]
fn runs_too_old_to_weigh_weigh_alike_and_a_weighty_run_outweighs_them() {
    let short = series(&[(10, 1_000)]);
    let long = series(&[(20, 3_000)]);
    let now = 60 * HALF_LIFE_MS;
    let mut profile = Profile::new(MEMORY_UNIT);
    let mut spans = TailSpans::default();
    for (points, ended) in [(&short, 0), (&long, 0)] {
        profile.check_and_learn(pts(points), ended, true);
        spans.learn(pts(points), ended);
    }
    let curve = ClassCurve::of((&profile, &spans), now).unwrap();
    assert_eq!(
        curve.ahead(0),
        Some([vec![mib(2_000); 5], vec![mib(1_500); 5]].concat())
    );
    let mut profile = Profile::new(MEMORY_UNIT);
    let mut spans = TailSpans::default();
    profile.check_and_learn(pts(&short), 0, true);
    spans.learn(pts(&short), 0);
    profile.check_and_learn(pts(&long), now, true);
    spans.learn(pts(&long), now);
    let curve = ClassCurve::of((&profile, &spans), now).unwrap();
    assert_eq!(curve.ahead(0), Some(vec![mib(3_000); 10]));
}

/// Asserts the fallback for a run the spans do not hold: a class of one run of 700 s (1000 MiB to
/// 200 s, 10 000 for 100 s, then 2000) read without spans charges its peak after 128 s in each of
/// the 18 spans it reached, and 1000 MiB over its start slots; a CPU run of 20 minutes with a
/// burst from 900 s read without spans charges the mean of its seconds after 128 s, 37.37
/// sixteenths (40 064 / 1072), 2336 m (2335.8), in each of its 34 spans, not the 37 whole
/// sixteenths, 2313 m.
#[test]
fn a_run_the_spans_do_not_hold_is_charged_its_peak_or_its_mean_after_128_s_in_each_span() {
    let early = series(&[(200, 1_000), (100, 10_000), (400, 2_000)]);
    let (profile, spans) = class(MEMORY_UNIT, &[(&early, 1)], false);
    assert!(spans.is_empty());
    let row = ClassCurve::of((&profile, &spans), E)
        .unwrap()
        .ahead(0)
        .unwrap();
    assert_eq!(row.len(), 82);
    assert!(row[..64].iter().all(|m| *m == mib(1_000)));
    assert!(row[64..].iter().all(|m| *m == mib(10_000)));
    let burst = series(&[(900, 32), (60, 128), (240, 32)]);
    let (profile, spans) = class(CPU_UNIT, &[(&burst, 1)], false);
    let row = ClassCurve::of((&profile, &spans), E)
        .unwrap()
        .ahead(0)
        .unwrap();
    assert_eq!(row.len(), 98);
    assert!(row[..64].iter().all(|m| *m == 2_000));
    assert!(row[64..].iter().all(|m| *m == 2_336));
}

/// Asserts the survivor-mean reading that only measures: of a run of 10 s at 1000 MiB and one of
/// 20 s at 3000 MiB, the figure of each slot is the mean over the runs that reached it, so a new
/// job is read 2000 MiB over 10 s and 3000 MiB over the next 10 s, not 1500 MiB; for CPU
/// the same classes read 2000 m and 3000 m, where the exact mean reads 2000 m and 1500 m.
#[test]
fn the_survivor_mean_leaves_out_the_runs_that_had_ended() {
    let short = series(&[(10, 1_000)]);
    let long = series(&[(20, 3_000)]);
    let curve = memory_curve(&[(&short, 1), (&long, 1)]);
    let row = curve.ahead_survivors(0).unwrap();
    assert_eq!(row, [vec![mib(2_000); 5], vec![mib(3_000); 5]].concat());
    let (cpu_short, cpu_long) = (series(&[(10, 16)]), series(&[(20, 48)]));
    let cpu = cpu_curve(&[(&cpu_short, 1), (&cpu_long, 1)]);
    assert_eq!(
        cpu.ahead_survivors(0).unwrap(),
        [vec![2_000; 5], vec![3_000; 5]].concat()
    );
    assert_eq!(
        cpu.ahead(0).unwrap(),
        [vec![2_000; 5], vec![1_500; 5]].concat()
    );
}

/// Asserts a CPU figure is not rounded to whole sixteenths of a core before the row is read: a run
/// of 600 s that is 1/16 core in one second of each six and idle in the others reads about 10 m in
/// every span after 128 s (5 of the 32 seconds of the first span: 9.75 m, 10 m), where a mean
/// rounded to a whole sixteenth would read 0 and the slots would not be tested.
#[test]
fn a_cpu_class_that_is_a_little_busy_after_128_s_reads_a_little_not_0() {
    let run: Vec<u32> = (0..600).map(|second| u32::from(second % 6 == 0)).collect();
    let row = cpu_curve(&[(&run, 1)]).ahead(0).unwrap();
    assert_eq!(row[64], 10);
    assert!(row[64..].iter().all(|m| (8..=12).contains(m)), "{row:?}");
}

/// Asserts a run that ended inside a span counts only the seconds it lasted: a CPU run of 129 s
/// that was 8 cores in its last second reads 250 m (8 cores for 1 s of the span's 32 s) in the
/// span from 128 s, not 8000 m.
#[test]
fn a_cpu_run_that_ended_inside_a_span_counts_only_the_seconds_it_lasted() {
    let run = series(&[(128, 0), (1, 128)]);
    let row = cpu_curve(&[(&run, 1)]).ahead(0).unwrap();
    assert_eq!(row.len(), 65);
    assert!(row[..64].iter().all(|m| *m == 0));
    assert_eq!(row[64], 250);
}

/// Asserts spans made for the other resource are not read: a CPU class given the spans of a run
/// kept as the most (memory's) reads the same row as one with no spans, its mean after 128 s in
/// each span (2336 m), and a memory class given CPU's spans reads its peak after 128 s.
#[test]
fn spans_of_the_other_combine_are_not_read() {
    let burst = series(&[(900, 32), (60, 128), (240, 32)]);
    let (cpu, _) = class(CPU_UNIT, &[(&burst, 1)], false);
    let mut most = TailSpans::default();
    most.learn(pts(&burst), E);
    let row = ClassCurve::of((&cpu, &most), E).unwrap().ahead(0).unwrap();
    assert!(row[64..].iter().all(|m| *m == 2_336));
    let early = series(&[(200, 1_000), (100, 10_000), (400, 2_000)]);
    let (memory, _) = class(MEMORY_UNIT, &[(&early, 1)], false);
    let mut mean = TailSpans::new(Combine::Mean);
    mean.learn(pts(&early), E);
    let row = ClassCurve::of((&memory, &mean), E)
        .unwrap()
        .ahead(0)
        .unwrap();
    assert!(row[64..].iter().all(|m| *m == mib(10_000)));
}
