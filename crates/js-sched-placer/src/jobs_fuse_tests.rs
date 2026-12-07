//! Placement of a job that asks for the FUSE device alone (the capability `fuse-device`, as a
//! submit records it): kept apart from `jobs_tests.rs`, which is near its line limit, over the
//! same rig.

use super::*;

/// Catches: a job that asks for the FUSE device alone placed on a host whose agent does not
/// report `fuse-device`, including one that reports only the capability mode (`fuse-jobs` and
/// `fuse-uring`), which would start it where no device is given. Of `a`, which reports the
/// capability mode, and `b`, which reports `fuse-device`, the job is placed on `b`, and a plain
/// job still goes anywhere; when neither host reports the key, or one reports another value,
/// the job stays queued.
#[test]
fn a_fuse_device_job_is_placed_only_on_a_host_that_reports_the_key() {
    let asking = |spec: &mut JobSpec| {
        let caps = &mut spec.constraints.capabilities;
        caps.insert("fuse-device".to_owned(), "true".to_owned());
    };
    let rig = Rig::reporting([
        &[("fuse-jobs", "true"), ("fuse-uring", "true")],
        &[("fuse-device", "true")],
    ]);
    let id = share_with(&rig, "device", asking);
    assert_eq!(placed_on(&rig, &id), Some(host("b")));
    let plain = share_with(&rig, "plain", |_| {});
    assert!(placed_on(&rig, &plain).is_some());

    let rig = Rig::reporting([&[("fuse-jobs", "true")], &[("fuse-device", "false")]]);
    let id = share_with(&rig, "device", asking);
    assert_eq!(placed_on(&rig, &id), None);
    assert_eq!(read(&rig, &id).state, JobState::Queued);
}
