//! How a start follows from a job that runs in a VM (`spec.vm`): its kind, its image, what it
//! books, and the hosts it is sent to.

use js_agent_wire::StartKind;
use js_jobs::VmJob;
use js_types::VmImage;

use super::*;

/// The guest image the VM jobs of these tests name.
fn guest() -> VmImage {
    VmImage::of("linux-base", &"c".repeat(64)).unwrap()
}

/// A placed job that runs in a VM from [`guest`], with no container image.
fn vm_records() -> (JobRecord, AllocationRecord) {
    let (mut job, allocation) = records();
    job.spec.image = None;
    job.spec.vm = Some(VmJob {
        image: guest(),
        outputs: Vec::new(),
    });
    (job, allocation)
}

/// The start of `job` for `allocation` to `host-a`, whose agent reports the guest images
/// `reported` and neither `layered-rootfs` nor `vm-mounts`.
fn build_vm(
    job: &JobRecord,
    allocation: &AllocationRecord,
    reported: &[VmImage],
) -> Result<js_agent_wire::JobStartSpec, Unsendable> {
    build_vm_on(job, allocation, reported, (false, false))
}

/// The start of `job` for `allocation` to `host-a`, whose agent reports the guest images
/// `reported`, and `layered-rootfs` and `vm-mounts` as `(layered_rootfs, vm_mounts)` say.
fn build_vm_on(
    job: &JobRecord,
    allocation: &AllocationRecord,
    reported: &[VmImage],
    (layered_rootfs, vm_mounts): (bool, bool),
) -> Result<js_agent_wire::JobStartSpec, Unsendable> {
    let host = HostId::new("host-a").unwrap();
    start_of(
        job,
        allocation,
        &BeatContext {
            host: &host,
            ceiling: &allow_list(),
            host_jobs: false,
            shape: None,
            os: None,
            logs: None,
            polls_dispatch: false,
            metrics: &NoMetrics,
            layered_rootfs,
            vm_mounts,
            mount_providers: &[],
            xcodes: &[],
            vm_images: reported,
            classes: StartClasses::none(),
            limits: crate::job_expiry::JobLimits::DEFAULT,
        },
    )
}

/// A VM job's start is `kind: vm` whose image is the job's guest image, with the allocation's
/// booking as booked (CPU millis and the whole memory, which the agent rounds and splits), and it
/// validates as the agent checks it; a host that lists the same digest under another name
/// takes it. Catches a VM job started as an action, the image lost or replaced by the empty
/// container image, and a booking rewritten on the way.
#[test]
fn a_vm_job_starts_as_kind_vm_with_its_guest_image_and_its_booking() {
    let (job, allocation) = vm_records();
    let held = [VmImage::of("renamed", &"c".repeat(64)).unwrap()];
    let start = build_vm(&job, &allocation, &held).unwrap();
    assert_eq!(start.kind, StartKind::Vm);
    assert_eq!(start.image, guest().as_str());
    assert!(start.layers.is_empty());
    assert_eq!(start.booked.cpu_millis, 1500);
    assert_eq!(start.booked.memory_bytes, 1 << 30);
    assert_eq!(start.validate(), Ok(()));
    assert_eq!(start.require_pinned(), Ok(()));
    let wire = serde_json::to_value(&start).unwrap();
    assert_eq!(wire["kind"], "vm");
    assert_eq!(wire["image"], guest().as_str());
}

/// A VM job's declared outputs are its start's `vm_outputs`, in its order, and the start
/// validates as the agent checks it; a VM job that declares none sends no key. Catches outputs
/// the server records but never sends, which the agent would then never copy.
#[test]
fn a_vm_jobs_outputs_are_sent_in_its_start() {
    let (mut job, allocation) = vm_records();
    let held = [guest()];
    let none = build_vm(&job, &allocation, &held).unwrap();
    assert!(none.vm_outputs.is_empty());
    assert!(
        serde_json::to_value(&none)
            .unwrap()
            .get("vm_outputs")
            .is_none()
    );
    let outputs = vec!["/work/out/b".to_owned(), "/work/out/a".to_owned()];
    job.spec.vm = Some(VmJob {
        image: guest(),
        outputs: outputs.clone(),
    });
    let start = build_vm(&job, &allocation, &held).unwrap();
    assert_eq!(start.vm_outputs, outputs);
    assert_eq!(start.validate(), Ok(()));
}

/// A VM job is not sent to a host that reports no guest image, or only one of another digest,
/// with the text the log and the start timeout show. Catches a VM start sent to an agent that
/// would run it as an action (an agent without the VM backend) or refuse it for the image.
#[test]
fn a_vm_job_is_not_sent_to_a_host_that_does_not_report_its_image() {
    let (job, allocation) = vm_records();
    let refused = Err(Unsendable::VmNotReported(guest().to_string()));
    assert_eq!(build_vm(&job, &allocation, &[]), refused);
    let other = [VmImage::of("linux-base", &"d".repeat(64)).unwrap()];
    assert_eq!(build_vm(&job, &allocation, &other), refused);
    assert_eq!(
        Unsendable::VmNotReported(guest().to_string()).to_string(),
        format!(
            "the job requires the VM image {} and the host does not report it",
            guest()
        )
    );
}

/// A container job's start stays `kind: action`: the wire has no `kind` key and the image is the
/// job's container image, whether or not the host reports guest images. Catches the kind sent
/// on every start (an older agent would fail to read it) and a container image replaced by a
/// guest image.
#[test]
fn a_container_job_starts_as_an_action_with_no_kind_on_the_wire() {
    let (job, allocation) = records();
    for held in [Vec::new(), vec![guest()]] {
        let start = build_vm(&job, &allocation, &held).unwrap();
        assert_eq!(start.kind, StartKind::Action);
        assert_eq!(start.image, image());
        let wire = serde_json::to_value(&start).unwrap();
        assert!(wire.get("kind").is_none());
    }
}

/// A VM job with a `READ_ONLY` mount and its put mount is sent only to a host whose agent
/// reported `vm-mounts`, whether or not it reported `layered-rootfs`, and its start carries
/// the mounts as given; with neither key, or `layered-rootfs` alone, it is
/// [`Unsendable::VmMountsNotReported`], with the text the log and the start timeout show. A VM
/// job without mounts needs neither key, and a container job's mounts still need
/// `layered-rootfs` and not `vm-mounts`. Catches a VM job's mounts sent to an agent that cannot
/// make them in its guest, and a container runtime's layered root taken for it.
#[test]
fn a_vm_job_with_mounts_is_sent_only_to_a_host_that_reports_vm_mounts() {
    let (mut job, allocation) = vm_records();
    let mut put = mount_of("/srv/put", "/work/out");
    put.mode = MountMode::ReadWrite;
    job.spec.mounts = vec![mount_of("/srv/tree", "/work/src"), put];
    let held = [guest()];
    for reports in [(false, false), (true, false)] {
        let refused = build_vm_on(&job, &allocation, &held, reports);
        assert_eq!(refused, Err(Unsendable::VmMountsNotReported), "{reports:?}");
    }
    for reports in [(false, true), (true, true)] {
        let start = build_vm_on(&job, &allocation, &held, reports).unwrap();
        assert_eq!(start.kind, StartKind::Vm, "{reports:?}");
        assert_eq!(start.mounts, job.spec.mounts, "{reports:?}");
        assert!(start.layers.is_empty(), "{reports:?}");
    }
    assert_eq!(
        Unsendable::VmMountsNotReported.to_string(),
        "the job runs in a VM with mounts and the host does not report vm-mounts"
    );
    let (plain, _) = vm_records();
    assert!(build_vm_on(&plain, &allocation, &held, (false, false)).is_ok());
    let (mut container, allocation) = records();
    container.spec.mounts = vec![mount_of("/srv/tree", "/work/src")];
    let refused = build_vm_on(&container, &allocation, &[], (false, true));
    assert_eq!(refused, Err(Unsendable::RootfsNotReported));
    assert!(build_vm_on(&container, &allocation, &[], (true, false)).is_ok());
}
