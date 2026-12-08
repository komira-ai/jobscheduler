//! What `GetJob` shows of a VM job (`read/view.rs`): its runtime and its `vm`, read over both
//! transports by the rig of `read_tests.rs`.

use js_jobs::{JobSpec, VmJob};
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
