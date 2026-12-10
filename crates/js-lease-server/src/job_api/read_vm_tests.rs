//! What `GetJob` shows of a VM job (`read/view.rs`): its runtime and its `vm`, read over both
//! transports by the rig of `read_tests.rs`.

use std::collections::BTreeMap;

use js_agent_wire::{JobMount, MountMode, MountSource, Propagation};
use js_jobs::{Constraints, JobSpec, VmJob};
use js_proto::v1;
use js_types::VmImage;

use super::read_tests::{Rig, clock, over_fake, queue, spec};

/// Asserts that a job recorded with a VM shows runtime `vm`, the image's reference and the
/// outputs in the order recorded, and that a job without one shows runtime unspecified and no
/// `vm`. Catches a VM dropped on its way out of the record, a runtime left unspecified for a
/// VM job, and a runtime shown for every job.
#[tokio::test]
async fn get_job_shows_the_runtime_and_vm_of_a_vm_job() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let image = format!("guest@sha256:{}", "c".repeat(64));
    let vm = VmJob {
        image: VmImage::parse(&image).unwrap(),
        outputs: vec!["/out/b".to_owned(), "/out/a".to_owned()],
    };
    queue(
        &rig.jobs,
        "vm-1",
        JobSpec {
            image: None,
            vm: Some(vm),
            ..spec(&[])
        },
    );
    queue(&rig.jobs, "plain-1", spec(&[]));
    let shown = rig
        .get_job("vm-1")
        .await
        .expect("read")
        .spec
        .expect("a spec");
    assert_eq!(shown.runtime, i32::from(v1::Runtime::Vm));
    let expected = v1::VmSpec {
        image,
        outputs: vec!["/out/b".to_owned(), "/out/a".to_owned()],
    };
    assert_eq!(shown.vm, Some(expected));
    let plain = rig
        .get_job("plain-1")
        .await
        .expect("read")
        .spec
        .expect("a spec");
    assert_eq!(plain.runtime, i32::from(v1::Runtime::Unspecified));
    assert_eq!(plain.vm, None);
}

/// Asserts that a VM job recorded with mounts shows them as recorded, explicit, and that the
/// `vm-mounts` capability the submit recorded beside them is shown in no field: its
/// constraints read back as the defaults. Catches a requirement the server adds for itself
/// that leaks into the constraints a client reads, which a resubmit of the shown job would then
/// carry as its own.
#[tokio::test]
async fn the_vm_mounts_capability_of_a_vm_job_is_not_shown() {
    let clock = clock();
    let rig = Rig::over(over_fake(&clock), clock).await;
    let image = format!("guest@sha256:{}", "c".repeat(64));
    let put = JobMount {
        source: MountSource::HostPath {
            path: "/srv/put".to_owned(),
        },
        target: "/work/out".to_owned(),
        mode: MountMode::ReadWrite,
        sub_path: None,
        no_exec: false,
        propagation: Propagation::Private,
    };
    queue(
        &rig.jobs,
        "vm-m",
        JobSpec {
            image: None,
            vm: Some(VmJob {
                image: VmImage::parse(&image).unwrap(),
                outputs: vec!["/work/out/pack".to_owned()],
            }),
            constraints: Constraints {
                capabilities: BTreeMap::from([("vm-mounts".to_owned(), "true".to_owned())]),
                ..Constraints::default()
            },
            mounts: vec![put],
            ..spec(&[])
        },
    );
    let shown = rig
        .get_job("vm-m")
        .await
        .expect("read")
        .spec
        .expect("a spec");
    assert_eq!(shown.constraints, Some(v1::Constraints::default()));
    let expected = v1::Mount {
        source: Some(v1::mount::Source::HostPath("/srv/put".to_owned())),
        target: "/work/out".to_owned(),
        mode: v1::MountMode::ReadWrite.into(),
        propagation: v1::MountPropagation::Private.into(),
        ..v1::Mount::default()
    };
    assert_eq!(shown.mounts, [expected]);
    assert!(!format!("{shown:?}").contains("vm-mounts"));
}
