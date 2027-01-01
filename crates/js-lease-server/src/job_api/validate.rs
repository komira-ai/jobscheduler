//! The checks of a submitted job, for `SubmitJob` (`submit.rs`): a job of the job service
//! (`v1::JobSpec`) becomes the job the tables record ([`js_jobs::JobSpec`]), its id and
//! priority, and what admission asks of a host ([`Requirements`]), or the first field that
//! is not valid. Every function here is pure: it reads the request and the ceiling, and
//! nothing else, and the address rule a callback's literal address is judged by.
//!
//! The fields are checked in the order the message declares them, and the first fault is
//! the answer:
//!
//! | field | rule | refused as |
//! |---|---|---|
//! | `spec` | present | `field: spec` |
//! | `spec.jobId` | empty (the store mints an id), or 1 to 100 bytes of letters, digits, `.`, `_` and `-` ([`JobId::parse`]) | `field: spec.jobId: <fault>`: `is N bytes, more than 100`, or `has a byte other than a letter, a digit, '.', '_' or '-' at offset N`, the offset of the first such byte, which is judged before the length; never the id |
//! | `spec.image` | `NAME[:TAG]@sha256:<64 hex>`: a tag alone is refused; empty only beside `spec.layers` | `field: spec.image` |
//! | `spec.command` | with an empty image, an absolute path in normal form ([`js_types::path::absolute`]) | `field: spec.command` |
//! | `spec.env` | as a start's environment is (`js_agent_wire::check_env`): at most `js_agent_wire::limits::MAX_ENV` entries; each name non-empty, of `[A-Za-z_][A-Za-z0-9_]*`, at most `MAX_ENV_KEY_LEN` bytes and not one the agent owns or that steers the loader, the agent or a shell ([`js_types::env::env_name_reserved`]: `HOME`, `TMPDIR`, `LD_*`, `JS_*`, `IFS` and the rest); each value without NUL; the values and names within the wire's caps | `field: spec.env: invalid-env` |
//! | `spec.needs` | `whole_host` with no other need and no host port; a GPU count with a class (from `gpu_class`, else `constraints.accelerator.model`) and a class with a count; `openFiles` absent or from [`MIN_OPEN_FILES`] to [`MAX_OPEN_FILES`] | `field: spec.needs`, `spec.needs.gpus`, `spec.needs.gpuClass`, `spec.needs.openFiles` |
//! | `spec.constraints` | `os` empty, `linux` or `macos`; `arch` any name, `aarch64` stored as `arm64`; `exec` a known mode, and not `sandbox-exec` for a job with layers or a host port at a job port of its own; `isaLevel` empty or a level; `osVersion` empty or a whole major version of one to four digits without a leading zero; `xcode` empty or a build id ([`js_agent_wire::is_xcode_build`]: 1 to 32 bytes of letters, digits, `.`, `_` and `-`, the first a letter or digit); `accelerator` keys valid and not contradicting the booked class; `isolation` a known value (unspecified is contained), and not `host` for a job with layers, mounts or host ports; `fuseDevice` not with `isolation` `host` and not for a job that runs natively (its mode is `sandbox-exec`, or it names none and its `os` is `macos`) | `field: spec.constraints.<name>` |
//! | `spec.wallLimitSeconds` | present and above 0, and at most the ceiling | the refusals `wall-time-not-positive` and `wall-time-above-ceiling` |
//! | `spec.network` | a known level | `field: spec.network` |
//! | `spec.ports` | each port 1 to 65535, no host port twice | `field: spec.ports[i].hostPort`, `spec.ports[i].containerPort` |
//! | `spec.hostPorts` | the rules of `rootfs` | `field: spec.hostPorts[i].<name>` |
//! | `spec.native` | `unixSockets` or `localMounts` only for a job that runs natively: it has an image and its mode is `sandbox-exec`, or it names no mode and its `os` is `macos`, once the layers and host ports have decided the mode | `field: spec.native` |
//! | `spec.files` | as a start's run files are (`js_agent_wire::validate_files`) | `field: spec.files` |
//! | `spec.labels` | as a lease's labels are (`Labels::from_caller`) | `field: spec.labels` |
//! | `spec.historyKey` | empty, or 1 to 512 bytes of printable ASCII (`0x20` to `0x7e`), kept as sent ([`HistoryKey`]) | `field: spec.historyKey: bad-length`, `field: spec.historyKey: not-printable-ascii` |
//! | `spec.layers`, `spec.mounts` | the rules of `rootfs` | `field: spec.layers[i].<name>`, `spec.mounts[i].<name>` |
//! | `spec.retry` | a `maxBackoffSeconds` given below the effective initial wait (`initialBackoffSeconds`, 10 when absent, cut to 3600) is refused, and nothing else is: `maxAttempts` has no ceiling | `field: spec.retry.maxBackoffSeconds` |
//! | `spec.callback` | the rules of `callback_check` | `field: spec.callback.url: <code>`, `spec.callback.signingKey: bad-length` |
//! | `spec.runtime`, `spec.vm` | `runtime` unspecified or `container` with no `vm`, or `vm` with `runtime` `vm`; a `vm.image` that is a [`VmImage`] (`NAME@sha256:<64 hex>`); at most [`MAX_VM_OUTPUTS`] `vm.outputs`, each an absolute path in normal form ([`js_types::path::absolute`]), no two equal ([`js_types::path::distinct`]); beside `runtime` `vm`: a `spec.command`, and no `spec.image`, no `spec.layers`, no GPUs, no accelerator, not `needs.wholeHost`, not `isolation` `host`; such a job needs no image and no layers; then its mounts, each in order, its target before its mode: no target at or below `/inputs` or `/outputs`, no `COPY_ON_WRITE` mount, at most one `READ_WRITE` mount and at most eight `READ_ONLY` mounts | `field: spec.runtime`, `spec.vm`, `spec.vm.image`, `spec.vm.outputs`, `spec.command`, `spec.image`, `spec.layers`, `spec.needs.gpus`, `spec.constraints.accelerator`, `spec.needs.wholeHost`, `spec.constraints.isolation`, `spec.mounts[i].target`, `spec.mounts[i].mode`, `spec.mounts` |
//!
//! The cross-field rules (an empty image, its command, `exec`, `needs.wholeHost` and
//! `isolation` beside the layers, mounts and host ports) are checked once those fields are, and
//! before `isolation`. A whole-host job may carry layers and mounts, and records the same
//! capabilities as any job with them, so the whole-host pass marks and commits it only on a
//! host that reports them (`docs/design/whole-host-benchmarks.md`); it may name no host port
//! (`field: spec.needs`), since that pass does not weigh a host's port ceiling.
//!
//! A job with layers, mounts or host ports records `layered-rootfs=true` among its
//! capabilities and asks admission for it, so it is placed and started only on a host whose
//! agent reports it; one with layers, or a host port at a job port of its own, records
//! `exec=container` when it left `exec` unspecified. The mounts of a VM job are the exception:
//! its guest makes them, not the agent's container runtime, so a VM job with mounts records
//! `vm-mounts=true` ([`js_caps::VM_MOUNTS`]) in place of `layered-rootfs=true` and asks
//! admission for it ([`Requirements::vm_mounts`]), and is placed and started only on a host
//! whose agent reports it (`docs/design/vm-leases-linux.md`, section 9.3). A VM job with a host
//! port still records `layered-rootfs=true` for the port.
//!
//! A native job that asks for Unix sockets or for mounts records `unix-sockets=true` or
//! `local-mounts=true` ([`js_caps::UNIX_SOCKETS`], [`js_caps::LOCAL_MOUNTS`]) among its
//! capabilities, so it is admitted, placed and started only where a host's agent reports each
//! key, and a resubmit that leaves one out is another job.
//!
//! A job that asks for the FUSE device alone (`constraints.fuseDevice`) records
//! `fuse-device=true` ([`js_caps::FUSE_DEVICE`]) among its capabilities, so it is admitted and
//! placed only where a host's agent reports the key and its start carries `fuse_device`
//! (`crate::job_start`); a resubmit that leaves it out is another job.
//!
//! Admission asks a host for every capability the job records, as placement reads them
//! ([`Requirements::capabilities`], made by the placer's own `job_capabilities` from the spec
//! the tables record), so a job that asks for a capability no host of the pool reports is
//! refused `no-capable-host` at submit, not queued where nothing can ever run it.
//!
//! A job that names a provider for a layer or a mount (`docs/design/mount-providers.md`) also
//! records `mount-provider.<name>=true` for each distinct provider name
//! ([`js_caps::mount_provider_key`]) and lists the names in [`Requirements::mount_providers`], so
//! admission refuses at submit a job no host or catalog could serve, and it is placed and
//! started only on a host whose agent reports each key.
//!
//! A field is named by its JSON name, as the gateway names it. A refusal never repeats a
//! value of the request: not the id, not the image, not a file.
//!
//! The capability vocabulary is the one a lease request speaks (design section 3.8): the ISA
//! level, the least operating-system version, the Xcode build and the structured accelerator
//! are recorded among the job's capabilities under the keys a lease request uses (`isa_level`,
//! `os_version`, `xcode` and the `accelerator.*` keys), where placement reads them, and the old `gpus` and `gpu_class` pair is the booked count and class, which the
//! alias table resolves; an accelerator model this release does not know passes through.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_agent_wire::{
    JobMount, Layer, MountMode, RunFile, check_env, is_xcode_build, validate_files,
};
use js_callback::AddressRule;
use js_caps::{
    FLAG_SET, FUSE_DEVICE, LAYERED_ROOTFS, LOCAL_MOUNTS, UNIX_SOCKETS, VM_MOUNTS, XCODE,
    mount_provider_key,
};
use js_jobs::{
    Constraints, DeclaredPort, Isolation, JobFiles, JobId, JobSpec, Needs, NetworkPolicy, VmJob,
};
use js_proto::v1;
use js_sched_placer::engine::jobs::job_capabilities;
use js_types::{
    ACCEL_COUNT_KEY, ACCEL_FORM_FACTOR_KEY, ACCEL_INTERCONNECT_KEY, ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY, ACCEL_VENDOR_KEY, AcceleratorNeed, ExecMode, HistoryKey, ImageDigestRef,
    IsaLevel, JobIdFault, Labels, MAX_OPEN_FILES, MAX_VM_OUTPUTS, MIN_OPEN_FILES, OS_VERSION_KEY,
    Os, Requirements, Resources, RetryPolicy, VmImage, normalise_arch,
};
// The network level a job asks a host for, by a name of its own: the type's own name followed
// by a path separator reads as the server's network module to the source scan of design
// section 8.6, which only the files that launch or check through a mode may name.
use js_types::JobNetwork as Reach;

use super::{callback_check, rootfs};
use crate::job_start::runs_natively;

/// The capability key a job's least ISA level is recorded under: the key a lease request
/// names it by.
pub(crate) const ISA_LEVEL_KEY: &str = "isa_level";

/// A submitted job that passed every check.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Valid {
    /// The client's id; `None` for the store to mint one.
    pub(crate) id: Option<JobId>,
    /// The job as the tables record it.
    pub(crate) spec: JobSpec,
    /// Its priority, which is not part of the job.
    pub(crate) priority: i32,
    /// What admission asks of a host.
    pub(crate) wanted: Requirements,
}

/// Why a submitted job is refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Fault {
    /// The client's job id is not a job id, and why (the fault names an offset, never the id).
    JobId(JobIdFault),
    /// The field, by its JSON name, is not valid.
    Field(&'static str),
    /// The field, by its JSON name, breaks a rule whose code the answer carries: one of the
    /// wire's check of a start (`js_agent_wire::refusal`), or of this module's own (the
    /// history key's, and the callback's, `callback_check`).
    Wire(&'static str, &'static str),
    /// The field, by its JSON name, of the port at this index of `spec.ports`.
    Port(usize, &'static str),
    /// The field, by its JSON name (a path below the entry for a provider source's field:
    /// `provider.provider`, `provider.ref`), of the entry at this index of the list
    /// `spec.<list>` (`layers`, `mounts`, `hostPorts`).
    Entry(&'static str, usize, &'static str),
    /// The entry at this index of the list `spec.<list>` has no source this server knows: none
    /// was given, or one a later release added.
    NoSource(&'static str, usize),
    /// The wall limit is absent or 0.
    WallNotPositive,
    /// The wall limit is above the ceiling.
    WallAboveCeiling,
}

/// The job `spec` checked against `ceiling`, the most a wall limit may be, and its callback, if
/// it asks for one, with an address literal in its URL judged by `callbacks`.
///
/// # Errors
/// The [`Fault`] of the first field, in the message's order, that is not valid.
pub(crate) fn job(
    spec: Option<&v1::JobSpec>,
    ceiling: Duration,
    callbacks: &AddressRule,
) -> Result<Valid, Fault> {
    let spec = spec.ok_or(Fault::Field("spec"))?;
    let id = id(&spec.job_id)?;
    let image = Some(spec.image.as_str())
        .filter(|image| !image.is_empty())
        .map(ImageDigestRef::parse)
        .transpose()
        .map_err(|_| Fault::Field("spec.image"))?;
    env(&spec.env)?;
    let constraints = spec.constraints.clone().unwrap_or_default();
    let resources = resources(spec.needs.as_ref(), &constraints)?;
    let (mut kept, mut capabilities) = host(&constraints)?;
    let wall_limit_secs = wall(spec.wall_limit_seconds, ceiling)?;
    let network = network(spec.network)?;
    let ports = ports(&spec.ports)?;
    let host_ports = rootfs::host_ports(&spec.host_ports, &ports)?;
    let files = files(&spec.files)?;
    let labels = labels(&spec.labels)?;
    let history_key = history_key(&spec.history_key)?;
    let layers = rootfs::layers(&spec.layers)?;
    let mounts = rootfs::mounts(&spec.mounts)?;
    let retry = retry(spec.retry.as_ref())?;
    let callback = callback_check::callback(spec.callback.as_ref(), callbacks)?;
    let vm = vm(spec, &layers, &mounts)?;
    let accelerator = AcceleratorNeed::requested(&capabilities, resources.shape())
        .map_err(|_| Fault::Field("spec.constraints.accelerator"))?;
    if vm.is_none() {
        imageless(image.as_ref(), &spec.command, &layers)?;
    }
    // A VM job's mounts are made by its guest, not by the agent's container runtime: they ask
    // a host for `vm-mounts`, not for `layered-rootfs`.
    let vm_mounted = vm.is_some() & !mounts.is_empty();
    let layered = !(layers.is_empty() & (mounts.is_empty() | vm_mounted) & host_ports.is_empty());
    if rootfs::needs_container(&layers, &host_ports) {
        kept.exec = match kept.exec {
            None | Some(ExecMode::Container) => Some(ExecMode::Container),
            Some(ExecMode::SandboxExec) => return Err(Fault::Field("spec.constraints.exec")),
        };
    }
    let native = spec.native.unwrap_or_default();
    if native.unix_sockets | native.local_mounts {
        let os = kept.os.as_deref().and_then(|os| os.parse::<Os>().ok());
        let natively = image.is_some() & runs_natively(kept.exec, os);
        if !natively {
            return Err(Fault::Field("spec.native"));
        }
        for (asked, key) in [
            (native.unix_sockets, UNIX_SOCKETS),
            (native.local_mounts, LOCAL_MOUNTS),
        ] {
            if asked {
                capabilities.insert(key.to_owned(), FLAG_SET.to_owned());
            }
        }
    }
    if layered {
        // A whole-host job carries its layers and mounts as any job does, and is held to the
        // hosts that report them; a host port it may not name, since the whole-host pass does
        // not weigh a host's port ceiling.
        if matches!(resources, Asked::WholeHost(_)) & !host_ports.is_empty() {
            return Err(Fault::Field("spec.needs"));
        }
        capabilities.insert(LAYERED_ROOTFS.to_owned(), FLAG_SET.to_owned());
    }
    if vm_mounted {
        capabilities.insert(VM_MOUNTS.to_owned(), FLAG_SET.to_owned());
    }
    let mount_providers = rootfs::providers(&layers, &mounts);
    for name in &mount_providers {
        capabilities.insert(mount_provider_key(name), FLAG_SET.to_owned());
    }
    let isolation = isolation(constraints.isolation)?;
    if layered & (isolation == Isolation::Host) {
        return Err(Fault::Field("spec.constraints.isolation"));
    }
    if constraints.fuse_device {
        let os = kept.os.as_deref().and_then(|os| os.parse::<Os>().ok());
        if (isolation == Isolation::Host) | runs_natively(kept.exec, os) {
            return Err(Fault::Field("spec.constraints.fuseDevice"));
        }
        capabilities.insert(FUSE_DEVICE.to_owned(), FLAG_SET.to_owned());
    }
    let wanted = Requirements {
        resources: resources.shape().clone(),
        disk_bytes: Some(resources.shape().disk_bytes()).filter(|bytes| *bytes > 0),
        os: kept.os.clone(),
        arch: kept.arch.clone(),
        isa_level: kept.isa_level,
        os_version: kept.os_version,
        exec: kept.exec,
        accelerator,
        network: job_network(network),
        host_ports: ports
            .iter()
            .map(|port| port.host)
            .collect::<BTreeSet<u16>>()
            .into_iter()
            .collect(),
        layered_rootfs: layered,
        vm_mounts: vm_mounted,
        vm_image: vm.as_ref().map(|vm| vm.image.clone()),
        mount_providers,
        capabilities: Default::default(),
    };
    let command = Some(spec.command.clone()).filter(|command| !command.is_empty());
    let job = JobSpec {
        image,
        command: command.into_iter().collect(),
        args: spec.args.clone(),
        env: spec.env.clone(),
        needs: resources.needs(),
        constraints: Constraints {
            os: kept.os,
            arch: kept.arch,
            exec: kept.exec,
            capabilities,
            isolation,
        },
        wall_limit_secs,
        network,
        ports,
        files,
        labels,
        layers,
        mounts,
        host_ports,
        history_key,
        retry,
        callback,
        vm,
    };
    // What admission asks a host for is what placement will: the job's capabilities as the
    // placer reads them from the spec it stores.
    let wanted = Requirements {
        capabilities: job_capabilities(&job),
        ..wanted
    };
    Ok(Valid {
        id,
        spec: job,
        priority: spec.priority,
        wanted,
    })
}

/// The VM a job runs in: none for a job of the host's own runtime, else its image and the guest
/// paths to copy out. A VM job names a command, and no `spec.image`, no layers, no GPU, no
/// accelerator, not the whole host and not `isolation` `host`: a VM gives none of them. Its
/// mounts keep the rules of [`vm_mounts`].
fn vm(spec: &v1::JobSpec, layers: &[Layer], mounts: &[JobMount]) -> Result<Option<VmJob>, Fault> {
    let wants_vm = match v1::Runtime::try_from(spec.runtime) {
        Ok(v1::Runtime::Unspecified | v1::Runtime::Container) => false,
        Ok(v1::Runtime::Vm) => true,
        Err(_) => return Err(Fault::Field("spec.runtime")),
    };
    let Some(given) = spec.vm.as_ref().filter(|_| wants_vm) else {
        return match spec.vm.is_some() | wants_vm {
            true => Err(Fault::Field("spec.vm")),
            false => Ok(None),
        };
    };
    let image = VmImage::parse(&given.image).map_err(|_| Fault::Field("spec.vm.image"))?;
    let outputs = given.outputs.iter().map(String::as_str).collect::<Vec<_>>();
    let outputs_ok = (outputs.len() <= MAX_VM_OUTPUTS)
        && outputs
            .iter()
            .all(|path| js_types::path::absolute(path).is_ok())
        && js_types::path::distinct(&outputs).is_ok();
    let needs = spec.needs.clone().unwrap_or_default();
    let constraints = spec.constraints.clone().unwrap_or_default();
    let refused = [
        (!outputs_ok, "spec.vm.outputs"),
        (spec.command.is_empty(), "spec.command"),
        (!spec.image.is_empty(), "spec.image"),
        (!layers.is_empty(), "spec.layers"),
        (needs.gpus > 0, "spec.needs.gpus"),
        (
            constraints.accelerator.is_some(),
            "spec.constraints.accelerator",
        ),
        (needs.whole_host, "spec.needs.wholeHost"),
        (
            constraints.isolation == i32::from(v1::Isolation::Host),
            "spec.constraints.isolation",
        ),
    ];
    if let Some((_, field)) = refused.into_iter().find(|(refused, _)| *refused) {
        return Err(Fault::Field(field));
    }
    vm_mounts(mounts)?;
    Ok(Some(VmJob {
        image,
        outputs: given.outputs.clone(),
    }))
}

/// The mounts of a VM job (`docs/design/vm-leases-linux.md`, section 9.2), checked entry by
/// entry in order, each its target and then its mode: a target at or below the guest's own
/// mount points [`VM_GUEST_PLACES`] is refused naming `spec.mounts[i].target`; a
/// `COPY_ON_WRITE` mount, and a `READ_WRITE` mount after the first, naming
/// `spec.mounts[i].mode`; the `READ_ONLY` mount after the [`MAX_VM_READ_ONLY_MOUNTS`]th naming
/// `spec.mounts`. Each `READ_ONLY` mount is an inputs disk of its own, and the guest has a fixed
/// number of block devices; the one `READ_WRITE` mount is the put mount the outputs are copied
/// to.
fn vm_mounts(mounts: &[JobMount]) -> Result<(), Fault> {
    let mut read_only = 0_usize;
    let mut read_write = 0_usize;
    for (at, mount) in mounts.iter().enumerate() {
        let entry = |field| Fault::Entry("mounts", at, field);
        let guest_place = VM_GUEST_PLACES.iter().any(|place| {
            mount
                .target
                .strip_prefix(place)
                .is_some_and(|rest| rest.is_empty() | rest.starts_with('/'))
        });
        if guest_place {
            return Err(entry("target"));
        }
        match mount.mode {
            MountMode::ReadOnly => read_only += 1,
            MountMode::ReadWrite => read_write += 1,
            MountMode::CopyOnWrite => return Err(entry("mode")),
        }
        if read_write > 1 {
            return Err(entry("mode"));
        }
        if read_only > MAX_VM_READ_ONLY_MOUNTS {
            return Err(Fault::Field("spec.mounts"));
        }
    }
    Ok(())
}

/// The most `READ_ONLY` mounts a VM job may name: each is an inputs disk of its own
/// (`docs/design/vm-leases-linux.md`, section 9.2).
const MAX_VM_READ_ONLY_MOUNTS: usize = 8;

/// The guest's own mount points, where a VM job's mount may not be nor reach below: the inputs
/// disk and the outputs disk (`docs/design/vm-leases-linux.md`, section 9.2).
const VM_GUEST_PLACES: [&str; 2] = ["/inputs", "/outputs"];

/// The command of a job without an image: an absolute path, since no image configuration
/// names a program; and such a job has layers, which are then its whole root.
fn imageless(image: Option<&ImageDigestRef>, command: &str, layers: &[Layer]) -> Result<(), Fault> {
    if image.is_some() {
        return Ok(());
    }
    if layers.is_empty() {
        return Err(Fault::Field("spec.image"));
    }
    js_types::path::absolute(command).map_err(|_| Fault::Field("spec.command"))
}

/// The client's id: none when empty, else a job id, or why the text is not one.
fn id(text: &str) -> Result<Option<JobId>, Fault> {
    match text.is_empty() {
        true => Ok(None),
        false => JobId::parse(text)
            .map(Some)
            .map_err(|error| Fault::JobId(error.fault)),
    }
}

/// What the job needs: a share of a host, or the whole host.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Asked {
    /// A share: these resources.
    Shape(Resources),
    /// The whole host: admission asks for a host of any size.
    WholeHost(Resources),
}

impl Asked {
    /// The resources admission asks a host to hold.
    fn shape(&self) -> &Resources {
        match self {
            Asked::Shape(resources) | Asked::WholeHost(resources) => resources,
        }
    }

    /// The needs the tables record.
    fn needs(&self) -> Needs {
        match self {
            Asked::Shape(resources) => Needs::Shape(resources.clone()),
            Asked::WholeHost(_) => Needs::WholeHost,
        }
    }
}

/// The resources of `needs` (absent: none), the GPU class taken from `gpu_class`, else from
/// the accelerator model of `constraints`.
fn resources(needs: Option<&v1::Needs>, constraints: &v1::Constraints) -> Result<Asked, Fault> {
    let needs = needs.cloned().unwrap_or_default();
    if needs.whole_host {
        let alone = v1::Needs {
            whole_host: true,
            ..v1::Needs::default()
        };
        return match needs == alone {
            true => Ok(Asked::WholeHost(Resources::default())),
            false => Err(Fault::Field("spec.needs")),
        };
    }
    // The accelerator's model is the class only of a job that counts GPUs: a class without
    // a count is refused by name, a model without one asks for no GPU.
    let model = constraints
        .accelerator
        .as_ref()
        .and_then(|accelerator| accelerator.model.clone())
        .filter(|_| needs.gpus > 0);
    let class = Some(needs.gpu_class.clone())
        .filter(|class| !class.is_empty())
        .or(model);
    let resources = match Resources::new(
        needs.cpu_millis,
        needs.memory_bytes,
        needs.gpus.into(),
        class,
    ) {
        Ok(resources) => resources,
        // A class with no GPU, or GPUs of no class.
        Err(_) => {
            let field = match needs.gpus {
                0 => "spec.needs.gpus",
                _ => "spec.needs.gpuClass",
            };
            return Err(Fault::Field(field));
        }
    };
    let open_files = match needs.open_files {
        None => 0,
        Some(files @ MIN_OPEN_FILES..=MAX_OPEN_FILES) => files,
        Some(_) => return Err(Fault::Field("spec.needs.openFiles")),
    };
    Ok(Asked::Shape(
        resources
            .with_disk_bytes(needs.disk_bytes.unwrap_or(0))
            .with_open_files(open_files),
    ))
}

/// How the job is confined: unspecified reads as contained, an unknown value is refused.
fn isolation(value: i32) -> Result<Isolation, Fault> {
    match v1::Isolation::try_from(value) {
        Ok(v1::Isolation::Unspecified | v1::Isolation::Contained) => Ok(Isolation::Contained),
        Ok(v1::Isolation::Host) => Ok(Isolation::Host),
        Err(_) => Err(Fault::Field("spec.constraints.isolation")),
    }
}

/// The constraints admission reads, each `None` when the job leaves it empty.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Kept {
    os: Option<String>,
    arch: Option<String>,
    exec: Option<ExecMode>,
    isa_level: Option<IsaLevel>,
    os_version: Option<u32>,
}

/// The constraints of a job, and the capabilities the tables record beside them: the ISA
/// level, the least operating-system version, the Xcode build and the accelerator's keys, which [`AcceleratorNeed::requested`] checks with the
/// booked GPUs.
fn host(constraints: &v1::Constraints) -> Result<(Kept, BTreeMap<String, String>), Fault> {
    let given = |text: &str| Some(text.to_owned()).filter(|text| !text.is_empty());
    let os = given(&constraints.os)
        .map(|os| os.parse::<Os>().map(|_| os))
        .transpose()
        .map_err(|_| Fault::Field("spec.constraints.os"))?;
    let arch = given(&constraints.arch).map(|arch| normalise_arch(&arch).to_owned());
    let exec = match v1::ExecMode::try_from(constraints.exec) {
        Ok(v1::ExecMode::Unspecified) => None,
        Ok(v1::ExecMode::Container) => Some(ExecMode::Container),
        Ok(v1::ExecMode::SandboxExec) => Some(ExecMode::SandboxExec),
        Err(_) => return Err(Fault::Field("spec.constraints.exec")),
    };
    let isa_level = given(&constraints.isa_level)
        .map(|level| level.parse::<IsaLevel>())
        .transpose()
        .map_err(|_| Fault::Field("spec.constraints.isaLevel"))?;
    let os_version = given(&constraints.os_version)
        .map(|text| major_version(&text).ok_or(Fault::Field("spec.constraints.osVersion")))
        .transpose()?;
    let xcode = given(&constraints.xcode)
        .map(|build| {
            is_xcode_build(&build)
                .then_some(build)
                .ok_or(Fault::Field("spec.constraints.xcode"))
        })
        .transpose()?;
    let mut capabilities = BTreeMap::new();
    if let Some(version) = os_version {
        capabilities.insert(OS_VERSION_KEY.to_owned(), version.to_string());
    }
    if let Some(build) = xcode {
        capabilities.insert(XCODE.to_owned(), build);
    }
    if let Some(level) = given(&constraints.isa_level) {
        capabilities.insert(ISA_LEVEL_KEY.to_owned(), level);
    }
    if let Some(accelerator) = &constraints.accelerator {
        capabilities.extend(accelerator_keys(accelerator));
    }
    let kept = Kept {
        os,
        arch,
        exec,
        isa_level,
        os_version,
    };
    Ok((kept, capabilities))
}

/// The major version `text` states: one to four ASCII digits with no leading zero, and at
/// least 1.
fn major_version(text: &str) -> Option<u32> {
    let digits = (1..=4).contains(&text.len()) && text.bytes().all(|byte| byte.is_ascii_digit());
    let plain = !text.starts_with('0');
    text.parse::<u32>().ok().filter(|_| digits && plain)
}

/// The `accelerator.*` capability entries of `accelerator`, one per field it gives.
pub(crate) fn accelerator_keys(accelerator: &v1::Accelerator) -> Vec<(String, String)> {
    let number = |value: Option<u32>| value.map(|value| value.to_string());
    [
        (ACCEL_VENDOR_KEY, accelerator.vendor.clone()),
        (ACCEL_MODEL_KEY, accelerator.model.clone()),
        (ACCEL_COUNT_KEY, number(accelerator.count)),
        (
            ACCEL_MEMORY_GIB_KEY,
            number(accelerator.memory_per_device_gib),
        ),
        (ACCEL_INTERCONNECT_KEY, accelerator.interconnect.clone()),
        (ACCEL_FORM_FACTOR_KEY, accelerator.form_factor.clone()),
    ]
    .into_iter()
    .filter_map(|(key, value)| value.map(|value| (key.to_owned(), value)))
    .collect()
}

/// The wall limit in seconds: present, above 0, and at most `ceiling`.
fn wall(seconds: Option<u64>, ceiling: Duration) -> Result<u64, Fault> {
    match seconds {
        None | Some(0) => Err(Fault::WallNotPositive),
        Some(seconds) if seconds > ceiling.as_secs() => Err(Fault::WallAboveCeiling),
        Some(seconds) => Ok(seconds),
    }
}

/// The network policy of the level `level`; unspecified is none.
fn network(level: i32) -> Result<NetworkPolicy, Fault> {
    match v1::NetworkLevel::try_from(level) {
        Ok(v1::NetworkLevel::Unspecified | v1::NetworkLevel::None) => Ok(NetworkPolicy::None),
        Ok(v1::NetworkLevel::AllowList) => Ok(NetworkPolicy::AllowList),
        Ok(v1::NetworkLevel::Open) => Ok(NetworkPolicy::Open),
        Err(_) => Err(Fault::Field("spec.network")),
    }
}

/// The network level admission asks a host's ceiling to cover.
pub(crate) fn job_network(policy: NetworkPolicy) -> Reach {
    match policy {
        NetworkPolicy::None => Reach::None,
        NetworkPolicy::AllowList => Reach::AllowList,
        NetworkPolicy::Open => Reach::Open,
    }
}

/// A port of 1 to 65535.
fn port(port: u32) -> Option<u16> {
    u16::try_from(port).ok().filter(|port| *port > 0)
}

/// The declared ports: each port 1 to 65535, and no host port twice.
fn ports(ports: &[v1::PortForward]) -> Result<Vec<DeclaredPort>, Fault> {
    let mut seen = BTreeSet::new();
    ports
        .iter()
        .enumerate()
        .map(|(at, forward)| {
            let host = port(forward.host_port)
                .filter(|host| seen.insert(*host))
                .ok_or(Fault::Port(at, "hostPort"))?;
            let container = port(forward.container_port).ok_or(Fault::Port(at, "containerPort"))?;
            Ok(DeclaredPort { host, container })
        })
        .collect()
}

/// The files, checked as a start's run files are, by name.
fn files(files: &[v1::JobFile]) -> Result<JobFiles, Fault> {
    let run: Vec<RunFile> = files
        .iter()
        .map(|file| RunFile {
            name: file.name.clone(),
            contents: file.contents.clone(),
        })
        .collect();
    validate_files(&run).map_err(|_| Fault::Field("spec.files"))?;
    Ok(JobFiles::Contents(
        run.into_iter()
            .map(|file| (file.name, file.contents.into_bytes()))
            .collect(),
    ))
}

/// The environment, checked as a start's is, so that no job is admitted whose start the wire
/// would refuse and which would then never be sent.
fn env(env: &BTreeMap<String, String>) -> Result<(), Fault> {
    check_env("spec.env", env).map_err(|error| Fault::Wire("spec.env", error.code()))
}

/// The labels, checked as a lease's are.
fn labels(labels: &BTreeMap<String, String>) -> Result<Labels, Fault> {
    Labels::from_caller(labels).map_err(|_| Fault::Field("spec.labels"))
}

/// The history key: none when empty, else kept as sent when it is a [`HistoryKey`] (1 to
/// 512 bytes of printable ASCII), refused with the word of its fault otherwise.
fn history_key(text: &str) -> Result<Option<HistoryKey>, Fault> {
    if text.is_empty() {
        return Ok(None);
    }
    HistoryKey::parse(text)
        .map(Some)
        .map_err(|fault| Fault::Wire("spec.historyKey", fault.code()))
}

/// The retry policy `policy` as the record keeps it, its waits in whole seconds, as given
/// (`docs/design/job-retry-and-completion-callback.md`, section 3.1): `None` when absent. A
/// longest wait below the effective initial wait ([`RetryPolicy::initial_wait`]) is refused;
/// nothing else is, so `max_attempts` may be anything its type holds, 0 and 1 meaning one
/// attempt.
fn retry(policy: Option<&v1::RetryPolicy>) -> Result<Option<RetryPolicy>, Fault> {
    let Some(policy) = policy else {
        return Ok(None);
    };
    let seconds = |seconds: u32| Duration::from_secs(u64::from(seconds));
    let kept = RetryPolicy {
        max_attempts: policy.max_attempts,
        initial_backoff: policy.initial_backoff_seconds.map(seconds),
        max_backoff: policy.max_backoff_seconds.map(seconds),
    };
    if kept
        .max_backoff
        .is_some_and(|max| max < kept.initial_wait())
    {
        return Err(Fault::Field("spec.retry.maxBackoffSeconds"));
    }
    Ok(Some(kept))
}

#[cfg(test)]
#[path = "validate_tests.rs"]
mod tests;
