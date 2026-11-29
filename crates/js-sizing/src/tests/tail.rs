//! The heavy-tail CPU rule: a key whose recent peaks are far above the median of its means
//! books the cover of its bursts, `m * (1 + 1.645 * sqrt((p - m) / node))` for the median mean
//! `m` and the median peak `p`, held to the 90th percentile of its peaks; every other key
//! books the median as before.

use super::*;

/// A quiet run that averaged `mean` millicores and peaked at `peak` (`None`: no peak).
fn peaked(mean: u64, peak: Option<u32>) -> Run {
    Run {
        cpu_peak_millis: peak,
        ..busy(mean, Some(0))
    }
}

/// The CPU `Summaries::cpu` books for `k` on [`DAY`] under the default bounds.
fn booked(s: &Summaries, k: &Key) -> u32 {
    s.cpu(k, DAY, &Bounds::default()).unwrap()
}

/// The default bounds with a node of `node_cpu_millis` millicores.
fn node_of(node_cpu_millis: u32) -> Bounds {
    Bounds {
        node_cpu_millis,
        ..Bounds::default()
    }
}

/// The CPU booked for a key of five runs that averaged `mean` and peaked at `peak`, on `node`.
fn five_runs(mean: u64, peak: u32, node: u32) -> u32 {
    let k = linux(1);
    let b = node_of(node);
    let mut s = Summaries::default();
    for _ in 0..5 {
        s.observe(&k, &peaked(mean, Some(peak)), DAY, &b);
    }
    s.cpu(&k, DAY, &b).unwrap()
}

/// Rule: a key with a heavy tail books the cover of its bursts, above its median and under
/// its 90th percentile. Ten compiles that averaged 2.75 cores and peaked at 16 to 70 cores
/// (median peak 18,000 m, the 5th of ten; 90th percentile 52,000 m, the 9th) on a 64-core
/// node: gap 15,250 m, root = isqrt(15250e6 / 64000) = 488, extra = 2750 * 1645 * 488 / 1e6 =
/// 2207, so 4957 m, booked 5000 m. The median of their means is 2.75 cores. Catches a key that
/// keeps booking its median while its runs burst over it, and one booked at its 90th
/// percentile peak (52,000 m), which fills a host with a fraction of the runs it holds.
#[test]
fn a_key_with_a_heavy_tail_books_the_cover_of_its_bursts() {
    let mut s = Summaries::default();
    let k = linux(1);
    let peaks = [
        16_000, 16_000, 16_000, 17_000, 18_000, 20_000, 30_000, 40_000, 52_000, 70_000,
    ];
    for peak in peaks {
        s.observe(&k, &peaked(2750, Some(peak)), DAY, &Bounds::default());
    }
    assert_eq!(booked(&s, &k), 5000);
    assert_eq!(cpu_estimate_of(&s, &k), 5000, "the estimate agrees");
    let mut means_only = Summaries::default();
    feed(&mut means_only, &k, &peaked(2750, None), 10);
    assert_eq!(booked(&means_only, &k), 2750, "the same runs without peaks");
}

/// Rule: a farm-shaped Mojo compile books its cover. Nine compiles that averaged 3250 m and
/// peaked at 20,000 to 25,000 m (median peak 22,000 m, 90th percentile 25,000 m) on an
/// 88-core node: gap 18,750 m, root = isqrt(18750e6 / 88000) = 461, extra = 3250 * 1645 *
/// 461 / 1e6 = 2464, so 5714 m, booked 5750 m. The median rule booked 3250 m, and the rule
/// before the cover booked the 90th percentile peak, 25,000 m. Catches a heavy-tail key booked
/// at its median (a host full of them runs over its cores) or at its peak (a host that holds
/// a quarter of the runs it could).
#[test]
fn a_farm_shaped_compile_books_its_cover_not_its_median_or_its_peak() {
    let k = linux(1);
    let b = node_of(88_000);
    let mut s = Summaries::default();
    let peaks = [
        20_000, 21_000, 21_000, 22_000, 22_000, 22_000, 23_000, 24_000, 25_000,
    ];
    for peak in peaks {
        s.observe(&k, &peaked(3250, Some(peak)), DAY, &b);
    }
    assert_eq!(s.cpu(&k, DAY, &b), Some(5750));
    let mut means_only = Summaries::default();
    feed(&mut means_only, &k, &peaked(3250, None), 9);
    assert_eq!(means_only.cpu(&k, DAY, &b), Some(3250), "the median rule");
}

/// Rule: the cover is held to the 90th percentile of the peaks. Five runs that averaged
/// 4000 m and peaked at 8100 m on a 9000 m node: gap 4100 m, root = isqrt(4100e6 / 9000) =
/// 674, extra = 4000 * 1645 * 674 / 1e6 = 4434, so the cover is 8434 m (8500 m rounded),
/// above the 8100 m percentile: the key books 8100 m rounded, 8250 m. Catches a cover that
/// books more than the peaks of the runs it covers.
#[test]
fn the_cover_is_held_to_the_90th_percentile_of_the_peaks() {
    assert_eq!(five_runs(4000, 8100, 9000), 8250);
}

/// Rule: the cover grows with the gap to the peak and shrinks with a larger host. On a
/// 64-core node a mean of 1000 m with a peak of 10,000 m books 1750 m (root = isqrt(9000e6 /
/// 64000) = 375, extra = 616, so 1616 m) and with a peak of 30,000 m books 2250 m (root = 673,
/// extra = 1107, so 2107 m). With the 30,000 m peak on a 16-core node it books 3250 m (root =
/// isqrt(29000e6 / 16000) = 1346, extra = 2214, so 3214 m). Catches a cover that ignores the
/// peak, or the size of the host.
#[test]
fn the_cover_grows_with_the_gap_and_shrinks_with_the_host() {
    assert_eq!(five_runs(1000, 10_000, 64_000), 1750);
    assert_eq!(five_runs(1000, 30_000, 64_000), 2250);
    assert_eq!(five_runs(1000, 30_000, 16_000), 3250);
}

fn cpu_estimate_of(s: &Summaries, k: &Key) -> u32 {
    estimate(s, k).unwrap().cpu_millis
}

/// Rule: a key whose peaks stay within twice its median books its median, exactly as a key
/// with no peaks. Catches a small steady job booked at its burst.
#[test]
fn a_key_whose_peaks_stay_near_its_mean_books_its_median_unchanged() {
    let k = linux(1);
    let mut with_peaks = Summaries::default();
    let mut without = Summaries::default();
    for (i, mean) in [400u64, 500, 600, 450, 520, 480, 700, 300]
        .into_iter()
        .enumerate()
    {
        let peak = u32::try_from(mean + 250 - i as u64).unwrap();
        with_peaks.observe(&k, &peaked(mean, Some(peak)), DAY, &Bounds::default());
        without.observe(&k, &peaked(mean, None), DAY, &Bounds::default());
    }
    assert_eq!(booked(&with_peaks, &k), 500);
    assert_eq!(booked(&with_peaks, &k), booked(&without, &k));
}

/// Rule: the tail must be over twice the median booking: a 90th percentile of exactly
/// twice it books the median, one millicore more books the cover. Five runs of 1000 m with a
/// peak of 2001 m: gap 1001 m, root = isqrt(1001e6 / 64000) = 125, extra = 205, so 1205 m,
/// booked 1250 m. Catches an off-by-one at the ratio.
#[test]
fn the_tail_must_be_over_twice_the_median_booking() {
    let k = linux(1);
    let at = |peak: u32| {
        let mut s = Summaries::default();
        feed(&mut s, &k, &peaked(1000, Some(peak)), 5);
        booked(&s, &k)
    };
    assert_eq!(at(2000), 1000);
    assert_eq!(at(2001), 1250);
}

/// Rule: the tail is judged only once five of the last 32 samples carry a peak; runs with
/// no peak, or a peak of 0, do not count. The fifth peak of 40,000 m over means of 1000 m:
/// gap 39,000 m, root = isqrt(39000e6 / 64000) = 780, extra = 1283, so 2283 m, booked 2500 m.
/// Catches one burst run lifting a key, and a run with no peak measured taken as a peak of 0
/// (which would lower the percentile).
#[test]
fn the_tail_needs_five_runs_with_a_peak() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &peaked(1000, Some(40_000)), TAIL_MIN_PEAKS - 1);
    feed(&mut s, &k, &peaked(1000, None), 3);
    feed(&mut s, &k, &peaked(1000, Some(0)), 3);
    assert_eq!(booked(&s, &k), 1000, "four peaks are not a tail");
    feed(&mut s, &k, &peaked(1000, Some(40_000)), 1);
    assert_eq!(booked(&s, &k), 2500, "the fifth is");
}

/// Rule: the tail is of the last 32 samples: a key whose bursts stop books its median again
/// once 32 runs without a burst have replaced them. Eight runs of 1000 m peaking at 30,000 m
/// book 2250 m (root = isqrt(29000e6 / 64000) = 673, extra = 1107, so 2107 m). With 28 quiet
/// runs peaking at 1200 m after them, four bursts of the last 32 are still the 90th
/// percentile, so the key is a tail whose median peak is 1200 m: root = isqrt(200e6 / 64000)
/// = 55, extra = 90, so 1090 m, booked 1250 m. Four more quiet runs leave no burst: 1000 m.
/// Catches a tail that never ages out.
#[test]
fn a_tail_that_stops_ages_out_after_32_runs() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &peaked(1000, Some(30_000)), 8);
    assert_eq!(booked(&s, &k), 2250);
    feed(&mut s, &k, &peaked(1000, Some(1200)), 28);
    assert_eq!(
        booked(&s, &k),
        1250,
        "four bursts of 32 are the 90th percentile, the median peak is 1200"
    );
    feed(&mut s, &k, &peaked(1000, Some(1200)), 4);
    assert_eq!(booked(&s, &k), 1000);
}

/// Rule: a heavy tail books at most the node's CPUs: a peak of `u32::MAX` covers far above a
/// 64-core node. Catches a cover that overflows or escapes the clamp.
#[test]
fn a_tail_books_at_most_the_node() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &peaked(1000, Some(u32::MAX)), 5);
    assert_eq!(booked(&s, &k), Bounds::default().node_cpu_millis);
}

/// Rule: a pressured or held run enters (with its peak) only when its mean is above the
/// median of the key's means, not above its tail booking; otherwise its peak is dropped
/// with it. Five runs of 1000 m peaking at 30,000 m and one held run of 3000 m with the same
/// peak: the median mean stays 1000 m, the median peak 30,000 m, so the key books 2250 m
/// (root = 673, extra = 1107). Catches a pressured run's peak lifting a key whose mean it did
/// not raise, and a tail booking that stops every pressured mean from raising the median.
#[test]
fn a_pressured_run_enters_with_its_peak_only_above_the_median_mean() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &peaked(1000, Some(1500)), 5);
    let low = Run {
        cpu_peak_millis: Some(60_000),
        ..busy(900, Some(500))
    };
    for _ in 0..5 {
        assert_eq!(
            s.observe(&k, &low, DAY, &Bounds::default()).cpu,
            CpuSample::Dropped
        );
    }
    assert_eq!(booked(&s, &k), 1000);
    let mut tailed = Summaries::default();
    feed(&mut tailed, &k, &peaked(1000, Some(30_000)), 5);
    let high = Run {
        cpu_peak_millis: Some(30_000),
        cpu_held: true,
        ..busy(3000, Some(0))
    };
    let seen = tailed.observe(&k, &high, DAY, &Bounds::default());
    assert_eq!(
        seen.cpu,
        CpuSample::Raised,
        "above the median, below the tail"
    );
    assert_eq!(booked(&tailed, &k), 2250);
}

/// Rule: a run with a peak but no CPU time is no CPU sample: the sample is the mean.
#[test]
fn a_peak_without_cpu_time_is_no_sample() {
    let mut s = Summaries::default();
    let k = linux(1);
    let seen = s.observe(&k, &peaked(0, Some(24_000)), DAY, &Bounds::default());
    assert_eq!(seen.cpu, CpuSample::Skipped);
    assert_eq!(s.cpu(&k, DAY, &Bounds::default()), None);
}

/// Rule 3.5: the peaks survive storage, and a version 2 record (before peaks were kept)
/// still decodes, with no peak, so its key books the median of its means. Six runs of 1000 m
/// peaking at 30,000 m book 2250 m (root = 673, extra = 1107) after a round trip, and 1000 m
/// as a version 2 record. Catches a record of an older version that no longer decodes, or
/// that decodes to a tail.
#[test]
fn peaks_survive_storage_and_a_version_2_record_books_its_median() {
    let k = linux(1);
    let mut s = Summaries::default();
    feed(&mut s, &k, &peaked(1000, Some(30_000)), 6);
    let summary = s.get(&k).unwrap().clone();
    let bounds = Bounds::default();
    assert_eq!(
        Summary::decode(&summary.encode()).unwrap().cpu(&bounds),
        2250
    );
    let bytes = summary.encode();
    let mut v2 = bytes[..bytes.len() - 8 - 4 * 32].to_vec();
    v2[0] = 2;
    let sum = crate::codec::checksum(&v2);
    v2.extend_from_slice(&sum.to_le_bytes());
    let old = Summary::decode(&v2).expect("version 2 decodes");
    assert_eq!(old.cpu(&bounds), 1000);
    assert_eq!(old.life_minutes(), summary.life_minutes());
}
