//! `SubmitJob` of a job that runs in a VM (`JobSpec.runtime`, `JobSpec.vm`), over both
//! transports through the mounted handler: what the tables record, what the answer shows, and
//! what a resubmit with another image is.

use super::*;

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
