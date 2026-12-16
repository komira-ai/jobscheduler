//! The messages keyed by job id (design 3.2, 5.3 and 5.7): [`JobStartSpec`] and the stop that
//! go down in a reply, the [`HeldJob`]s and their [`JobResult`]s that go up in a heartbeat,
//! and the [`JobResultAck`] that answers one.
//!
//! They are the work messages of protocol major 1 and are announced by the
//! hello capability [`PER_JOB_CAPABILITY`] (see [`crate::protocol`]): a server sends a
//! `job_start` or `job_stop` only to an agent that reported it. A job start names no lease
//! and carries no time left in one: the wall limit is the job's own, counted by the agent
//! from the moment its container is made, so a start that waited in delivery is neither
//! shortened nor stretched. The pair of job id and allocation id names one placement of a
//! job; the allocation id is new at every placement.
//!
//! A job the agent started from a `job_start` is listed in `jobs` alone and its result in
//! `jobs[].result` alone. The `held` and `results` lists of a heartbeat stay on the wire
//! because every previous release sends and reads them; an agent of this release sends them
//! empty.

use std::collections::{BTreeMap, BTreeSet};

use js_types::{Arch, JobNetwork, Os, PortMap};
use serde::{Deserialize, Serialize};

use crate::check::{self, At};
use crate::class::{EgressClass, PrincipalClass};
use crate::command::Isolation;
use crate::error::{Rule, ValidationError};
use crate::files::{self, RunFile};
use crate::heartbeat::{Ack, HeldState, LogTail, Outcome};
use crate::image;
use crate::kind::StartKind;
use crate::limits;
use crate::log_sink::{self, LogReport, LogSink};
use crate::network;
use crate::refusal;
use crate::rootfs::{self, HostPort, JobMount, Layer};
use crate::run::RunSpec;
use crate::sizing::StartSizing;

/// The hello capability of an agent that takes [`crate::Command::JobStart`] and
/// [`crate::Command::JobStop`] and reports `jobs` and `retired_jobs` in its heartbeat. Its
/// value is `true`. An agent without it reads both commands as [`crate::Command::Unknown`],
/// so a server sends them only to a host that reports it.
pub const PER_JOB_CAPABILITY: &str = "per-job";

/// The hello capability of an agent that fences its job starts. Its value is `true`. The
/// fence of a start is the pair already on it, [`JobStartSpec::job_id`] and
/// [`JobStartSpec::allocation_id`]; no field is added for it. An agent that reports it
/// remembers the fences of the jobs it stopped, was told to stop or saw end (the newest of
/// them, a bounded number), keeps them in its state root across a restart, and runs
/// nothing for a start whose fence is among them (a stop that names no allocation retires
/// every fence of the job, but for a [`StopReason::Replaced`] one of a job whose ended
/// attempt the agent holds the fence of, which is for that attempt and retires nothing
/// more). The
/// same job id under a new allocation is a new fence and
/// runs. Such an agent also starts nothing after a bounded silence of the server: the jobs
/// it holds that wait to start are not started and their fences are retired, and the starts
/// that reach it while the silence lasts are refused. Its running jobs run on through the
/// silence, and are stopped only when it also reports [`SILENCE_BOUND_CAPABILITY`] and the
/// welcome set a silence limit. An agent without it promises none of this: it may judge a start by its job id
/// alone. A server tells the two apart by this capability; nothing else on the wire
/// changes.
pub const START_FENCE_CAPABILITY: &str = "start-fence";

/// The hello capability of an agent that can launch a job with [`Isolation::Host`] from a
/// [`JobStartSpec`]. Its value is `true`. `js-agent` reports it when it was started with
/// `--allow-host-jobs`, which only its crun runtime takes. An agent without
/// it would run a start's `isolation: host` as a contained job, since it ignores the field,
/// so a server sends a host start only to a host that reports it. Nothing else on the wire
/// changes.
pub const HOST_JOBS_CAPABILITY: &str = "host-jobs";

/// The hello capability of an agent that sends its next heartbeat at once when a reply says
/// [`crate::HeartbeatReply::beat_now`]. Its value is `true`. A server holds the reply to such
/// an agent's heartbeat open while it has nothing to send, for at most the heartbeat interval,
/// and answers it as soon as a job is placed on the host, so a start reaches the host without
/// waiting for its next heartbeat. An agent without it waits the interval after every reply,
/// so a server never holds its heartbeat: a held reply would stretch its interval.
pub const HELD_BEAT_CAPABILITY: &str = "held-beat";

/// The hello capability of an agent that stops its jobs before the server's silence limit.
/// Its value is `true`. A server that ends a silent host's jobs as lost tells such an agent
/// its limit in the welcome ([`crate::Welcome::silence_limit_ms`]), and ends the host's jobs
/// for its silence only at that limit and only while that welcome's session stands. The
/// agent counts the silence from the last welcome or heartbeat the server answered `200`,
/// also across a restart of its process (the count is kept in its state root), and before the
/// limit runs out by that count it stops every job it holds, so that none still runs once the
/// server has ended it and its client may run it again elsewhere. A server never ends for
/// silence a job of a host whose agent does not report it: such an agent may keep its running
/// jobs through any silence. Nothing else on the wire changes.
pub const SILENCE_BOUND_CAPABILITY: &str = "silence-bound";

/// The hello capability of an agent that admits a job start from the job service by the job
/// service's own placement. Its value is `true`. Such an agent does not refuse a
/// [`JobStartSpec`] (keyed by job id) for the summed CPU or memory bookings of the jobs it
/// holds; it still refuses a job larger than the machine, and still sums disk, GPUs and slots.
/// So a server may pack its host by measured load for CPU and memory. A host that does not
/// report it exactly `true` (an agent from before it) refuses a start whose CPU, memory or
/// disk bookings do not fit what the bookings it holds leave free, and a server packs it by
/// those sums.
pub const LOAD_ADMISSION_CAPABILITY: &str = "load-admission";

/// What the job's allocation booked on the host, which the agent enforces as the job's
/// limits. The ranges are those of [`crate::Limits`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BookedResources {
    /// Thousandths of a CPU core; above zero and at most [`limits::MAX_CPU_MILLIS`].
    pub cpu_millis: u64,
    /// Bytes of memory; above zero and at most [`limits::MAX_MEMORY_BYTES`].
    pub memory_bytes: u64,
    /// Bytes of scratch disk, when the allocation books them; above zero and at most
    /// [`limits::MAX_DISK_BYTES`] when present. Absent means the agent's own default, as
    /// for a run without `disk_bytes`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disk_bytes: Option<u64>,
    /// The GPU device indices the job may use: at most [`limits::MAX_GPUS`], each below it,
    /// none twice. A device is in at most one job.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub gpu_indices: Vec<u32>,
    /// The open files the allocation booked of the host's open-file table: the job's charge,
    /// which the processes of the job may hold together and each of them is limited to
    /// (`RLIMIT_NOFILE`, soft and hard); from [`limits::MIN_OPEN_FILES`] to
    /// [`limits::MAX_OPEN_FILES`] when present. Sent only to a host that reports an open-file
    /// table (`open-files-budget`); absent means the agent's own default, as from a server
    /// before the field, which an agent before it ignores.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open_files: Option<u64>,
}

impl BookedResources {
    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::range(
            at.field("booked.cpu_millis"),
            self.cpu_millis,
            1,
            limits::MAX_CPU_MILLIS,
        )?;
        check::range(
            at.field("booked.memory_bytes"),
            self.memory_bytes,
            1,
            limits::MAX_MEMORY_BYTES,
        )?;
        if let Some(disk) = self.disk_bytes {
            check::range(
                at.field("booked.disk_bytes"),
                disk,
                1,
                limits::MAX_DISK_BYTES,
            )?;
        }
        if let Some(open_files) = self.open_files {
            check::range(
                at.field("booked.open_files"),
                open_files,
                limits::MIN_OPEN_FILES,
                limits::MAX_OPEN_FILES,
            )?;
        }
        let gpus = at.field("booked.gpu_indices");
        check::count(gpus, self.gpu_indices.len(), limits::MAX_GPUS as usize)?;
        check::distinct(gpus, self.gpu_indices.iter())?;
        for index in &self.gpu_indices {
            check::range(gpus, u64::from(*index), 0, limits::MAX_GPUS - 1)?;
        }
        Ok(())
    }
}

/// The body of a job start: one placement of one job.
///
/// The `run`, `os` and `arch` of the one job definition are here as on a run start
/// ([`crate::JobSpec::run`]); a native body and a bundle are not carried. Fields a later
/// change adds, as optional fields: the network policy and the declared ports (the job
/// network change), the kind of start, the isolation, and the layers, mounts and host
/// ports of a job's file system (`docs/design/job-rootfs.md`), `fuse` and `fuse_device`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JobStartSpec {
    /// The job's id; the key of every idempotent step. The grammar of every id here
    /// (`[A-Za-z0-9._-]`, leading alphanumeric, at most [`limits::MAX_ID_LEN`] bytes).
    pub job_id: String,
    /// The id of the allocation this start is for, new at every placement of the job.
    pub allocation_id: String,
    /// The container image, pinned by a `sha256:` digest ([`JobStartSpec::require_pinned`]),
    /// in the grammar of [`crate::JobSpec::image`]. It may be empty (or absent) only when
    /// `layers` is not: the root is then the layers alone, with no image configuration. A
    /// start with neither is refused `invalid-job`. Left out of the text when empty, which
    /// only a start with layers may be.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub image: String,
    /// The program and its arguments after the image, as [`crate::JobSpec::args`]: at most
    /// [`limits::MAX_ARGS`] entries, no NUL. With an empty `image` there is no image
    /// command to follow, so the first entry is the program, an absolute path in the root
    /// held to the rules of a run's `program` (refused `invalid-program` naming `command`
    /// otherwise, and when there is none).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub command: Vec<String>,
    /// What runs from the image ([`RunSpec`]), as [`crate::JobSpec::run`]: checked by
    /// [`RunSpec::validate`], and `command` is then empty (refused `invalid-job` naming
    /// `command` otherwise). A Mac agent with a bundle store runs it from the bundle the
    /// image resolves to; any other agent answers it `run-unsupported`, as for a run start.
    /// Absent when there is none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run: Option<RunSpec>,
    /// The operating system of the image manifest the digest pins, as
    /// [`crate::JobSpec::os`]: the job's, which the server sends on every start, native or
    /// container, of a job that names one, so that an agent that runs more than one platform
    /// can choose its runtime from it. Absent when not given.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<Os>,
    /// The CPU architecture of the image manifest the digest pins, as
    /// [`crate::JobSpec::arch`], sent as `os` is. Absent when not given.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<Arch>,
    /// The environment, literal and not secret, held to the rules of a run's
    /// ([`RunSpec::env`]) by the one check, [`crate::check_env`], naming `env`: at most
    /// [`limits::MAX_ENV`] entries, names `[A-Za-z_][A-Za-z0-9_]*` and not reserved, values
    /// without NUL. A container agent sets it in the job's container over the image's own
    /// variables (a name in both takes the job's value); an agent whose runtime cannot
    /// carry it (the macOS native runtime) answers a start whose environment is not empty
    /// `failed_to_start` with [`refusal::ENV_UNSUPPORTED`] and runs nothing.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// Files the agent writes for the job before it starts, as [`crate::JobSpec::files`],
    /// with the same limits. Contents are secret.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<RunFile>,
    /// What the allocation booked, enforced as the job's limits.
    pub booked: BookedResources,
    /// The job's wall limit in milliseconds: above zero and at most
    /// [`limits::MAX_WALL_MS`]. The agent counts it on its monotonic clock from the moment
    /// the container is made.
    pub wall_ms: u64,
    /// How much network the job's container has, as [`crate::JobSpec::network`]: `none`
    /// (the default, left out), `allow-list` or `open`; an unknown level fails to decode. An
    /// agent refuses a start above its ceiling (`network-above-ceiling`) and never runs it
    /// with less. An agent that predates the field ignores it, so a server sends a level other
    /// than `none` only to a host whose hello reports a ceiling that covers it
    /// ([`crate::NetworkCeiling`]).
    #[serde(default, skip_serializing_if = "JobNetwork::is_none")]
    pub network: JobNetwork,
    /// The ports the job declares, as [`crate::JobSpec::ports`], with the same bounds; left
    /// out when there are none, and refused or forwarded as there.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ports: Vec<PortMap>,
    /// Where to upload the job's output while it runs ([`LogSink`]), sent only to a host
    /// that reported [`crate::LOG_UPLOAD_CAPABILITY`]; absent means no live logs. It is
    /// never part of the start's acceptance: a value that does not decode reads as absent,
    /// and [`JobStartSpec::validate`] does not look at it; [`JobStartSpec::log_sink_checked`]
    /// does. An agent that predates the field ignores it.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub log_sink: Option<LogSink>,
    /// What the start runs in ([`StartKind`]): absent for the agent's own runtime, `vm` for a
    /// fresh VM; an unknown value fails to decode. An agent that predates the field ignores
    /// it, so a server sends `vm` only to a host whose hello reports `vm.slots` and lists the
    /// start's `image` under `vm.image`. For a `vm` start `image` is the guest image
    /// (`<name>@sha256:<hex>`), not a container image, and `layers` are empty.
    #[serde(default, skip_serializing_if = "StartKind::is_action")]
    pub kind: StartKind,
    /// How the job is confined ([`Isolation`]): absent for `contained`, `host` for a job that
    /// runs on the machine itself; an unknown value fails to decode, so inside a reply that
    /// one start reads as [`crate::Command::Unknown`]. An agent that predates the field
    /// ignores it and would run the job contained, so a server sends `host` only to a host
    /// whose hello reports [`HOST_JOBS_CAPABILITY`].
    #[serde(default, skip_serializing_if = "Isolation::is_contained")]
    pub isolation: Isolation,
    /// Whether the job is given the FUSE device: `/dev/fuse` and `CAP_SYS_ADMIN` of the
    /// container's own user namespace (never of the host), with the io_uring system calls
    /// allowed; its network, `noNewPrivileges` and masked paths are as for any contained
    /// job. Absent for false. An agent that predates the field ignores it and runs the job
    /// without the device, whose mount then fails, so a server sends it only to a host whose
    /// hello reports `fuse-jobs` (`js_caps::FUSE_JOBS`). An agent that was not given the
    /// device by its operator refuses the start `fuse-jobs-not-allowed`. Not allowed with
    /// [`Isolation::Host`].
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub fuse: bool,
    /// Whether the job is given the FUSE device alone: `/dev/fuse` and its device rule, with
    /// no capability and the seccomp filter of any contained job, so the job mounts FUSE from
    /// a user namespace it makes itself. Absent for false. An agent that predates the field
    /// ignores it and runs the job without the device, so a server sends it only to a host
    /// whose hello reports `fuse-device` (`js_caps::FUSE_DEVICE`). An agent that was not given
    /// the device by its operator refuses the start `fuse-device-not-allowed`. Not allowed
    /// with [`Isolation::Host`] nor with `fuse` (one mode per start).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub fuse_device: bool,
    /// The read-only layers of the job's root, base first, above `image` (or in place of it,
    /// when `image` is empty); a later layer's file hides an earlier one's. With layers the
    /// root is writable and the writes are the job's own. At most [`limits::MAX_LAYERS`];
    /// left out when there are none, and the root is then `image` alone, read-only.
    ///
    /// This and the two fields below are sent only to a host that reports the capability
    /// `layered-rootfs` (`js_caps::LAYERED_ROOTFS`): an agent that predates them ignores
    /// them and would run the job on its image alone. None is allowed with
    /// [`Isolation::Host`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub layers: Vec<Layer>,
    /// What the job sees at paths of its file system ([`JobMount`]; host directories and
    /// trees of node-local providers), made after the root, parents before children. At most [`limits::MAX_MOUNTS`]; left out when there
    /// are none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mounts: Vec<JobMount>,
    /// Ports on the host's loopback ([`HostPort`]) the job reaches at ports of its own
    /// loopback, whatever its `network`. Not `ports`, which forward the other way. At most
    /// [`limits::MAX_PORTS`], each from 1 to 65535, none twice; left out when there are
    /// none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub host_ports: Vec<HostPort>,
    /// The server's Unix time in milliseconds at which it placed the job (the job record's
    /// `placed_at`). It is carried for the agent's start timeline only, which reads the time
    /// from placement to arrival; the agent decides nothing by it, and
    /// [`JobStartSpec::validate`] does not look at it. Absent when the server sends none; an
    /// agent that predates the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placed_at_ms: Option<u64>,
    /// The Xcode the job runs with, by its build id (`16C5032a`, [`crate::is_xcode_build`]):
    /// the agent runs the job with `DEVELOPER_DIR` set to the `Contents/Developer` of the
    /// installed Xcode of that build, and never through the host's `xcode-select`; a host
    /// that holds no Xcode of that build refuses the start
    /// [`refusal::XCODE_NOT_HELD`](crate::refusal::XCODE_NOT_HELD). Absent for a job that
    /// names none. An agent that predates the field ignores it, so a server sends it only to
    /// a host whose `xcode` capability ([`crate::limits::XCODE_CAPABILITY`]) lists the build.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub xcode: Option<String>,
    /// What the job's booking came from ([`StartSizing`]): its size class and which history
    /// gave its CPU and its memory. The agent writes it in its journal beside the booking and
    /// decides nothing by it. It is never part of the start's acceptance: a value that does
    /// not decode reads as absent, and [`JobStartSpec::validate`] does not look at it
    /// ([`StartSizing::checked`] does). Absent when the server sends none; an agent that
    /// predates the field ignores it.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub sizing: Option<StartSizing>,
    /// Which allow-list the job reaches at the level `allow-list` ([`EgressClass`]): absent
    /// for the host's (`--egress-allow`), `target` for the class `target`'s
    /// (`--egress-target-allow`). The server sends it only with the level `allow-list`, and
    /// only to a host whose hello reports [`crate::EGRESS_TARGET_CAPABILITY`]: an agent that
    /// predates the field ignores it and would give the job the host's list.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub egress_class: Option<EgressClass>,
    /// Whether the client that submitted the job is trusted ([`PrincipalClass`]), which the
    /// agent passes to the providers of the job's layers and mounts with each source. Absent
    /// when the server sends none; a provider reads a source without it as untrusted. An agent
    /// that predates the field ignores it, and its providers then see no class.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub principal: Option<PrincipalClass>,
    /// The files a VM start (kind `vm`) declares as its outputs, as absolute guest paths
    /// (`/work/.kbf-out/pack`): the agent copies each that lies below the target of the
    /// start's one read-write mount into that mount's host directory once the guest has
    /// ended, and records the finding `outputs-failed` for each it could not copy. At most
    /// [`limits::MAX_VM_OUTPUTS`], each a path in normal form, none twice; left out when
    /// there are none. Valid only on a start of kind `vm` (any other is refused
    /// `invalid-job` naming `vm_outputs`). An agent that predates the field ignores it and
    /// copies nothing, so a server sends it only to a host that reports `vm-mounts`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub vm_outputs: Vec<String>,
}

impl JobStartSpec {
    /// Checks the start: the ids, that an image or a layer is named and the image well
    /// formed, the command, the environment, the files, the booked resources, the wall
    /// limit, the declared ports, the layers, mounts and host ports
    /// ([`crate::rootfs`]), that a host start asks for no FUSE device, that a start asks for
    /// one FUSE mode at most, the Xcode build, and the declared outputs of a VM start. The
    /// server calls
    /// it before it sends a start and the agent before
    /// it acts on one, together with [`JobStartSpec::require_pinned`]. It does not look at
    /// `log_sink`: a sink never refuses a start ([`JobStartSpec::log_sink_checked`]).
    pub fn validate(&self) -> Result<(), ValidationError> {
        let at = At::new("job", refusal::INVALID_JOB);
        check::ident(at.field("job_id"), &self.job_id)?;
        check::ident(at.field("allocation_id"), &self.allocation_id)?;
        if self.image.is_empty() {
            self.check_imageless(at)?;
        } else {
            image::image(At::new("image", refusal::INVALID_IMAGE), &self.image)?;
        }
        check::args(at.field("command"), &self.command)?;
        if let Some(run) = &self.run {
            run.validate()?;
            if !self.command.is_empty() {
                return Err(at.field("command").fail(Rule::Inconsistent));
            }
        }
        crate::env::check_env("env", &self.env)?;
        files::validate_files(&self.files)?;
        self.booked.check(at)?;
        if self.wall_ms == 0 {
            return Err(ValidationError::new(
                "wall_ms",
                Rule::OutOfRange,
                refusal::WALL_TIME_NOT_POSITIVE,
            ));
        }
        check::range(at.field("wall_ms"), self.wall_ms, 1, limits::MAX_WALL_MS)?;
        network::check_ports(&network::JOB_PORTS, &self.ports)?;
        rootfs::check_layers(&self.layers)?;
        rootfs::check_mounts(&self.mounts)?;
        rootfs::check_host_ports(&self.host_ports, &self.ports)?;
        let rootfs = [
            self.layers.is_empty(),
            self.mounts.is_empty(),
            self.host_ports.is_empty(),
        ];
        if self.isolation == Isolation::Host && rootfs.contains(&false) {
            return Err(at.field("isolation").fail(Rule::Inconsistent));
        }
        if self.fuse && self.isolation == Isolation::Host {
            return Err(at.field("fuse").fail(Rule::Inconsistent));
        }
        if self.fuse_device & (self.fuse | (self.isolation == Isolation::Host)) {
            return Err(at.field("fuse_device").fail(Rule::Inconsistent));
        }
        self.check_vm_outputs(at)?;
        if let Some(build) = &self.xcode {
            check::token(
                at.field("xcode"),
                build,
                limits::MAX_XCODE_BUILD_LEN,
                check::ident_byte,
            )?;
        }
        Ok(())
    }

    /// The declared outputs of a VM start: at most [`limits::MAX_VM_OUTPUTS`] (`vm_outputs`,
    /// `invalid-job`), only on a start of kind `vm`, each as [`js_types::path::absolute`] has
    /// it and none twice.
    fn check_vm_outputs(&self, at: At) -> Result<(), ValidationError> {
        if self.vm_outputs.is_empty() {
            return Ok(());
        }
        let field = at.field("vm_outputs");
        if self.kind != StartKind::Vm {
            return Err(field.fail(Rule::Inconsistent));
        }
        check::count(field, self.vm_outputs.len(), limits::MAX_VM_OUTPUTS)?;
        let mut seen = BTreeSet::new();
        for output in &self.vm_outputs {
            check::path(field, js_types::path::absolute(output))?;
            if !seen.insert(output) {
                return Err(field.fail(Rule::Duplicate));
            }
        }
        Ok(())
    }

    /// A start with an empty image: it has layers (`image`, `invalid-job`), no `run`, which
    /// names its job by the image (`run`, `invalid-image`), and a command whose first entry
    /// is an absolute program (`command`, `invalid-program`).
    fn check_imageless(&self, at: At) -> Result<(), ValidationError> {
        if self.layers.is_empty() {
            return Err(at.field("image").fail(Rule::Empty));
        }
        if self.run.is_some() {
            return Err(At::new("run", refusal::INVALID_IMAGE).fail(Rule::Inconsistent));
        }
        let program = At::new("command", refusal::INVALID_PROGRAM);
        let Some(first) = self.command.first() else {
            return Err(program.fail(Rule::Empty));
        };
        check::path(program, js_types::path::absolute(first))
    }

    /// The start's [`LogSink`], checked: `Ok(None)` when there is none, and an error with
    /// [`refusal::INVALID_LOG_SINK`] naming the part (`log_sink.endpoint`, `log_sink.region`,
    /// `log_sink.bucket` or `log_sink.prefix`) when it is out of the form [`LogSink`] gives,
    /// or when its prefix does not end in this start's own job id and `/`. The server calls
    /// it before it sends a sink, and sends none when it fails; the agent calls it and, on an
    /// error, starts the job without a sink. It never refuses the start.
    ///
    /// # Errors
    ///
    /// The sink is malformed or names another job's prefix.
    pub fn log_sink_checked(&self) -> Result<Option<&LogSink>, ValidationError> {
        let Some(sink) = &self.log_sink else {
            return Ok(None);
        };
        let at = At::new("log_sink", refusal::INVALID_LOG_SINK);
        sink.check(at, &self.job_id).map(|()| Some(sink))
    }

    /// Checks that the image and every image layer are pinned by a `sha256:` digest, after
    /// [`JobStartSpec::validate`] has passed: a tag-only one is refused with
    /// [`refusal::IMAGE_DIGEST_REQUIRED`] naming `image` or `layers.image`, as for a run
    /// start. An empty image, which `validate` lets pass only beside layers, is not looked
    /// at.
    pub fn require_pinned(&self) -> Result<(), ValidationError> {
        if !self.image.is_empty() {
            image::pinned(
                At::new("image", refusal::IMAGE_DIGEST_REQUIRED),
                &self.image,
            )?;
        }
        rootfs::pin_layers(&self.layers)
    }
}

/// The result of one job, resent in every heartbeat (inside its [`HeldJob`]) until a
/// [`JobResultAck`] names the job. The fields and their bounds are those of
/// [`crate::RunResult`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JobResult {
    /// The job's id.
    pub job_id: String,
    /// The allocation the job was started under.
    pub allocation_id: String,
    /// How the job ended.
    pub outcome: Outcome,
    /// The exit status, when the job exited by itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    /// A refusal code or short text saying why, when the outcome is not a clean exit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// The end of what the job printed, when the agent could read it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_tail: Option<LogTail>,
    /// What the capture saw of each stream ([`LogReport`]), from a runtime that uploads live
    /// logs; absent otherwise. Never part of the result's acceptance: a value that does not
    /// decode reads as absent, [`JobResult::validate`] does not look at it, and
    /// [`JobResult::logs_report`] gives it only when it is consistent. A server from before
    /// the field ignores it.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub logs: Option<LogReport>,
    /// The code of an input the host provides that failed while the job ran:
    /// [`refusal::INPUT_UNREADABLE`] or [`refusal::HOST_PORT_LOST`], from an agent that
    /// reads a start's layers, mounts and host ports. The failure is then the host's,
    /// whatever the outcome and exit status, which are kept as they were. Absent otherwise,
    /// and left out of the text. An agent of this release on the `crun` runtime sets
    /// `host-port-lost` for a job that did not succeed after a restart at which a host port of
    /// it could not be offered again, and `input-unreadable` for a job that did not succeed
    /// and a host path of whose layers or mounts no longer answered once it ended. `detail`
    /// keeps its meaning beside it. A server from before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_failure: Option<String>,
    /// What the job's control group (on a Mac, its processes) used, when the agent could read
    /// it ([`JobUsage`]); absent otherwise, and left out of the text. Never part of the result's acceptance: a value
    /// that does not decode reads as absent and [`JobResult::validate`] does not look at it.
    /// A server from before the field ignores it, and a result from an agent from before it
    /// reads as absent here.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub usage: Option<JobUsage>,
    /// The job's CPU second by second over its run, as its host recorded it ([`CpuSeries`]):
    /// sent by an agent started with `--cpu-series` whose runtime samples the job's CPU, and
    /// absent otherwise, and left out of the text. Never part of the result's acceptance: a
    /// value that does not decode, or is not a well-formed series, reads as absent and leaves
    /// the rest of the result intact. A server from before the field ignores it, and a result
    /// from an agent from before it reads as absent here.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub cpu_series: Option<CpuSeries>,
    /// The job's non-file memory second by second over its run, as its host recorded it
    /// ([`MemorySeries`]): sent by an agent started with `--memory-series` whose runtime samples
    /// the job's memory, and absent otherwise, and left out of the text. Never part of the
    /// result's acceptance: a value that does not decode, or is not a well-formed series, reads
    /// as absent and leaves the rest of the result intact. A server from before the field
    /// ignores it, and a result from an agent from before it reads as absent here.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub memory_series: Option<MemorySeries>,
    /// Whether the kernel's OOM killer ended the job because its host ran short of memory,
    /// not for a memory limit inside its lease: set beside a `failed` outcome, whose exit
    /// status (137, a kill) it keeps, by an agent that tells the two kills apart (on the
    /// `crun` runtime, from the lease cgroup's `memory.events`). The server then ends the
    /// attempt for its host's memory and runs the job again on another host
    /// (`docs/design/memory-over-time.md`, build step 1a). Left out of the text when false.
    /// Never part of the result's acceptance: a value that is not a boolean reads as false.
    /// A server from before the field ignores it, and a result from an agent from before it
    /// reads as false, so its kill stays a plain failure.
    #[serde(
        default,
        skip_serializing_if = "std::ops::Not::not",
        deserialize_with = "lenient_flag"
    )]
    pub host_memory: bool,
}

/// Decodes an optional flag leniently ([`log_sink::lenient`]): a value that is not a boolean
/// reads as false, so it never fails the result around it.
fn lenient_flag<'de, D>(deserializer: D) -> Result<bool, D::Error>
where
    D: serde::Deserializer<'de>,
{
    log_sink::lenient(deserializer).map(|flag: Option<bool>| flag.unwrap_or(false))
}

/// What one job used while it ran, as its host read it from the job's control group once it
/// ended (a Mac, which runs a job as processes of its own account, from samples of those
/// processes and its supervisor's wait of the job). The first two numbers are measured; an agent that cannot read one of them sends no
/// [`JobUsage`] at all, so a zero is a measured zero and never an unknown. The two that
/// follow, the CPU peak and the swap peak are optional: each is absent for an agent from
/// before it and when the agent could not read that counter.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct JobUsage {
    /// The most memory the job's group held at once, in bytes (`memory.peak`). On a Mac the
    /// more of the most physical footprint the job's processes held together at one sample
    /// and the largest resident set one of them reached.
    pub peak_memory_bytes: u64,
    /// The CPU time the job's group used, in microseconds (`usage_usec` of `cpu.stat`), the
    /// unit of `cpu_usage_usec` in [`crate::LoadReport`]. On a Mac the user and system time
    /// of the job's processes and of those they waited for.
    pub cpu_usage_usec: u64,
    /// The job group's CPU throttle counters when it ended ([`CpuThrottle`]). Absent for an
    /// agent from before the field and when the counters could not be read; a value that does
    /// not decode reads as absent and leaves the rest of the usage intact.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub cpu_throttle: Option<CpuThrottle>,
    /// The time, in microseconds, some task of the job's group waited for a CPU (the `some`
    /// total of the group's `cpu.pressure`). Absent for an agent from before the field and
    /// when the counter could not be read. A value that does not decode reads as absent and
    /// leaves the rest of the usage intact.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub cpu_pressure_some_usec: Option<u64>,
    /// The most CPU the job's group used over any window of its run ([`CpuPeak`]). Absent for
    /// an agent from before the field and when the agent could not measure it; a value that
    /// does not decode reads as absent and leaves the rest of the usage intact.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub cpu_peak: Option<CpuPeak>,
    /// The most swap the job's group held at once, in bytes (`memory.swap.peak`): what
    /// `peak_memory_bytes`, which counts memory alone, leaves out of a job that the host's swap
    /// absorbed. Absent for an agent from before the field and when the counter could not be
    /// read (a kernel before 6.5, or one without swap accounting); a value that does not decode
    /// reads as absent and leaves the rest of the usage intact.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub peak_swap_bytes: Option<u64>,
    /// The most open files the job's processes held together at one sample (on a Mac, the
    /// descriptors of its account's processes, read at each poll): what its class's open-file
    /// charge is learned from. Absent for an agent from before the field and for a host that
    /// does not count them (Linux); a value that does not decode reads as absent and leaves
    /// the rest of the usage intact.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub peak_open_files: Option<u64>,
}

/// The most CPU a job's group used over any window of `window_usec` of its run, in
/// millicores: the largest `(usage_usec[i+k] - usage_usec[i]) * 1000 / elapsed` over the
/// agent's one-second samples of `cpu.stat`, with a five-second window. A run shorter than
/// the window reports its whole-run mean, with the window its wall time.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CpuPeak {
    /// The peak, in millicores (1000 is one CPU busy for the whole window).
    pub millicores: u64,
    /// The window it was measured over, in microseconds.
    pub window_usec: u64,
}

/// The most points a [`CpuSeries`] holds.
pub const CPU_SERIES_MAX_POINTS: usize = 128;

/// The points of a [`CpuSeries`] in one core: a point is in sixteenths of a core.
pub const CPU_SERIES_POINTS_PER_CORE: u64 = 16;

/// A job's CPU over its run (the design of komira-ai/jobscheduler#1033, section 3): at most
/// [`CPU_SERIES_MAX_POINTS`] points, each the mean CPU of the job's group over
/// `granularity_secs` seconds of its run, in order from its start.
///
/// The series starts at one second a point. Each time a run outlasts its points, neighbouring
/// points are combined in pairs by their mean and the granularity doubles, so a run of up to
/// 128 s is kept at 1 s a point, up to 256 s at 2 s, up to 512 s at 4 s, and so on. The last
/// point covers what is left of the run after the others (`run_usec` less
/// `granularity_secs` for each point before it) and is its mean over that time. CPU between
/// two of the agent's samples of `cpu.stat` is spread evenly over the time between them.
///
/// It decodes only when well formed: `granularity_secs` a power of two and at most
/// [`CPU_SERIES_MAX_POINTS`] points; anything else fails to decode (and so, inside a
/// [`JobResult`], reads as absent).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "CpuSeriesText")]
pub struct CpuSeries {
    /// The seconds each point covers: 1, 2, 4, 8 and so on.
    pub granularity_secs: u32,
    /// The mean CPU of each span of the run, in sixteenths of a core
    /// ([`CPU_SERIES_POINTS_PER_CORE`]); 16 is one core busy for the whole span.
    pub points: Vec<u16>,
    /// The job's run as the agent measured it, in microseconds of its monotonic clock: from
    /// the moment its container was made (or, for a `partial` series, from the agent's first
    /// sample of it) to its last sample, when it had ended.
    pub run_usec: u64,
    /// Whether the series misses the start of the run: a run the agent adopted after a
    /// restart of its own, whose series starts at its first sample after the restart. Left
    /// out when false.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub partial: bool,
}

/// A [`CpuSeries`] as text, before it is checked.
#[derive(Deserialize)]
struct CpuSeriesText {
    granularity_secs: u32,
    points: Vec<u16>,
    run_usec: u64,
    #[serde(default)]
    partial: bool,
}

impl TryFrom<CpuSeriesText> for CpuSeries {
    type Error = String;

    fn try_from(text: CpuSeriesText) -> Result<Self, Self::Error> {
        if !text.granularity_secs.is_power_of_two() {
            return Err(format!(
                "granularity_secs {} is not a power of two",
                text.granularity_secs
            ));
        }
        if text.points.len() > CPU_SERIES_MAX_POINTS {
            return Err(format!(
                "{} points, more than {CPU_SERIES_MAX_POINTS}",
                text.points.len()
            ));
        }
        Ok(Self {
            granularity_secs: text.granularity_secs,
            points: text.points,
            run_usec: text.run_usec,
            partial: text.partial,
        })
    }
}

/// The most points a [`MemorySeries`] holds.
pub const MEMORY_SERIES_MAX_POINTS: usize = 128;

/// The bytes of one unit of a [`MemorySeries`] point: one MiB.
pub const MEMORY_SERIES_BYTES_PER_POINT: u64 = 1 << 20;

/// A job's non-file memory over its run: at most [`MEMORY_SERIES_MAX_POINTS`] points, each the
/// most the job's group held over `granularity_secs` seconds of its run, in order from its
/// start, in MiB rounded up ([`MEMORY_SERIES_BYTES_PER_POINT`]).
///
/// Non-file memory is `memory.current - (file - shmem) - slab_reclaimable` of the group's
/// `memory.stat`: its anonymous memory, the kernel memory the kernel cannot free and its shared
/// memory and tmpfs pages, which the kernel cannot drop, and none of the page cache of the files
/// it read or of its reclaimable slab, which it can (an agent of an earlier release counts the
/// reclaimable slab as held). A series that `counts_swap` adds the group's pages in swap to
/// it, which `memory.current` leaves out and the job still holds. On a Mac, which runs a job as
/// the processes of an account, it is their physical footprint together, which counts no file
/// page either. The agent samples it about once a second while the job runs.
///
/// The series starts at one second a point. Each time a run outlasts its points, neighbouring
/// points are combined in pairs by their maximum and the granularity doubles, as a
/// [`CpuSeries`] doubles, so the largest point is the most any sample saw. A point holds the
/// samples taken in its span; a span with no sample (a pause of the agent) holds the last
/// sample before it, so a gap never reads as nothing held.
///
/// It decodes only when well formed: `granularity_secs` a power of two and at most
/// [`MEMORY_SERIES_MAX_POINTS`] points; anything else fails to decode (and so, inside a
/// [`JobResult`], reads as absent).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "MemorySeriesText")]
pub struct MemorySeries {
    /// The seconds each point covers: 1, 2, 4, 8 and so on.
    pub granularity_secs: u32,
    /// The most non-file memory of each span of the run, in MiB rounded up.
    pub points: Vec<u32>,
    /// The job's run as the agent measured it, in microseconds of its monotonic clock: from
    /// the moment its container was made (or, for a `partial` series, from the agent's first
    /// sample of it) to its last sample.
    pub run_usec: u64,
    /// Whether the series misses the start of the run: a run the agent adopted after a
    /// restart of its own, whose series starts at its first sample after the restart. Left
    /// out when false.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub partial: bool,
    /// Whether each point counts the job's pages in swap as well: on Linux the group's
    /// `memory.swap.current`, with a page in zswap counted at its whole size and once. Set by
    /// the crun runtime of an agent from this field on, whose points are the most the job
    /// held in memory and in swap together; the server then takes their largest as what the
    /// run held, and adds no swap peak to it. Left out when false: a series of an agent from
    /// before the field, and a Mac's, counts no swap. A server from before the field ignores
    /// it and adds the run's swap peak to the largest point, so a run that swapped is taken
    /// as holding more than it did, by at most that peak.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub counts_swap: bool,
}

/// A [`MemorySeries`] as text, before it is checked.
#[derive(Deserialize)]
struct MemorySeriesText {
    granularity_secs: u32,
    points: Vec<u32>,
    run_usec: u64,
    #[serde(default)]
    partial: bool,
    #[serde(default)]
    counts_swap: bool,
}

impl TryFrom<MemorySeriesText> for MemorySeries {
    type Error = String;

    fn try_from(text: MemorySeriesText) -> Result<Self, Self::Error> {
        if !text.granularity_secs.is_power_of_two() {
            return Err(format!(
                "granularity_secs {} is not a power of two",
                text.granularity_secs
            ));
        }
        if text.points.len() > MEMORY_SERIES_MAX_POINTS {
            return Err(format!(
                "{} points, more than {MEMORY_SERIES_MAX_POINTS}",
                text.points.len()
            ));
        }
        Ok(Self {
            granularity_secs: text.granularity_secs,
            points: text.points,
            run_usec: text.run_usec,
            partial: text.partial,
            counts_swap: text.counts_swap,
        })
    }
}

/// The CPU throttle counters of a job's group: `nr_periods` and `nr_throttled` of its
/// `cpu.stat` when it ended. `periods` 0 means the group had no `cpu.max`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CpuThrottle {
    /// The scheduling periods the group lived through (`nr_periods`).
    pub periods: u64,
    /// The periods among them in which the group was throttled (`nr_throttled`).
    pub throttled_periods: u64,
}

impl JobResult {
    /// Checks the ids, the detail, the input failure, the log tail and that the exit
    /// status agrees with the outcome, as [`crate::RunResult::validate`] does for a run. It
    /// does not look at `logs`. The input failure is bounded as `detail` is; its code is not
    /// checked against a list, so a code a later agent adds still reaches the server.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("jobs", refusal::INVALID_HEARTBEAT))
    }

    /// The result's [`LogReport`] when it has one in which neither stream dropped more
    /// bytes than it had; `None` otherwise, and a server then stores nothing of it.
    #[must_use]
    pub fn logs_report(&self) -> Option<&LogReport> {
        self.logs.as_ref().filter(|report| report.consistent())
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::ident(at.field("jobs.result.job_id"), &self.job_id)?;
        check::ident(at.field("jobs.result.allocation_id"), &self.allocation_id)?;
        let detail = at.field("jobs.result.detail");
        check::opt_text(detail, self.detail.as_ref(), limits::MAX_DETAIL_LEN)?;
        let input_failure = at.field("jobs.result.input_failure");
        let code = self.input_failure.as_ref();
        check::opt_text(input_failure, code, limits::MAX_DETAIL_LEN)?;
        if let Some(tail) = &self.log_tail {
            let streams = [
                (at.field("jobs.result.log_tail.stdout"), &tail.stdout),
                (at.field("jobs.result.log_tail.stderr"), &tail.stderr),
            ];
            for (field, text) in streams {
                if text.len() > limits::MAX_LOG_STREAM_LEN {
                    return Err(field.fail(Rule::TooLong));
                }
            }
        }
        let exit = at.field("jobs.result.exit_code");
        match (self.outcome, self.exit_code) {
            (Outcome::Succeeded, Some(code)) if code != 0 => Err(exit.fail(Rule::Inconsistent)),
            (Outcome::Failed | Outcome::FailedToStart, Some(0)) => {
                Err(exit.fail(Rule::Inconsistent))
            }
            _ => Ok(()),
        }
    }
}

/// A job the agent holds, keyed by job id. A job stays listed until its container and
/// scratch are gone and its result is acknowledged.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeldJob {
    /// The job's id.
    pub job_id: String,
    /// Where the job is.
    pub state: HeldState,
    /// The job's result, once it has ended, until a [`JobResultAck`] names the job.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<JobResult>,
    /// The memory the running job holds now, in bytes: the last point of the memory series
    /// its runtime has recorded of it so far ([`JobResult::memory_series`], sampled at the
    /// runtime's polls of its container: on Linux the non-file memory of its control group,
    /// `memory.current - (file - shmem) - slab_reclaimable`, plus its pages in swap for a
    /// series that [counts swap](MemorySeries::counts_swap); on a Mac the physical footprint
    /// of its processes),
    /// the most it held in the series' last span, a MiB a point. Sent only while the job is
    /// [`HeldState::Running`] and its runtime records its memory; the agent takes no new
    /// sample for it. Telemetry, not checked: a value that is not a `u64` reads as absent and
    /// never fails the heartbeat around it. Absent from an agent from before the field, and a
    /// server from before it ignores it.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "log_sink::lenient"
    )]
    pub memory_bytes: Option<u64>,
}

impl HeldJob {
    /// Checks the job id and the result; a result names the job it is listed under.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("jobs", refusal::INVALID_HEARTBEAT))
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::ident(at.field("jobs.job_id"), &self.job_id)?;
        let Some(result) = &self.result else {
            return Ok(());
        };
        result.check(at)?;
        if result.job_id != self.job_id {
            return Err(at.field("jobs.result.job_id").fail(Rule::Inconsistent));
        }
        Ok(())
    }
}

/// The job listing of a heartbeat: at most [`limits::MAX_HELD`] jobs, no job id twice.
pub(crate) fn check_jobs(at: At, jobs: &[HeldJob]) -> Result<(), ValidationError> {
    let listed = at.field("jobs");
    check::count(listed, jobs.len(), limits::MAX_HELD)?;
    for job in jobs {
        job.check(at)?;
    }
    check::distinct(listed, jobs.iter().map(|job| job.job_id.as_str()))
}

/// A list of job ids (`retired_jobs` of a heartbeat, `retired_acks` of a reply): at most
/// [`limits::MAX_HELD`] ids, each a good id, none twice.
pub(crate) fn check_ids(at: At, ids: &[String]) -> Result<(), ValidationError> {
    check::count(at, ids.len(), limits::MAX_HELD)?;
    for id in ids {
        check::ident(at, id)?;
    }
    check::distinct(at, ids.iter())
}

/// The server's verdict on the result of one job; the agent then drops the result. The
/// verdicts are the [`Ack`]s of a run's result, with the same meaning; an
/// [`Ack::Unknown`] keeps the result.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JobResultAck {
    /// The job the result was for.
    pub job_id: String,
    /// The verdict.
    pub ack: Ack,
}

/// Why the server sends a [`crate::Command::JobStop`]: each is a record the server holds of
/// the job (or, for the last two, of its own hold of a job it holds no record of), never the
/// absence of one. A job the server holds no record of is not stopped for that; it is named in
/// [`crate::HeartbeatReply::unknown_jobs`] instead and keeps running.
///
/// The agent stops the job whatever the reason, and an agent from before the field ignores
/// it: the reason is what the agent tells its operator, never a second rule of what to stop.
/// It only says which fences a stop of a job the agent does not hold retires: every fence of
/// the job, but for a [`StopReason::Replaced`] stop of a job whose ended attempt the agent
/// fenced, which is for that attempt alone.
/// A reason this version does not know reads as [`StopReason::Unknown`], so a stop from a
/// newer server is still a stop.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StopReason {
    /// The job's client cancelled it.
    Cancelled,
    /// The server holds the job's end, or the end of the attempt this host ran (a retry
    /// ended it, a start timeout, a loss).
    Ended,
    /// The server holds that the attempt of the job on this host ended and the job was sent
    /// back to the queue, or placed again elsewhere: the copy this host runs is an old one.
    Replaced,
    /// The server holds no record of the job, and the host has listed it for longer than the
    /// most any job may run (the server's `max_job_wall`).
    OrphanExpired,
    /// The server holds no record of the job, and an operator ended it on this host.
    Operator,
    /// A reason this version does not know.
    #[serde(other)]
    Unknown,
}

/// The `job_acks` of a reply: at most [`limits::MAX_RESULTS`], each a good job id, none
/// twice.
pub(crate) fn check_job_acks(at: At, acks: &[JobResultAck]) -> Result<(), ValidationError> {
    let field = at.field("job_acks");
    check::count(field, acks.len(), limits::MAX_RESULTS)?;
    for ack in acks {
        check::ident(field, &ack.job_id)?;
    }
    check::distinct(field, acks.iter().map(|ack| ack.job_id.as_str()))
}
