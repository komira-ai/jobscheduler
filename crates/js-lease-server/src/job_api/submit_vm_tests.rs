//! `SubmitJob` of a job that runs in a VM (`JobSpec.runtime`, `JobSpec.vm`), over both
//! transports through the mounted handler: what the tables record, what the answer shows, and
//! what a resubmit with another image is.

use super::*;
use crate::job_api::submit::Refused;

/// The guest image reference of the digest made of `digit`.
fn guest(digit: &str) -> String {
    format!("guest@sha256:{}", digit.repeat(64))
}

/// The job `id` as a VM job of the image `image` copying out `/out/a`: no host image.
fn vm_job(id: &str, image: &str) -> v1::JobSpec {
    v1::JobSpec {
        image: String::new(),
        runtime: v1::Runtime::Vm.into(),
        vm: Some(v1::VmSpec {
            image: image.to_owned(),
            outputs: vec!["/out/a".to_owned()],
        }),
        ..wire(id)
    }
}

/// Asserts that a VM job is answered over gRPC and over JSON with runtime `vm`, its image and
/// its outputs, and no host image, and is recorded with its `VmJob` (the image and the outputs),
/// and that a job of the host's own runtime is answered with runtime unspecified and no `vm`.
/// Catches a `vm` dropped on its way into the record or out of it, and a runtime shown for a
/// job that is not a VM job.
#[tokio::test]
async fn a_vm_job_is_recorded_and_answered_with_its_runtime_and_vm() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    for (at, via) in Via::BOTH.into_iter().enumerate() {
        let named = format!("vm-{at}");
        let job = writes
            .submit(via, &vm_job(&named, &guest("c")))
            .await
            .unwrap();
        let shown = job.spec.unwrap();
        assert_eq!(shown.runtime, i32::from(v1::Runtime::Vm), "{via:?}");
        let vm = v1::VmSpec {
            image: guest("c"),
            outputs: vec!["/out/a".to_owned()],
        };
        assert_eq!(shown.vm, Some(vm), "{via:?}");
        assert_eq!(shown.image, "", "{via:?}");
        let stored = writes.jobs.get_job(&id(&named)).unwrap().unwrap();
        let held = stored.spec.vm.unwrap();
        assert_eq!(held.image.as_str(), guest("c"), "{via:?}");
        assert_eq!(held.outputs, ["/out/a"], "{via:?}");
        assert_eq!(stored.spec.image, None, "{via:?}");
    }
    for via in Via::BOTH {
        let named = format!("plain-{via:?}").to_lowercase();
        let job = writes.submit(via, &wire(&named)).await.unwrap();
        let shown = job.spec.unwrap();
        assert_eq!(
            shown.runtime,
            i32::from(v1::Runtime::Unspecified),
            "{via:?}"
        );
        assert_eq!(shown.vm, None, "{via:?}");
        let stored = writes.jobs.get_job(&id(&named)).unwrap().unwrap();
        assert_eq!(stored.spec.vm, None, "{via:?}");
    }
}

/// Asserts that a VM job whose `vm` is missing, whose image is no reference or whose outputs
/// are one too many is refused over both transports naming the field, and records nothing.
/// Catches a VM job admitted by one transport only, and a refusal that records a row.
#[tokio::test]
async fn an_invalid_vm_job_is_refused_over_both_transports_and_records_nothing() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let too_many = v1::JobSpec {
        vm: Some(v1::VmSpec {
            image: guest("c"),
            outputs: (0..65).map(|at| format!("/out/{at}")).collect(),
        }),
        ..vm_job("many", &guest("c"))
    };
    let cases = [
        (
            "no vm",
            v1::JobSpec {
                vm: None,
                ..vm_job("none", &guest("c"))
            },
            "spec.vm",
        ),
        ("bad image", vm_job("bad", "guest:latest"), "spec.vm.image"),
        ("65 outputs", too_many, "spec.vm.outputs"),
    ];
    for (what, spec, field) in cases {
        let status = writes.submit_grpc(&spec).await.unwrap_err();
        assert_eq!(status.code(), Code::InvalidArgument, "{what}");
        assert_eq!(status.message(), format!("field: {field}"), "{what}");
        let (http, body) = writes.submit(Via::Json, &spec).await.unwrap_err();
        assert_eq!(
            (http, body["field"].clone()),
            (StatusCode::BAD_REQUEST, json!(field)),
            "{what}"
        );
    }
    assert_eq!(rows(&writes.jobs), 0);
}

/// Asserts that the same id resubmitted with another image (another digest) is refused
/// `job-id-conflict` over both transports and leaves the stored job as it was, that the same
/// id as a job of the host's own runtime is the same conflict, and that the identical VM job
/// resubmitted is answered with the same id. Catches the VM left out of the comparison of a
/// resubmit, which would answer a job on another image than the one asked for.
#[tokio::test]
async fn a_resubmit_with_another_image_is_a_conflict() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    writes
        .submit(Via::Grpc, &vm_job("same", &guest("c")))
        .await
        .unwrap();
    let before = writes.jobs.get_job(&id("same")).unwrap();
    for other in [vm_job("same", &guest("d")), wire("same")] {
        for via in Via::BOTH {
            let answer = writes.submit(via, &other).await.unwrap_err();
            assert_eq!(answer, refusal(RefusalCode::JobIdConflict), "{via:?}");
        }
    }
    assert_eq!(writes.jobs.get_job(&id("same")).unwrap(), before);
    let again = writes
        .submit(Via::Json, &vm_job("same", &guest("c")))
        .await
        .unwrap();
    assert_eq!(again.id, "same");
    assert_eq!(rows(&writes.jobs), 1);
}

/// The VM job `id` of [`vm_job`] with a provider's tree as a `READ_ONLY` mount and a put
/// directory as its `READ_WRITE` mount, copying out `/work/out/pack`.
fn mounted_vm_job(id: &str) -> v1::JobSpec {
    let tree = v1::Mount {
        source: Some(v1::mount::Source::Provider(v1::ProviderSource {
            provider: "tierstore".to_owned(),
            r#ref: "tree-1".to_owned(),
        })),
        target: "/work/src".to_owned(),
        ..v1::Mount::default()
    };
    let put = v1::Mount {
        source: Some(v1::mount::Source::HostPath("/srv/put".to_owned())),
        target: "/work/out".to_owned(),
        mode: v1::MountMode::ReadWrite.into(),
        ..v1::Mount::default()
    };
    v1::JobSpec {
        mounts: vec![tree, put],
        vm: Some(v1::VmSpec {
            image: guest("c"),
            outputs: vec!["/work/out/pack".to_owned()],
        }),
        ..vm_job(id, &guest("c"))
    }
}

/// Asserts admission of a VM job with mounts over the registry's hosts, each of which reports
/// two VM slots and the job's guest image: while no host reports
/// `vm-mounts` as `true` (one reports nothing, one `false`, one only `layered-rootfs` and the
/// provider) it is refused `no-capable-host` over both transports and nothing is recorded,
/// while the same VM job without mounts is admitted; once a host reports `vm-mounts` and the
/// provider it is recorded as queued, its mounts kept and `vm-mounts=true` among its
/// capabilities, not `layered-rootfs`. Catches a VM job with mounts queued where no host can
/// make them, and one refused where a host can.
#[tokio::test]
async fn a_vm_job_with_mounts_is_admitted_only_when_a_host_reports_vm_mounts() {
    let mut rig = clocked_rig("submit_vm_mounts", false, NEVER);
    let writes = served(&rig).await;
    let refused = (
        StatusCode::UNPROCESSABLE_ENTITY,
        json!({ "error": "no-capable-host" }),
    );
    let host = |value: Option<&str>, layered: bool| {
        let mut capabilities = json!({
            "per-job": "true",
            "arch": "x86_64",
            "mount-provider.tierstore": "true",
            "vm.slots": "2",
            "vm.image": guest("c"),
        });
        if let Some(value) = value {
            capabilities["vm-mounts"] = json!(value);
        }
        if layered {
            capabilities["layered-rootfs"] = json!("true");
        }
        capabilities
    };
    rig.register_with("host-a", host(None, false));
    rig.register_with("host-b", host(Some("false"), false));
    rig.register_with("host-c", host(None, true));
    for via in Via::BOTH {
        let answer = writes.submit(via, &mounted_vm_job("vm-m")).await;
        assert_eq!(answer.unwrap_err(), refused, "{via:?}");
    }
    assert_eq!(rows(&rig.jobs), 0);
    let plain = writes
        .submit(Via::Json, &vm_job("vm-p", &guest("c")))
        .await
        .unwrap();
    assert_eq!(plain.state(), v1::JobState::Queued);
    rig.register_with("host-d", host(Some("true"), false));
    for (at, via) in Via::BOTH.into_iter().enumerate() {
        let named = format!("vm-m{at}");
        let made = writes.submit(via, &mounted_vm_job(&named)).await.unwrap();
        assert_eq!(made.state(), v1::JobState::Queued, "{via:?}");
        let stored = writes.jobs.get_job(&id(&named)).unwrap().unwrap();
        assert_eq!(stored.spec.mounts.len(), 2, "{via:?}");
        let capabilities = &stored.spec.constraints.capabilities;
        assert_eq!(
            capabilities.get("vm-mounts").map(String::as_str),
            Some("true")
        );
        assert!(!capabilities.contains_key("layered-rootfs"), "{via:?}");
    }
    assert_eq!(rows(&rig.jobs), 3);
}

/// Asserts admission of a VM job over the registry's hosts by its guest image: while no host
/// reports an image of its digest (one reports another image, one the image with no VM slot)
/// it is refused `no-capable-host` over both transports, the gRPC detail naming the digest and
/// not the image's name, and nothing is recorded; a job of the host's own runtime is admitted
/// meanwhile; once a host reports a VM slot and an image of that digest under another name, the
/// job is recorded as queued. Catches a VM job queued where no host holds its image, which
/// would wait until its queue wait ends it, and a refusal that does not say which image is
/// missing.
#[tokio::test]
async fn a_vm_job_is_admitted_only_when_a_host_reports_a_vm_slot_and_its_image() {
    let mut rig = clocked_rig("submit_vm_image", false, NEVER);
    let writes = served(&rig).await;
    let refused = (
        StatusCode::UNPROCESSABLE_ENTITY,
        json!({ "error": "no-capable-host" }),
    );
    let host = |image: &str, slots: Option<&str>| {
        let mut capabilities = json!({
            "per-job": "true",
            "arch": "x86_64",
            "vm.image": image,
        });
        if let Some(slots) = slots {
            capabilities["vm.slots"] = json!(slots);
        }
        capabilities
    };
    rig.register_with("host-a", host(&guest("d"), Some("2")));
    rig.register_with("host-b", host(&guest("c"), None));
    let job = vm_job("vm-i", &guest("c"));
    for via in Via::BOTH {
        let answer = writes.submit(via, &job).await;
        assert_eq!(answer.unwrap_err(), refused, "{via:?}");
    }
    let status = writes.submit_grpc(&job).await.unwrap_err();
    assert_eq!(status.code(), Code::FailedPrecondition);
    assert_eq!(
        status.message(),
        format!(
            "no host and no catalog could ever serve the job: no host reports a VM slot and the \
             guest image sha256:{}",
            "c".repeat(64)
        )
    );
    assert_eq!(rows(&rig.jobs), 0);
    let plain = writes.submit(Via::Json, &wire("plain")).await.unwrap();
    assert_eq!(plain.state(), v1::JobState::Queued);
    let renamed = format!("base@sha256:{}", "c".repeat(64));
    rig.register_with("host-c", host(&renamed, Some("1")));
    for (at, via) in Via::BOTH.into_iter().enumerate() {
        let named = format!("vm-i{at}");
        let made = writes
            .submit(via, &vm_job(&named, &guest("c")))
            .await
            .unwrap();
        assert_eq!(made.state(), v1::JobState::Queued, "{via:?}");
    }
    assert_eq!(rows(&rig.jobs), 3);
}

/// Asserts that a refusal for the reason [`Refused::NoCapableHost`] keeps the detail it always
/// had, over gRPC and as the gateway's body, so only a VM job's missing image changes what a
/// refusal says. Catches the image's sentence added to every refusal.
#[tokio::test]
async fn a_refusal_for_no_capable_host_keeps_its_detail() {
    let (_, writes) = over_fake(Fixed::refusing(Refused::NoCapableHost)).await;
    let status = writes.submit_grpc(&wire("any")).await.unwrap_err();
    assert_eq!(status.code(), Code::FailedPrecondition);
    assert_eq!(
        status.message(),
        "no host and no catalog could ever serve the job"
    );
    let (http, body) = writes.submit(Via::Json, &wire("any")).await.unwrap_err();
    assert_eq!(
        (http, body),
        (
            StatusCode::UNPROCESSABLE_ENTITY,
            json!({ "error": "no-capable-host" })
        )
    );
    assert_eq!(rows(&writes.jobs), 0);
}
