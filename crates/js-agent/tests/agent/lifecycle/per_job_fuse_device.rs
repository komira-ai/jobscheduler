//! The device-only FUSE start: an agent gives a job `/dev/fuse` alone only where it reported
//! `fuse-device`, and refuses the start, creating nothing, everywhere else.

use js_agent_wire::Isolation;

use super::per_job::{job_start, start};
use super::{Harness, Options, names};

/// Proves a job start with `fuse_device` on an agent that did not report `fuse-device` creates
/// nothing (no container, no booking, no taint) and is refused `fuse-device-not-allowed`, even
/// on an agent that reported `fuse-jobs` (the capability mode is not the device alone); and
/// that the same start on an agent that reported `fuse-device` reaches the runtime with
/// `fuse_device` set and `fuse` not, as a contained job, while a plain start reaches it with
/// neither. Catches an agent that gives a job the device on the server's word alone, one that
/// takes the capability mode's consent for the device-only mode, and a `fuse_device` dropped
/// (or turned into `fuse`) before the runtime.
#[test]
fn a_device_only_start_is_refused_without_the_agents_consent() {
    let device_start = |job_id: &str| {
        let mut spec = start(job_id);
        spec.fuse_device = true;
        job_start(spec)
    };
    let mut refused = Harness::with(
        "job-fuse-device-refused",
        Options {
            allow_fuse_jobs: true,
            ..Options::default()
        },
    );
    let events = refused.apply(vec![device_start("j1")]);
    assert_eq!(names(&events), ["refused j1 fuse-device-not-allowed"]);
    assert_eq!(refused.life.free().cpu_millis, 4000);
    assert!(refused.fake.created().is_empty());
    assert!(!refused.life.is_tainted());

    let mut allowed = Harness::with(
        "job-fuse-device-allowed",
        Options {
            allow_fuse_device: true,
            ..Options::default()
        },
    );
    let events = allowed.apply(vec![device_start("j1"), job_start(start("j2"))]);
    assert_eq!(names(&events), ["started j1", "started j2"]);
    assert!(!allowed.life.is_tainted());
    let created: Vec<(String, bool, bool, Isolation)> = allowed
        .fake
        .created()
        .iter()
        .map(|run| (run.run_id.clone(), run.fuse_device, run.fuse, run.isolation))
        .collect();
    assert_eq!(
        created,
        [
            ("j1".to_owned(), true, false, Isolation::Contained),
            ("j2".to_owned(), false, false, Isolation::Contained),
        ]
    );
}
