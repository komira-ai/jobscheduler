//! The checks of a job that runs in a VM (`spec.runtime`, `spec.vm`): kept apart from
//! `validate_tests.rs`, which is near its line limit, over the same helpers.

use js_caps::VM_MOUNTS;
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
/// port and a file are left to the agent's admission. (Its mounts have rules of their own,
/// below.) Catches a VM job that is queued for
/// what no VM gives, and a refusal the design leaves to the host.
#[test]
fn a_vm_job_is_refused_what_a_vm_cannot_give() {
    let image = vm_fault(|spec| spec.image = crate::job_api::writes_rig::image());
    assert_eq!(image, Fault::Field("spec.image"));
    let layers = vm_fault(|spec| spec.layers = host_layers(1));
    assert_eq!(layers, Fault::Field("spec.layers"));
    let command = vm_fault(|spec| spec.command = String::new());
    assert_eq!(command, Fault::Field("spec.command"));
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

/// A mount of the host path `/src/<target>` at `target` in `mode`.
fn mount_in(mode: v1::MountMode, target: &str) -> v1::Mount {
    v1::Mount {
        source: Some(v1::mount::Source::HostPath(format!("/src{target}"))),
        target: target.to_owned(),
        mode: mode.into(),
        ..v1::Mount::default()
    }
}

/// `count` `READ_ONLY` mounts at `/work/in/<i>`.
fn read_only(count: usize) -> Vec<v1::Mount> {
    (0..count)
        .map(|at| mount_in(v1::MountMode::ReadOnly, &format!("/work/in/{at}")))
        .collect()
}

/// Asserts that a VM job may name a provider's tree as a `READ_ONLY` mount and a put directory
/// as its one `READ_WRITE` mount, with outputs below the put mount: it is valid, keeps the
/// mounts in the record as given (in explicit form), records `vm-mounts=true` and
/// `mount-provider.<name>=true` among its capabilities and not `layered-rootfs`, and asks
/// admission for `vm-mounts` and the provider and not for a layered root. Catches the 3a
/// refusal of every mount on a VM job left in place, a VM job with mounts sent to a host
/// that only reports a container runtime's layered root, and a provider whose host is not
/// asked for.
#[test]
fn a_vm_job_with_mounts_asks_for_vm_mounts_and_its_providers_not_a_layered_root() {
    let checked = valid(|spec| {
        as_vm(spec, &["/work/.kbf-out/pack"]);
        spec.mounts = vec![
            provider_mount("tierstore", "tree-1", "/work/src"),
            mount_in(v1::MountMode::ReadWrite, "/work/.kbf-out"),
        ];
    });
    let expected = vec![
        JobMount {
            source: MountSource::Provider {
                provider: "tierstore".to_owned(),
                reference: "tree-1".to_owned(),
            },
            target: "/work/src".to_owned(),
            mode: MountMode::ReadOnly,
            sub_path: None,
            no_exec: false,
            propagation: js_agent_wire::Propagation::Private,
        },
        JobMount {
            source: MountSource::HostPath {
                path: "/src/work/.kbf-out".to_owned(),
            },
            target: "/work/.kbf-out".to_owned(),
            mode: MountMode::ReadWrite,
            sub_path: None,
            no_exec: false,
            propagation: js_agent_wire::Propagation::Private,
        },
    ];
    assert_eq!(checked.spec.mounts, expected);
    let capabilities = &checked.spec.constraints.capabilities;
    assert_eq!(
        capabilities,
        &BTreeMap::from([
            ("mount-provider.tierstore".to_owned(), FLAG_SET.to_owned()),
            (VM_MOUNTS.to_owned(), FLAG_SET.to_owned()),
        ])
    );
    assert!(checked.wanted.vm_mounts);
    assert!(!checked.wanted.layered_rootfs);
    assert_eq!(checked.wanted.mount_providers, ["tierstore"]);
    assert_eq!(
        checked.spec.vm.map(|vm| vm.outputs),
        Some(vec!["/work/.kbf-out/pack".to_owned()])
    );
}

/// Asserts that `vm-mounts` is asked for only by a VM job with mounts: not by a VM job without
/// mounts, not by a container job with mounts (which asks for `layered-rootfs`), and not by a
/// VM job whose only root field is a host port, which still asks for `layered-rootfs` as step
/// 3a recorded it. Catches the key asked of every VM job, so that no host without it could run
/// a plain VM job, and a container job's mounts taken for a guest's.
#[test]
fn only_a_vm_job_with_mounts_asks_for_vm_mounts() {
    let plain_vm = valid(|spec| as_vm(spec, &[]));
    assert!(plain_vm.spec.constraints.capabilities.is_empty());
    assert!(!plain_vm.wanted.vm_mounts & !plain_vm.wanted.layered_rootfs);
    let container = valid(|spec| spec.mounts = one_mount());
    assert_eq!(
        container.spec.constraints.capabilities,
        layered_capabilities()
    );
    assert!(!container.wanted.vm_mounts & container.wanted.layered_rootfs);
    let ported = valid(|spec| {
        as_vm(spec, &[]);
        spec.host_ports = one_host_port(8080, None);
    });
    assert_eq!(ported.spec.constraints.capabilities, layered_capabilities());
    assert!(!ported.wanted.vm_mounts & ported.wanted.layered_rootfs);
    let both = valid(|spec| {
        as_vm(spec, &[]);
        spec.mounts = one_mount();
        spec.host_ports = one_host_port(8080, None);
    });
    let mut layered_and_mounted = layered_capabilities();
    layered_and_mounted.insert(VM_MOUNTS.to_owned(), FLAG_SET.to_owned());
    assert_eq!(both.spec.constraints.capabilities, layered_and_mounted);
    assert!(both.wanted.vm_mounts & both.wanted.layered_rootfs);
}

/// Asserts that a VM job may name eight `READ_ONLY` mounts beside its `READ_WRITE` one, and that
/// a ninth is refused naming `spec.mounts`, wherever the put mount sits in the list. Catches no
/// bound on the guest's inputs disks, a bound off by one, and the put mount counted as an
/// input.
#[test]
fn a_vm_job_names_at_most_eight_read_only_mounts() {
    let eight = valid(|spec| {
        as_vm(spec, &[]);
        spec.mounts = read_only(8);
        spec.mounts
            .insert(0, mount_in(v1::MountMode::ReadWrite, "/work/out"));
    });
    assert_eq!(eight.spec.mounts.len(), 9);
    let nine = vm_fault(|spec| {
        spec.mounts = read_only(9);
        spec.mounts
            .push(mount_in(v1::MountMode::ReadWrite, "/work/out"));
    });
    assert_eq!(nine, Fault::Field("spec.mounts"));
    let container = valid(|spec| spec.mounts = read_only(9));
    assert_eq!(container.spec.mounts.len(), 9);
}

/// Asserts that a VM job names at most one `READ_WRITE` mount: the second is refused naming its
/// own `mode`, after `READ_ONLY` mounts or not; and that a `COPY_ON_WRITE` mount is refused
/// naming its `mode`, first in the list or after others, while a container job keeps both.
/// Catches a second put mount whose outputs the helper would not know where to copy, and an
/// overlay mode no guest makes queued until the agent refuses it.
#[test]
fn a_vm_job_names_one_read_write_mount_and_no_copy_on_write_mount() {
    let rw = |target: &str| mount_in(v1::MountMode::ReadWrite, target);
    let cow = |target: &str| mount_in(v1::MountMode::CopyOnWrite, target);
    let second = vm_fault(|spec| spec.mounts = vec![rw("/work/a"), rw("/work/b")]);
    assert_eq!(second, Fault::Entry("mounts", 1, "mode"));
    let later = vm_fault(|spec| {
        spec.mounts = read_only(2);
        spec.mounts.extend([rw("/work/a"), rw("/work/b")]);
    });
    assert_eq!(later, Fault::Entry("mounts", 3, "mode"));
    let first = vm_fault(|spec| spec.mounts = vec![cow("/work/c")]);
    assert_eq!(first, Fault::Entry("mounts", 0, "mode"));
    let after = vm_fault(|spec| spec.mounts = vec![rw("/work/a"), cow("/work/c")]);
    assert_eq!(after, Fault::Entry("mounts", 1, "mode"));
    let container = valid(|spec| spec.mounts = vec![rw("/a"), rw("/b"), cow("/c")]);
    assert_eq!(container.spec.mounts.len(), 3);
}

/// Asserts that a VM job's mount target at or below `/inputs` or `/outputs`, the guest's own
/// mount points, is refused naming that entry's `target`, and that a target that only begins
/// with the same letters (`/inputsx`, `/outputs-old`), one that names them deeper
/// (`/work/inputs`), and the same targets on a container job, are accepted. Catches a bind
/// over the disk the guest reads its mount table from, and a prefix compared as text.
#[test]
fn a_vm_mount_at_or_below_a_guest_place_is_refused() {
    for (at, target) in ["/inputs", "/inputs/a", "/outputs", "/outputs/m/0"]
        .into_iter()
        .enumerate()
    {
        let refused = vm_fault(|spec| {
            spec.mounts = read_only(at);
            spec.mounts.push(mount_in(v1::MountMode::ReadOnly, target));
        });
        assert_eq!(refused, Fault::Entry("mounts", at, "target"), "{target}");
        let container = valid(|spec| spec.mounts = vec![mount_in(v1::MountMode::ReadOnly, target)]);
        assert_eq!(container.spec.mounts.len(), 1, "{target}");
    }
    let near = valid(|spec| {
        as_vm(spec, &[]);
        spec.mounts = ["/inputsx", "/outputs-old", "/work/inputs"]
            .into_iter()
            .map(|target| mount_in(v1::MountMode::ReadOnly, target))
            .collect();
    });
    assert_eq!(near.spec.mounts.len(), 3);
}

/// Asserts that each entry is judged in order, its target before its mode: a `COPY_ON_WRITE`
/// mount at `/inputs` is refused for its target, a bad target after a bad mode is refused for
/// the mode, and the refusals of a VM job's other fields come before its mounts' (layers with a
/// `COPY_ON_WRITE` mount: `spec.layers`). Catches an answer that depends on more than the first
/// fault in the message's order.
#[test]
fn a_vm_job_s_mounts_are_judged_in_order_after_its_other_fields() {
    let both = vm_fault(|spec| spec.mounts = vec![mount_in(v1::MountMode::CopyOnWrite, "/inputs")]);
    assert_eq!(both, Fault::Entry("mounts", 0, "target"));
    let mode_first = vm_fault(|spec| {
        spec.mounts = vec![
            mount_in(v1::MountMode::CopyOnWrite, "/work/a"),
            mount_in(v1::MountMode::ReadOnly, "/outputs"),
        ];
    });
    assert_eq!(mode_first, Fault::Entry("mounts", 0, "mode"));
    let layers = vm_fault(|spec| {
        spec.layers = host_layers(1);
        spec.mounts = vec![mount_in(v1::MountMode::CopyOnWrite, "/work/a")];
    });
    assert_eq!(layers, Fault::Field("spec.layers"));
}

/// Asserts that a VM job whose outputs are not below its put mount, or that has outputs and no
/// put mount at all, is still accepted, as step 3a accepted it: the agent copies no such output
/// and names it in `outputs-failed`. Catches a job that step 3a took refused after the change.
#[test]
fn a_vm_output_outside_the_put_mount_is_still_accepted() {
    let outside = valid(|spec| {
        as_vm(spec, &["/elsewhere/pack"]);
        spec.mounts = vec![mount_in(v1::MountMode::ReadWrite, "/work/out")];
    });
    assert_eq!(outside.spec.mounts.len(), 1);
    let no_put = valid(|spec| {
        as_vm(spec, &["/work/out/pack"]);
        spec.mounts = read_only(1);
    });
    assert_eq!(no_put.spec.mounts.len(), 1);
}
