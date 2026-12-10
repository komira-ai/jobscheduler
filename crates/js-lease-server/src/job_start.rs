//! The job start a host is sent for one placement: the job as its record holds it, with what
//! its allocation booked and its id ([`start_of`]), and the job's log sink when the host
//! uploads live logs.
//!
//! A start the wire cannot carry is not sent ([`Unsendable`]): the job then waits as placed
//! (or, for a whole-host job, as starting), and the start timeout ends it, except that the
//! dispatch poll ends at once a job whose start breaks a rule of the wire
//! ([`Unsendable::Invalid`], `crate::agent_api::dispatch`). Nothing here
//! guesses a value the records do not hold: a GPU device index, a network level the host's
//! agent does not report it can give, an egress class the host's agent does not report it
//! keeps, a job id or a file the wire's grammar refuses.
//!
//! A start carries two classes ([`StartClasses`]). The principal class is on every start:
//! trusted when the job's client is one the configuration marks `trusted`
//! (`[[client]] trusted = true`), else untrusted, which is also what a job with no recorded
//! client, or whose client the configuration no longer names, is. It is read from the
//! configuration in force when the start is built, not from the job's row, so a client's trust
//! changed by a reload reaches the jobs not yet started. The egress class `target` is on a
//! start of a job of the class `target` that runs in a container at the network level
//! `allow-list`; a native (Mac) job never has it, its allow-list being the host's packet filter,
//! and neither does a job at another level, which reaches what its level gives.
//!
//! A job that runs in a VM (`spec.vm`) is sent as `kind: vm` with the guest image as the start's
//! `image` and what its allocation booked (the agent rounds the CPUs up; the memory is the whole
//! booking), and only to a host whose hello reported `vm.slots` and the image ([`BeatContext::vm_images`]);
//! every other start is `kind: action`.
//!
//! An allocation that books the whole host books what the registry books for the host: its
//! CPU, memory and disk ([`BeatContext::shape`]). The wall limit is the allocation's own when
//! it records one (a job backfilled on a marked host is cut to the time left in the tail),
//! else the job's.

use std::collections::BTreeSet;

use js_agent_wire::{
    BUNDLE_PROGRAM_PREFIX, BookedFrom, BookedResources, EgressClass, Isolation, JobStartSpec,
    NetworkLevel, PrincipalClass, RunFile, RunSpec, StartKind, StartSizing,
};
use js_caps::{FUSE_DEVICE, LOCAL_MOUNTS, UNIX_SOCKETS, XCODE, is_mount_provider_key};
use js_jobs::{
    AllocationRecord, Booked, ClientName, JobClass, JobRecord, JobSpec, Needs, NetworkPolicy,
    SizedFrom,
};
use js_sched_placer::sizes::class_name;
use js_types::{Arch, ExecMode, JobNetwork as Level, Os, PortMap, Resources};

use crate::job_api::read::view::millis;
use crate::per_job::BeatContext;

/// Why a placement's start cannot be sent.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub(crate) enum Unsendable {
    /// The allocation books the whole host and the registry's shape of the host is not known
    /// to the beat, so what the start books is not known.
    #[error("the allocation books the whole host and the host's shape is not known")]
    NoHostShape,
    /// The allocation books GPUs by count (or the whole host, which has them), and a start
    /// names each device by its index, which no record holds yet.
    #[error("the allocation books {0} GPUs and no record names their device indices")]
    GpuIndices(u64),
    /// The job asks for more network, or a port, than the host's agent reports it gives; an
    /// agent from before the network field would run it with less.
    #[error("the job's network is above what the host reports it gives")]
    AboveCeiling,
    /// A file's contents are not UTF-8, which a start carries as text.
    #[error("the file {0} is not UTF-8 text")]
    FileNotText(String),
    /// The job's files hold their digests, not their contents: the job has ended, and its
    /// contents were dropped with the end.
    #[error("the job's files hold digests, not contents")]
    FilesDigested,
    /// The job runs on the machine itself and the host's hello did not report `host-jobs`; an
    /// agent that does not report it is never sent a host job.
    #[error("the job runs on the machine itself and the host does not report host-jobs")]
    HostJobsNotReported,
    /// The job names layers, mounts or host ports and the host's hello did not report
    /// `layered-rootfs`; an agent that does not report it would run the job without them, so
    /// it is never sent such a job.
    #[error(
        "the job names layers, mounts or host ports and the host does not report layered-rootfs"
    )]
    RootfsNotReported,
    /// The job runs in a VM (`spec.vm`) and names mounts, and the host's hello did not report
    /// `vm-mounts`; an agent that does not report it would refuse the start or run the guest
    /// without the job's trees, so it is never sent such a job.
    #[error("the job runs in a VM with mounts and the host does not report vm-mounts")]
    VmMountsNotReported,
    /// The job requires the capability of a node-local mount provider (`mount-provider.<name>`,
    /// from a layer or a mount that names the provider) and the host's hello did not report it;
    /// an agent without the provider cannot make the tree, and one from before provider
    /// sources would not read the source, so it is never sent such a job. It names the key.
    #[error("the job requires {0} and the host does not report it")]
    MountProviderNotReported(String),
    /// The job names an Xcode build (`xcode`, [`js_caps::XCODE`]) and the host's hello did not
    /// list it among its builds; an agent that does not hold the build would refuse the start
    /// (`xcode-not-held`), and one from before the field would run it with the wrong Xcode, so
    /// it is never sent such a job. It names the build.
    #[error("the job requires Xcode {0} and the host does not report it")]
    XcodeNotReported(String),
    /// The job runs in a VM (`spec.vm`) and the host's hello did not report `vm.slots` of at
    /// least one together with a `vm.image` of the job's image (the same digest); an agent
    /// from before the field would run a `vm` start as an action, and one without the image
    /// would refuse it (`image-unavailable`), so it is never sent such a job. It names the
    /// image as the job gives it.
    #[error("the job requires the VM image {0} and the host does not report it")]
    VmNotReported(String),
    /// The job is of the class `target`, runs in a container at the network level `allow-list`,
    /// and the host's hello did not report `egress-target=yes`
    /// ([`js_agent_wire::EGRESS_TARGET_CAPABILITY`]); an agent from before the class would
    /// ignore the egress class and give the job the host's own allow-list, so the start is
    /// never sent to it (it fails closed). Like every unsendable start it is not sent: the job
    /// waits as placed and the start timeout ends it.
    #[error(
        "the job is of the class target at allow-list and the host does not report egress-target"
    )]
    EgressTargetNotReported,
    /// The wall limit in milliseconds overflows.
    #[error("the wall limit overflows")]
    WallLimit,
    /// The start breaks a rule of the wire (a job id the wire's id grammar refuses, a file
    /// name, a bound): the code and the field it names.
    #[error("the start breaks the wire's rule {code} on {field}")]
    Invalid {
        /// The refusal code.
        code: &'static str,
        /// The field at fault.
        field: &'static str,
    },
}

/// The wire's isolation of a job: `host` for a job that runs on the machine itself.
fn isolation_of(job: &JobRecord) -> Isolation {
    match job.spec.constraints.isolation {
        js_jobs::Isolation::Contained => Isolation::Contained,
        js_jobs::Isolation::Host => Isolation::Host,
    }
}

/// The network level a job's policy asks for, as the placer reads it.
pub(crate) use js_sched_placer::engine::jobs::job_network;

/// What a start reads, beside the host's other reports, to set the two classes it carries
/// ([`BeatContext::classes`]).
#[derive(Clone, Copy)]
pub(crate) struct StartClasses<'a> {
    /// Whether the host's agent reported `egress-target=yes`
    /// ([`js_agent_wire::EGRESS_TARGET_CAPABILITY`]); a start of the egress class `target` is
    /// built only for one that did.
    pub(crate) egress_target: bool,
    /// The clients the configuration in force marks trusted ([`crate::config::Clients::trusted`]):
    /// a job whose recorded client is one of them is sent as trusted, any other as untrusted.
    pub(crate) trusted: &'a BTreeSet<ClientName>,
}

impl StartClasses<'_> {
    /// No egress class reported and no client trusted, for a test whose starts do not look at
    /// either.
    #[cfg(test)]
    pub(crate) fn none() -> StartClasses<'static> {
        static NO_CLIENTS: BTreeSet<ClientName> = BTreeSet::new();
        StartClasses {
            egress_target: false,
            trusted: &NO_CLIENTS,
        }
    }
}

/// The start of the job `job` for its allocation `allocation`, to the host of `context`
/// (whose agent reports the ceiling `context` holds), and the one place a start is built: the
/// image (empty for a job of layers alone), the command then its arguments, the environment,
/// the files, what the allocation booked, the wall limit, the network level, the declared
/// ports, the isolation (left out of the wire for a contained job), and the layers, mounts and
/// host ports as the job's record holds them (each left out of the wire when empty, so a job
/// without them starts as before), keyed by the job id and the allocation id, and
/// the job's log sink when `context` has sinks (the host uploads live logs). The start is
/// checked as the agent checks it ([`JobStartSpec::validate`] and
/// [`JobStartSpec::require_pinned`]) before it is returned; a sink that fails the agent's check
/// ([`JobStartSpec::log_sink_checked`]) is left out and the start is sent without it, since a
/// sink never refuses a start.
///
/// A job that runs on the machine itself is sent only to a host whose agent reported
/// `host-jobs` ([`BeatContext::host_jobs`]), and one with layers, mounts or host ports only to
/// a host whose agent reported `layered-rootfs` ([`BeatContext::layered_rootfs`]), and a VM job
/// with mounts only to a host whose agent reported `vm-mounts` ([`BeatContext::vm_mounts`]),
/// its mounts carried in the start's `mounts` as a container job's are; a job that
/// requires a `mount-provider.<name>` capability is sent only to a host whose agent reported
/// each such key ([`BeatContext::mount_providers`]); a job that names an Xcode build (the
/// capability `xcode`) is sent only to a host whose agent listed that build
/// ([`BeatContext::xcodes`]), and its start carries it as `xcode`. A job that holds the
/// capability `fuse-device` (it asked for the FUSE device alone) carries `fuse_device`; placement
/// put it on a host whose agent reported that key, and an agent that did not refuses the start
/// (`fuse-device-not-allowed`). No start carries `fuse`: the job API cannot ask for that mode.
///
/// A job that runs in a VM (`spec.vm`) starts as [`StartKind::Vm`] with `image` the job's guest
/// image (`<name>@sha256:<hex>`); it is sent only to a host whose agent reported `vm.slots` of
/// at least one and an image of the same digest ([`BeatContext::vm_images`]), else it is
/// [`Unsendable::VmNotReported`]. Every other job starts as [`StartKind::Action`].
///
/// Every start carries the principal class of the job's client ([`PrincipalClass`]), and a start
/// of a job of the class `target` that runs in a container at the network level `allow-list`
/// carries the egress class `target` ([`EgressClass`]); it is sent only to a host whose agent
/// reported `egress-target=yes` ([`StartClasses::egress_target`]), else it is
/// [`Unsendable::EgressTargetNotReported`].
///
/// A start for a job that books a share carries its sizing ([`StartSizing`]): its size class and
/// which history gave its CPU and its memory, for the agent's journal.
///
/// # Errors
/// [`Unsendable`] says why it cannot be sent.
///
/// # Native jobs
/// A job that names an image runs it as a bundle, not a container, when [`runs_natively`]
/// says so: its operating system is macOS and it names no execution mode, or it names
/// `sandbox-exec` (as an older client does). Its start has `command` empty (the wire requires
/// it beside a `run`) and a `run` with no files, no environment of its own (the job's
/// environment stays in `env`, which the agent lays over the bundle's), no inputs and no
/// outputs, the network level mapped from the job's ([`run_network`], or `loopback_unix` for a
/// job with no network that holds the capability `unix-sockets`), `local_mounts` when the job
/// holds the capability `local-mounts`, and the program of [`bundle_program`]. Every other job
/// (one that names `container`, one of another or no operating system that names no mode, or
/// one with no image) is built as a container job, with the command then its arguments in
/// `command` and no `run`.
///
/// Every start, native or container, carries the job's operating system and architecture
/// (`os`, `arch`) when its constraints name a known system and architecture, so that an agent
/// that runs more than one platform can choose its runtime from them; a constraint that names
/// neither, or one this version does not know, leaves the field out. An agent from before the
/// fields skips them.
pub(crate) fn start_of(
    job: &JobRecord,
    allocation: &AllocationRecord,
    context: &BeatContext<'_>,
) -> Result<JobStartSpec, Unsendable> {
    let ceiling = context.ceiling;
    let spec = &job.spec;
    let isolation = isolation_of(job);
    if !isolation.is_contained() & !context.host_jobs {
        return Err(Unsendable::HostJobsNotReported);
    }
    if spec.uses_layered_rootfs() & !context.layered_rootfs {
        return Err(Unsendable::RootfsNotReported);
    }
    if spec.uses_vm_mounts() & !context.vm_mounts {
        return Err(Unsendable::VmMountsNotReported);
    }
    let unreported = spec
        .constraints
        .capabilities
        .keys()
        .filter(|key| is_mount_provider_key(key))
        .find(|key| !context.mount_providers.contains(key));
    if let Some(key) = unreported {
        return Err(Unsendable::MountProviderNotReported(key.clone()));
    }
    let xcode = spec.constraints.capabilities.get(XCODE).cloned();
    let listed = |build: &String| context.xcodes.contains(build);
    if !xcode.as_ref().is_none_or(listed) {
        return Err(Unsendable::XcodeNotReported(xcode.unwrap_or_default()));
    }
    if let Some(vm) = &spec.vm
        && !context
            .vm_images
            .iter()
            .any(|held| held.same_image(&vm.image))
    {
        return Err(Unsendable::VmNotReported(vm.image.to_string()));
    }
    let booked = match allocation.booked {
        Booked::WholeHost => whole_host(context.shape)?,
        Booked::Shape {
            accelerators: gpus @ 1..,
            ..
        } => return Err(Unsendable::GpuIndices(gpus)),
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes,
            accelerators: 0,
            open_files,
        } => BookedResources {
            cpu_millis,
            memory_bytes,
            disk_bytes: (disk_bytes > 0).then_some(disk_bytes),
            gpu_indices: Vec::new(),
            // A charge is booked only on a host that reports an open-file table.
            open_files: (open_files > 0).then_some(open_files),
        },
    };
    let network = job_network(spec.network);
    let ports: Vec<PortMap> = spec
        .ports
        .iter()
        .map(|port| PortMap {
            host: port.host,
            container: port.container,
        })
        .collect();
    let covered = ceiling.allows(network) & ports.iter().all(|port| ceiling.forwards(port.host));
    if !covered {
        return Err(Unsendable::AboveCeiling);
    }
    let files = spec
        .files
        .contents()
        .ok_or(Unsendable::FilesDigested)?
        .iter()
        .map(|(name, contents)| {
            String::from_utf8(contents.clone())
                .map(|contents| RunFile {
                    name: name.clone(),
                    contents,
                })
                .map_err(|_| Unsendable::FileNotText(name.clone()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let wall_ms = allocation
        .wall_limit_secs
        .unwrap_or(spec.wall_limit_secs)
        .checked_mul(1000)
        .ok_or(Unsendable::WallLimit)?;
    let attempt = crate::logs::attempt::Attempts::of(job).current;
    let log_sink = context
        .logs
        .and_then(|logs| logs.sink_for(context.host.as_str(), job.id.as_str(), attempt));
    let os = spec
        .constraints
        .os
        .as_deref()
        .and_then(|os| os.parse::<Os>().ok());
    let arch = spec
        .constraints
        .arch
        .as_deref()
        .and_then(|arch| arch.parse::<Arch>().ok());
    let native_image = spec
        .image
        .as_ref()
        .filter(|_| runs_natively(spec.constraints.exec, os));
    let (command, run) = match native_image {
        Some(image) => (Vec::new(), Some(run_of(spec, image.name()))),
        None => (
            spec.command.iter().chain(&spec.args).cloned().collect(),
            None,
        ),
    };
    let egress_class = match (job.class, network, native_image) {
        (JobClass::Target, Level::AllowList, None) => Some(EgressClass::Target),
        _ => None,
    };
    if egress_class.is_some() & !context.classes.egress_target {
        return Err(Unsendable::EgressTargetNotReported);
    }
    let trusted = job
        .client
        .as_ref()
        .is_some_and(|client| context.classes.trusted.contains(client));
    let principal = match trusted {
        true => PrincipalClass::Trusted,
        false => PrincipalClass::Untrusted,
    };
    let mut start = JobStartSpec {
        vm_outputs: spec
            .vm
            .as_ref()
            .map_or_else(Vec::new, |vm| vm.outputs.clone()),
        egress_class,
        principal: Some(principal),
        job_id: job.id.to_string(),
        allocation_id: allocation.allocation_id.to_string(),
        image: match &spec.vm {
            Some(vm) => vm.image.to_string(),
            None => spec
                .image
                .as_ref()
                .map(|image| format!("{}@{}", image.name(), image.digest()))
                .unwrap_or_default(),
        },
        command,
        run,
        os,
        arch,
        env: spec.env.clone(),
        files,
        booked,
        wall_ms,
        network,
        ports,
        log_sink,
        kind: match spec.vm {
            Some(_) => StartKind::Vm,
            None => StartKind::Action,
        },
        isolation,
        layers: spec.layers.clone(),
        mounts: spec.mounts.clone(),
        host_ports: spec.host_ports.clone(),
        placed_at_ms: job.placed_at.map(millis),
        fuse: false,
        fuse_device: spec.constraints.capabilities.contains_key(FUSE_DEVICE),
        xcode,
        sizing: sizing_of(job, allocation),
    };
    let sink_ok = start.log_sink_checked().is_ok();
    start.log_sink = start.log_sink.filter(|_| sink_ok);
    start
        .validate()
        .and_then(|()| start.require_pinned())
        .map_err(|error| Unsendable::Invalid {
            code: error.code(),
            field: error.field(),
        })?;
    Ok(start)
}

/// What the start says of where the booking came from, for the agent's journal: `None` for a
/// job that books the whole host. Otherwise the job's size class ([`class_name`]) and, for each
/// of CPU and memory, [`BookedFrom::Named`] when the job's own needs name it (non-zero), else
/// the history that sized the allocation ([`AllocationRecord::sized_from`]), or
/// [`BookedFrom::Unknown`] when the allocation records none.
fn sizing_of(job: &JobRecord, allocation: &AllocationRecord) -> Option<StartSizing> {
    let Needs::Shape(asked) = &job.spec.needs else {
        return None;
    };
    if allocation.booked == Booked::WholeHost {
        return None;
    }
    let sized = match allocation.sized_from {
        Some(SizedFrom::Class) => BookedFrom::Class,
        Some(SizedFrom::Fallback) => BookedFrom::Fallback,
        Some(SizedFrom::Cold) => BookedFrom::Cold,
        Some(SizedFrom::OverCap) => BookedFrom::OverCap,
        None => BookedFrom::Unknown,
    };
    let from = |named: u64| if named > 0 { BookedFrom::Named } else { sized };
    Some(StartSizing {
        class: Some(class_name(job)),
        cpu: from(asked.cpu_millis()),
        memory: from(asked.memory_bytes()),
    })
}

/// Whether a job of the execution mode `exec` and the operating system `os` that names an image
/// runs that image as a bundle, natively: `sandbox-exec` always (as an older client asks for
/// it), `container` never, and a job that names no mode when its system is macOS. The mode a
/// job names is honoured over its system, so a macOS job that names `container` (or that the
/// submit gave `container` for its layers or a remapped host port) stays a container job.
pub(crate) fn runs_natively(exec: Option<ExecMode>, os: Option<Os>) -> bool {
    match exec {
        Some(ExecMode::SandboxExec) => true,
        Some(ExecMode::Container) => false,
        None => os == Some(Os::Macos),
    }
}

/// The network level of a native job's [`RunSpec`]: none is off, an allow-list is on (limited
/// to the pool's packet filter), open is open.
fn run_network(policy: NetworkPolicy) -> NetworkLevel {
    match policy {
        NetworkPolicy::None => NetworkLevel::Off,
        NetworkPolicy::AllowList => NetworkLevel::On,
        NetworkPolicy::Open => NetworkLevel::Open,
    }
}

/// The run of a native job of the image named `image_name`: the program of [`bundle_program`], then the rest of the job's
/// command, then its arguments; nothing else (the job's environment stays in the start's `env`).
///
/// Its network is the job's ([`run_network`]), except that a job whose network is none and
/// that holds the capability `unix-sockets` ([`UNIX_SOCKETS`]) runs at `loopback_unix`, the
/// loopback interface and Unix sockets below its run directory; a job at another level keeps
/// its level, which already allows them. Its `local_mounts` is whether the job holds the
/// capability `local-mounts` ([`LOCAL_MOUNTS`]).
fn run_of(spec: &JobSpec, image_name: &str) -> RunSpec {
    let (program, rest) = bundle_program(spec, image_name);
    let unix_sockets = spec.constraints.capabilities.contains_key(UNIX_SOCKETS);
    let network = match spec.network {
        NetworkPolicy::None if unix_sockets => NetworkLevel::LoopbackUnix,
        policy => run_network(policy),
    };
    RunSpec {
        program,
        args: rest.iter().chain(&spec.args).cloned().collect(),
        env: Default::default(),
        cwd: String::new(),
        inputs: Vec::new(),
        outputs: Vec::new(),
        network,
        local_mounts: spec.constraints.capabilities.contains_key(LOCAL_MOUNTS),
    }
}

/// The program a native job runs, and the arguments of its command after the program.
///
/// With a command, its first entry is the program: kept as it is when it starts with `@bundle/`
/// or is an absolute path, else taken as the name of an entrypoint of the bundle (`@bundle/`
/// then the entry). With no command, the program is the bundle's default entrypoint, the one
/// named as the bundle (the last `/`-separated part of the image's name, without its tag), as
/// an OCI image's entrypoint runs when no command is given. A program the wire's grammar
/// refuses is left for [`JobStartSpec::validate`] to refuse.
fn bundle_program<'a>(spec: &'a JobSpec, image_name: &str) -> (String, &'a [String]) {
    match spec.command.split_first() {
        Some((first, rest)) => {
            let kept = first.starts_with(BUNDLE_PROGRAM_PREFIX) || first.starts_with('/');
            let program = if kept {
                first.clone()
            } else {
                format!("{BUNDLE_PROGRAM_PREFIX}{first}")
            };
            (program, rest)
        }
        None => {
            let base = image_name
                .rsplit_once('/')
                .map_or(image_name, |(_, last)| last);
            let bundle = base.split_once(':').map_or(base, |(bundle, _)| bundle);
            (format!("{BUNDLE_PROGRAM_PREFIX}{bundle}"), &[])
        }
    }
}

/// What an allocation of the whole host books: the CPU, memory and disk of `shape`, the
/// registry's shape of the host. A host with GPUs cannot be started on: a start names each
/// device by its index.
fn whole_host(shape: Option<&Resources>) -> Result<BookedResources, Unsendable> {
    let shape = shape.ok_or(Unsendable::NoHostShape)?;
    match shape.gpus() {
        0 => Ok(BookedResources {
            cpu_millis: shape.cpu_millis(),
            memory_bytes: shape.memory_bytes(),
            disk_bytes: (shape.disk_bytes() > 0).then_some(shape.disk_bytes()),
            gpu_indices: Vec::new(),
            open_files: None,
        }),
        gpus => Err(Unsendable::GpuIndices(gpus)),
    }
}

#[cfg(test)]
#[path = "job_start_tests.rs"]
mod tests;
