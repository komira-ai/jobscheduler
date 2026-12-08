//! The checks of a job that runs in a VM (`spec.runtime`, `spec.vm`): kept apart from
//! `validate_tests.rs`, which is near its line limit, over the same helpers.

use js_jobs::VmJob;
use js_types::{MAX_VM_OUTPUTS, VmImage};

use super::*;

/// The guest image reference every VM job of these tests names.
fn guest() -> String {
    format!("guest@sha256:{}", "c".repeat(64))
}

/// A VM job's `vm` message with the image of [`guest`] and `outputs`.
fn vm_of(outputs: &[&str]) -> Option<v1::VmSpec> {
    Some(v1::VmSpec {
        image: guest(),
        outputs: outputs.iter().map(|path| (*path).to_owned()).collect(),
    })
}

/// A change that makes the job a VM job with `outputs`: runtime `vm`, the `vm` message, and
/// neither an image nor layers.
fn as_vm(spec: &mut v1::JobSpec, outputs: &[&str]) {
    spec.runtime = v1::Runtime::Vm.into();
    spec.vm = vm_of(outputs);
    spec.image = String::new();
}

/// The fault of a VM job changed by `change` after [`as_vm`] with one output.
fn vm_fault(change: impl FnOnce(&mut v1::JobSpec)) -> Fault {
    fault(|spec| {
        as_vm(spec, &["/out/a"]);
        change(spec);
    })
}

/// Asserts that a job with runtime `vm`, a `vm` of an image and outputs, and no image and no
/// layers, is valid with no command check of an imageless job, and is recorded with its
/// `VmJob` (the image, the outputs in the order given), no host image and no layers, while a
/// job of the host's own runtime records no VM. Catches a VM job refused as imageless, the
/// `vm` dropped on its way to the record, and a VM recorded for a job that asked for none.
#[test]
fn a_vm_job_is_recorded_with_its_image_and_outputs_and_needs_no_image() {
    let checked = valid(|spec| {
        as_vm(spec, &["/out/b", "/out/a"]);
        spec.command = "relative".to_owned();
    });
    let expected = VmJob {
        image: VmImage::parse(&guest()).unwrap(),
        outputs: vec!["/out/b".to_owned(), "/out/a".to_owned()],
    };
    assert_eq!(checked.spec.vm, Some(expected));
    assert_eq!(checked.spec.image, None);
    assert!(checked.spec.layers.is_empty());
    let plain = valid(|spec| spec.runtime = v1::Runtime::Container.into());
    assert_eq!(plain.spec.vm, None);
    assert_eq!(valid(|_| {}).spec.vm, None);
}

/// Asserts that a `vm` with no outputs is accepted and records none. Catches an empty list
/// refused.
#[test]
fn a_vm_job_may_name_no_outputs() {
    let checked = valid(|spec| as_vm(spec, &[]));
    assert_eq!(checked.spec.vm.map(|vm| vm.outputs), Some(Vec::new()));
}

/// Asserts that the runtime and the `vm` message must agree: runtime `vm` with no `vm`, and a
/// `vm` beside an unspecified or container runtime, are refused naming `spec.vm`; a runtime
/// number this release does not know is refused naming `spec.runtime`. Catches a VM job
/// started as a container job, and a `vm` silently ignored.
#[test]
fn the_runtime_and_the_vm_message_must_agree() {
    let no_vm = fault(|spec| spec.runtime = v1::Runtime::Vm.into());
    assert_eq!(no_vm, Fault::Field("spec.vm"));
    for runtime in [v1::Runtime::Unspecified, v1::Runtime::Container] {
        let stray = fault(|spec| {
            spec.runtime = runtime.into();
            spec.vm = vm_of(&[]);
        });
        assert_eq!(stray, Fault::Field("spec.vm"), "{runtime:?}");
    }
    let unknown = fault(|spec| spec.runtime = 99);
    assert_eq!(unknown, Fault::Field("spec.runtime"));
}

/// Asserts that a `vm.image` that is no `NAME@sha256:<64 hex>` (empty, a tag alone, a short
/// digest) is refused naming `spec.vm.image`. Catches an image a host could never match
/// queued until it expires.
#[test]
fn a_vm_image_that_is_not_a_digest_reference_is_refused() {
    for image in [
        "",
        "guest:latest",
        "guest@sha256:abc",
        "Guest@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
    ] {
        let refused = vm_fault(|spec| {
            spec.vm = Some(v1::VmSpec {
                image: image.to_owned(),
                outputs: Vec::new(),
            });
        });
        assert_eq!(refused, Fault::Field("spec.vm.image"), "{image:?}");
    }
}

/// Asserts that `vm.outputs` are accepted at exactly 64 entries and refused naming
/// `spec.vm.outputs` at 65, and refused for a relative path, a path with a `..` part and two
/// equal paths. Catches no ceiling on the copy-out list, a ceiling off by one, and an output
/// the agent would refuse at the start accepted at submit.
#[test]
fn vm_outputs_are_at_most_64_absolute_distinct_paths() {
    let paths = |count: usize| {
        (0..count)
            .map(|at| format!("/out/{at}"))
            .collect::<Vec<_>>()
    };
    let named = |count: usize| {
        let paths = paths(count);
        let outputs = paths.iter().map(String::as_str).collect::<Vec<_>>();
        fault_or_ok(|spec| as_vm(spec, &outputs))
    };
    assert_eq!(MAX_VM_OUTPUTS, 64);
    assert_eq!(named(64), None);
    assert_eq!(named(65), Some(Fault::Field("spec.vm.outputs")));
    for bad in [
        &["relative/path"][..],
        &["/out/../escape"],
        &["/out/a", "/out/a"],
    ] {
        let refused = vm_fault(|spec| as_vm(spec, bad));
        assert_eq!(refused, Fault::Field("spec.vm.outputs"), "{bad:?}");
    }
}

/// `Some(fault)` of the job `change` makes, `None` when it is valid.
fn fault_or_ok(change: impl FnOnce(&mut v1::JobSpec)) -> Option<Fault> {
    let mut spec = wire("job-1");
    change(&mut spec);
    checked(&spec).err()
}

/// Asserts that a VM job that also names an image, layers, GPUs, an accelerator, the whole
/// host or `isolation` `host` is refused naming that field, and that its network, a host
/// port and a file are left to the agent's admission. Catches a VM job that is queued for
/// what no VM gives, and a refusal the design leaves to the host.
#[test]
fn a_vm_job_is_refused_what_a_vm_cannot_give() {
    let image = vm_fault(|spec| spec.image = crate::job_api::writes_rig::image());
    assert_eq!(image, Fault::Field("spec.image"));
    let layers = vm_fault(|spec| spec.layers = host_layers(1));
    assert_eq!(layers, Fault::Field("spec.layers"));
    let command = vm_fault(|spec| spec.command = String::new());
    assert_eq!(command, Fault::Field("spec.command"));
    let mounts = vm_fault(|spec| {
        spec.mounts = vec![v1::Mount {
            source: Some(v1::mount::Source::HostPath("/src".to_owned())),
            target: "/data".to_owned(),
            ..v1::Mount::default()
        }];
    });
    assert_eq!(mounts, Fault::Field("spec.mounts"));
    let gpus = vm_fault(|spec| {
        spec.needs = Some(v1::Needs {
            gpus: 1,
            gpu_class: "nvidia-a100".to_owned(),
            ..v1::Needs::default()
        });
    });
    assert_eq!(gpus, Fault::Field("spec.needs.gpus"));
    let accelerator = vm_fault(|spec| {
        spec.constraints = Some(constraints(|c| {
            c.accelerator = Some(v1::Accelerator {
                vendor: Some("nvidia".to_owned()),
                ..v1::Accelerator::default()
            });
        }));
    });
    assert_eq!(accelerator, Fault::Field("spec.constraints.accelerator"));
    let whole = vm_fault(|spec| {
        spec.needs = Some(v1::Needs {
            whole_host: true,
            ..v1::Needs::default()
        });
    });
    assert_eq!(whole, Fault::Field("spec.needs.wholeHost"));
    let isolation = vm_fault(|spec| {
        spec.constraints = Some(constraints(|c| {
            c.isolation = v1::Isolation::Host.into();
        }));
    });
    assert_eq!(isolation, Fault::Field("spec.constraints.isolation"));
    let left_to_the_host = valid(|spec| {
        as_vm(spec, &[]);
        spec.network = v1::NetworkLevel::Open.into();
        spec.ports = vec![forward(8080, 80)];
        spec.files = vec![v1::JobFile {
            name: "token".to_owned(),
            contents: "x".to_owned(),
        }];
    });
    assert!(left_to_the_host.spec.vm.is_some());
}
