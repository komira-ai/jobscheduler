//! The flat CPU figure a curve host charges a class with no run: [`Summary::curve_cpu_millis`].

use super::*;

/// Asserts the figure is the median of the runs' means as sampled: three runs of 10 m, 11 m and
/// 13 m read 11 m (the stored booking rounds up to 250 m), a class with heavy peaks reads its
/// median and not its peaks, and a class with no CPU sample reads the cold cost, at most the
/// node's CPUs.
#[test]
fn the_flat_cpu_of_a_curve_host_is_the_median_of_the_run_means_unrounded() {
    let b = Bounds::default();
    let mut summary = Summary::new(Basis::Cgroup, DAY);
    assert_eq!(summary.curve_cpu_millis(&b), COLD_CPU_MILLIS);
    let small = Bounds {
        node_cpu_millis: 1_000,
        ..Bounds::default()
    };
    assert_eq!(summary.curve_cpu_millis(&small), 1_000);
    for par in [13, 10, 11] {
        summary.observe(&busy(par, Some(0)), DAY, &b);
    }
    assert_eq!(summary.curve_cpu_millis(&b), 11);
    assert_eq!(
        summary.cpu(&b),
        CPU_MIN_MILLIS,
        "the stored booking keeps its step"
    );

    let mut peaky = Summary::new(Basis::Cgroup, DAY);
    let run = Run {
        cpu_peak_millis: Some(40_000),
        ..busy(1_000, Some(0))
    };
    for _ in 0..32 {
        peaky.observe(&run, DAY, &b);
    }
    assert_eq!(peaky.curve_cpu_millis(&b), 1_000);
    assert_eq!(
        peaky.cpu(&b),
        40_000,
        "the stored booking books the 90th percentile of peaks"
    );
}

/// Asserts a key's flat CPU on a curve host is read from the first fresh level that holds a CPU
/// sample, unrounded: none without a sample, its own level first (700 m), then the shared level
/// for a key it has not seen (the median of 700 m and 1300 m, 700 m), and none once stale.
#[test]
fn the_flat_cpu_of_a_key_comes_from_its_first_fresh_level_with_a_cpu_sample() {
    let mut s = Summaries::default();
    let (k, other, unseen) = (linux(1), linux(2), linux(3));
    let bounds = Bounds::default();
    assert_eq!(s.curve_cpu_millis(&k, DAY, &bounds), None);
    feed(&mut s, &k, &success(GIB), 1);
    assert_eq!(
        s.curve_cpu_millis(&k, DAY, &bounds),
        None,
        "a run with no CPU time"
    );
    feed(&mut s, &k, &busy(1300, Some(0)), 1);
    feed(&mut s, &other, &busy(700, Some(0)), 1);
    assert_eq!(s.curve_cpu_millis(&other, DAY, &bounds), Some(700));
    assert_eq!(s.curve_cpu_millis(&unseen, DAY, &bounds), Some(700));
    let lone = key(Basis::Cgroup, None);
    let mut t = Summaries::default();
    feed(&mut t, &lone, &busy(700, Some(0)), 1);
    assert_eq!(t.curve_cpu_millis(&lone, DAY, &bounds), Some(700));
    let late = Day(DAY.0 + STALE_DAYS + 1);
    assert_eq!(t.curve_cpu_millis(&lone, late, &bounds), None);
}
