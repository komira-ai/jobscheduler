//! The waits of placed jobs by their class: `js_queue_wait_release_seconds` and
//! `js_queue_wait_pr_check_seconds`, through the recorder and the placer's pass sink.

use std::sync::atomic::Ordering;
use std::time::Duration;

use js_jobs::JobClass;

use crate::metrics::*;

/// Asserts that the pass sink passes a placement on to the recorder whether the pass tells its
/// class or not: told without one, the wait counts in the whole family only; told as release,
/// in the whole family and release's. Catches a pass sink that drops either kind of call, or the
/// class.
#[test]
fn the_pass_sink_passes_each_placement_on_with_its_class() {
    use js_sched_placer::engine::jobs::PassMetrics;
    let recorder = Recorder::default();
    let sink = PassSink::new(&recorder);
    sink.job_placed(Duration::from_secs(3));
    sink.job_placed_as(Duration::from_secs(3), JobClass::Release);
    let counts = (
        recorder.queue_wait.read().1,
        recorder.class_waits.release.read().1,
        recorder.class_waits.pr_check.read().1,
    );
    assert_eq!(counts, (2, 1, 0));
}

/// Asserts that a placed job's wait counts in `js_queue_wait_seconds` whatever its class, and in
/// the family of its class only: release in `js_queue_wait_release_seconds`, pr-check in
/// `js_queue_wait_pr_check_seconds`, the default class and the class target in neither. Catches a
/// wait counted in the wrong class's family, or a default-class or target-class job counted as
/// one of them.
#[test]
fn a_placed_jobs_wait_counts_in_the_family_of_its_class_only() {
    let recorder = Recorder::default();
    let counts = |recorder: &Recorder| {
        (
            recorder.queue_wait.read().1,
            recorder.class_waits.release.read().1,
            recorder.class_waits.pr_check.read().1,
        )
    };
    recorder.job_placed_as(Duration::from_secs(2), JobClass::Default);
    assert_eq!(counts(&recorder), (1, 0, 0));
    recorder.job_placed_as(Duration::from_secs(2), JobClass::Release);
    assert_eq!(counts(&recorder), (2, 1, 0));
    recorder.job_placed_as(Duration::from_secs(2), JobClass::PrCheck);
    assert_eq!(counts(&recorder), (3, 1, 1));
    recorder.job_placed_as(Duration::from_secs(2), JobClass::Target);
    assert_eq!(counts(&recorder), (4, 1, 1));
    assert_eq!(recorder.placed.load(Ordering::Relaxed), 4);
}
