//! How a start follows from the capability `fuse-device` of a job (it asked for the FUSE device
//! alone): its start carries `fuse_device`, never `fuse`.

use js_caps::{FLAG_SET, FUSE_DEVICE, FUSE_JOBS};

use super::*;

/// A job that holds `fuse-device` starts with `fuse_device` set and `fuse` clear, and its start
/// validates as the agent checks it; a job without the key starts with neither, and so does a
/// job that holds only the capability mode's key `fuse-jobs` (which the job API never
/// records). Catches the request dropped between the tables and the wire (the job would run
/// without `/dev/fuse`), the device-only request sent as the capability mode, and a device
/// given to every job.
#[test]
fn a_job_that_asked_for_the_device_alone_starts_with_fuse_device_and_never_fuse() {
    let (mut job, allocation) = records();
    job.spec
        .constraints
        .capabilities
        .insert(FUSE_DEVICE.to_owned(), FLAG_SET.to_owned());
    let start = build(&job, &allocation, &allow_list()).unwrap();
    assert!(start.fuse_device);
    assert!(!start.fuse);
    assert_eq!(start.isolation, Isolation::Contained);
    assert_eq!(start.validate(), Ok(()));
    let wire = serde_json::to_value(&start).unwrap();
    assert_eq!(wire["fuse_device"], true);
    assert!(wire.get("fuse").is_none());

    let (plain, allocation) = records();
    let start = build(&plain, &allocation, &allow_list()).unwrap();
    assert!(!start.fuse_device);
    assert!(!start.fuse);

    let (mut other, allocation) = records();
    other
        .spec
        .constraints
        .capabilities
        .insert(FUSE_JOBS.to_owned(), FLAG_SET.to_owned());
    let start = build(&other, &allocation, &allow_list()).unwrap();
    assert!(!start.fuse_device);
    assert!(!start.fuse);
}
