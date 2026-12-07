//! `SubmitJob` of a job that asks for the FUSE device alone (`Constraints.fuse_device`), over
//! both transports through the mounted handler: what the answer shows, what the tables record,
//! and how a job that cannot have the device is refused.

use super::*;

/// The job `id` asking for the FUSE device alone, its isolation `isolation`.
fn asking(id: &str, isolation: v1::Isolation) -> v1::JobSpec {
    v1::JobSpec {
        constraints: Some(v1::Constraints {
            os: "linux".to_owned(),
            isolation: isolation.into(),
            fuse_device: true,
            ..v1::Constraints::default()
        }),
        ..wire(id)
    }
}

/// Asserts that a job submitted with `constraints.fuseDevice` over gRPC and over JSON is
/// answered with the request in its constraints and recorded with the capability
/// `fuse-device=true` alone (what placement and the start read), one row each, and that a job
/// without it is answered without it and records no capability. Catches a request the handler
/// drops on its way into the record or out of it, one recorded under the capability mode's
/// key, and the request shown for a job that did not make it.
#[tokio::test]
async fn a_submitted_fuse_device_is_answered_and_recorded_as_its_capability() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    for (via, named) in [(Via::Grpc, "fuse-g"), (Via::Json, "fuse-j")] {
        let spec = asking(named, v1::Isolation::Unspecified);
        let made = writes.submit(via, &spec).await.unwrap();
        let shown = made.spec.unwrap().constraints.unwrap();
        assert!(shown.fuse_device, "{via:?}");
        let stored = writes.jobs.get_job(&id(named)).unwrap().unwrap();
        assert_eq!(
            stored.spec.constraints.capabilities,
            BTreeMap::from([("fuse-device".to_owned(), "true".to_owned())]),
            "{via:?}"
        );
    }
    let made = writes.submit(Via::Json, &wire("plain-j")).await.unwrap();
    let shown = made.spec.unwrap().constraints.unwrap_or_default();
    assert!(!shown.fuse_device);
    let stored = writes.jobs.get_job(&id("plain-j")).unwrap().unwrap();
    assert!(stored.spec.constraints.capabilities.is_empty());
    assert_eq!(rows(&writes.jobs), 3);
}

/// Asserts that a job that asks for the FUSE device alone with `isolation` `host` is refused
/// over both transports naming `spec.constraints.fuseDevice`, and that nothing is recorded.
/// Catches a host job that reaches the tables with a device request the wire then refuses at
/// every start.
#[tokio::test]
async fn a_host_job_asking_for_fuse_device_is_refused_by_the_handler_naming_its_field() {
    let (_, writes) = over_fake(Fixed::new(true)).await;
    let spec = asking("fuse-host", v1::Isolation::Host);
    let status = writes.submit_grpc(&spec).await.unwrap_err();
    assert_eq!(status.code(), Code::InvalidArgument);
    assert_eq!(status.message(), "field: spec.constraints.fuseDevice");
    let (http, body) = writes.submit(Via::Json, &spec).await.unwrap_err();
    assert_eq!(
        (http, body["field"].clone()),
        (
            StatusCode::BAD_REQUEST,
            json!("spec.constraints.fuseDevice")
        )
    );
    assert_eq!(rows(&writes.jobs), 0);
}
