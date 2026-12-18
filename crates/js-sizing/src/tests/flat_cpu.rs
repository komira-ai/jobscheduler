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
