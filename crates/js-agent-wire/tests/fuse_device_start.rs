//! The `fuse_device` of a job start on the wire: absent for false, `true` for a job that is
//! given the FUSE device alone. The field is additive: a start without it reads as it did, a
//! start with false encodes as it did, and a start that also asks for `fuse` or runs on the
//! host cannot ask for it.

mod common;

use common::expect;
use js_agent_wire::{BookedResources, Isolation, JobStartSpec, Rule, refusal};
use serde_json::{Value, json};

const IMAGE: &str =
    "ubuntu:24.04@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// A job start with its required fields, `isolation`, `fuse` and `fuse_device`.
fn start(isolation: Isolation, fuse: bool, fuse_device: bool) -> JobStartSpec {
    JobStartSpec {
        vm_outputs: Vec::new(),
        egress_class: None,
        principal: None,
        job_id: "job-1".into(),
        allocation_id: "alloc-1".into(),
        image: IMAGE.into(),
        command: vec!["make".into()],
        run: None,
        os: None,
        arch: None,
        env: Default::default(),
        files: Vec::new(),
        booked: BookedResources {
            cpu_millis: 4000,
            memory_bytes: 8 << 30,
            disk_bytes: None,
            gpu_indices: Vec::new(),
            open_files: None,
        },
        wall_ms: 60_000,
        network: Default::default(),
        ports: Vec::new(),
        log_sink: None,
        kind: Default::default(),
        isolation,
        fuse,
        fuse_device,
        layers: Vec::new(),
        mounts: Vec::new(),
        host_ports: Vec::new(),
        placed_at_ms: None,
        xcode: None,
        sizing: None,
    }
}

/// The encoding of a start of a server that predates the field.
fn old_body() -> Value {
    json!({
        "job_id": "job-1",
        "allocation_id": "alloc-1",
        "image": IMAGE,
        "command": ["make"],
        "booked": { "cpu_millis": 4000, "memory_bytes": 8u64 << 30 },
        "wall_ms": 60_000
    })
}

/// Asserts that a start with `fuse_device` encodes `"fuse_device": true` beside the old body
/// and no `fuse` key, decodes back to itself and validates. Catches the field encoded under
/// another name, or as the capability mode's `fuse`.
#[test]
fn a_device_only_start_encodes_the_key_and_reads_back() {
    let mut body = old_body();
    body["fuse_device"] = json!(true);
    let spec = start(Isolation::Contained, false, true);
    assert_eq!(serde_json::to_value(&spec).unwrap(), body);
    let back: JobStartSpec = serde_json::from_value(body).unwrap();
    assert_eq!(back, spec);
    assert!(back.fuse_device);
    assert!(!back.fuse);
    assert_eq!(back.validate(), Ok(()));
}

/// Asserts that a start without `fuse_device` encodes with no such key, exactly the old body,
/// and that a start of a server that predates the field (and one with an explicit `false`)
/// decodes with it false and validates. Catches a start of every job changed on the wire by a
/// field it does not use.
#[test]
fn a_start_without_fuse_device_is_the_old_start() {
    let spec = start(Isolation::Contained, false, false);
    let body = serde_json::to_value(&spec).unwrap();
    assert_eq!(body, old_body());
    assert!(
        !serde_json::to_string(&spec)
            .unwrap()
            .contains("fuse_device")
    );
    let old: JobStartSpec = serde_json::from_value(old_body()).unwrap();
    assert!(!old.fuse_device);
    assert_eq!(old, spec);
    assert_eq!(old.validate(), Ok(()));
    let mut explicit = old_body();
    explicit["fuse_device"] = json!(false);
    let explicit: JobStartSpec = serde_json::from_value(explicit).unwrap();
    assert_eq!(explicit, old);
}

/// Asserts that a host start with `fuse_device`, and a contained start that asks for both
/// modes, are refused with field `fuse_device`, rule `Inconsistent` and the `invalid-job` code,
/// and that a host start without either validates. Catches a host job given a device it
/// already has the host's own of, and a start whose mode is ambiguous.
#[test]
fn fuse_device_is_not_allowed_on_the_host_or_with_fuse() {
    let host = start(Isolation::Host, false, true).validate().unwrap_err();
    expect(
        host,
        "fuse_device",
        Rule::Inconsistent,
        refusal::INVALID_JOB,
    );
    let both = start(Isolation::Contained, true, true)
        .validate()
        .unwrap_err();
    expect(
        both,
        "fuse_device",
        Rule::Inconsistent,
        refusal::INVALID_JOB,
    );
    assert_eq!(start(Isolation::Host, false, false).validate(), Ok(()));
    assert_eq!(start(Isolation::Contained, true, false).validate(), Ok(()));
}
