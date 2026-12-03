//! The checks of a whole-host job's layers, mounts and host ports: kept apart from
//! `validate_tests.rs`, which is near its line limit, over the same helpers.

use super::*;

/// Asserts that a whole-host job takes layers and mounts as any job does, recording
/// `layered-rootfs` (and `exec=container` for a layer) so the whole-host pass holds it to the
/// hosts that report them, and that it is refused naming `spec.needs` with a host port, which
/// that pass does not weigh. It catches a benchmark's inputs refused with its whole host, and
/// a whole-host job with a host port taken and left queued until it expires.
#[test]
fn a_whole_host_job_takes_layers_and_mounts_and_no_host_port() {
    let whole = Some(v1::Needs {
        whole_host: true,
        ..v1::Needs::default()
    });
    let layered = valid(|spec| {
        spec.layers = host_layers(1);
        spec.needs = whole.clone();
    });
    assert_eq!(layered.spec.needs, Needs::WholeHost);
    assert_eq!(layered.spec.constraints.exec, Some(ExecMode::Container));
    let caps = &layered.spec.constraints.capabilities;
    assert_eq!(caps, &layered_capabilities());
    assert!(layered.wanted.layered_rootfs);
    let mounted = valid(|spec| {
        spec.mounts = one_mount();
        spec.needs = whole.clone();
    });
    assert_eq!(mounted.spec.needs, Needs::WholeHost);
    assert_eq!(mounted.spec.constraints.exec, None);
    assert_eq!(
        mounted.spec.constraints.capabilities,
        layered_capabilities()
    );
    let refused = fault(|spec| {
        spec.host_ports = one_host_port(80, None);
        spec.needs = whole.clone();
    });
    assert_eq!(refused, Fault::Field("spec.needs"));
    let plain = valid(|spec| spec.needs = whole.clone());
    assert_eq!(plain.spec.needs, Needs::WholeHost);
    assert!(plain.spec.constraints.capabilities.is_empty());
}

/// Asserts that a whole-host job of a Mac, shaped as a benchmark's run there (its tree a
/// provider's mount read-only, its results a host path read-write), is taken with no `exec`
/// of its own, so it runs natively, and records the provider's capability. It catches a Mac
/// whole-host job made a container job by its mounts, which no Mac could start.
#[test]
fn a_mac_whole_host_job_with_a_provider_tree_and_a_results_mount_stays_native() {
    let checked = valid(|spec| {
        let mut results = one_mount().remove(0);
        results.mode = v1::MountMode::ReadWrite.into();
        results.target = "/work/out".to_owned();
        spec.mounts = vec![provider_mount("tierstore", "k", "/work/tree"), results];
        spec.needs = Some(v1::Needs {
            whole_host: true,
            ..v1::Needs::default()
        });
        spec.constraints = Some(constraints(|c| c.os = "macos".to_owned()));
    });
    assert_eq!(checked.spec.needs, Needs::WholeHost);
    assert_eq!(checked.spec.constraints.exec, None);
    assert_eq!(checked.wanted.mount_providers, ["tierstore"]);
    let caps = &checked.spec.constraints.capabilities;
    assert_eq!(caps.get(LAYERED_ROOTFS).map(String::as_str), Some(FLAG_SET));
    let provider = caps.get("mount-provider.tierstore").map(String::as_str);
    assert_eq!(provider, Some(FLAG_SET));
}
