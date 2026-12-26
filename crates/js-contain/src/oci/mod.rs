//! The container runtime: each job in a fresh rootless sandbox made by `crun`, the only
//! container runtime this crate drives.
//!
//! Per job, from the daemon user's account, with nothing running as root and no
//! helper that unshares by itself (`crun` creates every namespace, so the only
//! AppArmor grant for user namespaces needed is the one `crun` ships with):
//!
//! 1. the image is fetched by an [`image::ImageSource`] (the caller's registry client) and
//!    unpacked once per digest into the node's image store ([`image`]), read-only
//!    afterwards;
//! 2. the lease's directories are given to the job's root by a helper container
//!    ([`helper`]);
//! 3. a bundle is written: `config.json` (`spec`) plus the lease's `hosts` and
//!    `hostname` files, with the capability set, masked paths and seccomp filter written
//!    out (`hardening`);
//! 4. `crun run` runs the bundle in the foreground (`crun`): its exit status is the
//!    job's, so there is no moment at which the container is stopped but its exit
//!    code is unknown. [`Oci::start`] runs it on a thread of the caller;
//!    [`Oci::start_supervised`] runs it in a supervisor process of its own (`supervise`)
//!    that outlives the caller and leaves an exit record;
//! 5. a helper container gives the directories back, the driver collects outputs from
//!    the upper layer, and the lease is removed.
//!
//! A host container ([`Isolation::Host`](crate::container::Isolation::Host)) is the
//! exception: `crun` runs it as the daemon (which must be root), in the host's namespaces,
//! with the host's `/` as its root and no mount, image root, helper or hand-over
//! (`host_spec`); only its cgroup, `<lease cgroup>/ctr`, is its own. `crun` prepares the
//! host's own `/dev` as it starts one, so its start holds the node's host start lock until
//! `crun` is past that step (`start_lock`): two host starts on a node never run it at once.
//!
//! **What the container sees:** the unpacked image, read-only, as `/`, or the root the
//! caller mounted ([`ContainerSpec::mounted_root`](crate::container::ContainerSpec::mounted_root),
//! an overlay of layers made with [`crate::job_fs`]), writable; the input root
//! as an overlay at [`ContainerSpec::exec_root`](crate::container::ContainerSpec::exec_root) (lower: the lease's input root; upper: the lease's
//! upper directory, which outputs are read from), or the host mount the caller put there in
//! its place; shared read-only trees
//! ([`SharedMount`](crate::container::SharedMount)) bound inside it; `/run` as a
//! size-limited `noexec` tmpfs mount; `/root` as a disk directory of the
//! lease (`spec::WRITABLE`); the host directories of
//! [`ContainerSpec::mounts`](crate::container::ContainerSpec::mounts) (the run's scratch,
//! the job's `/tmp` and `/var/tmp`, the job's mounts, the run's files) as binds, recursive
//! unless asked not, with `nosuid` and `nodev`, and `noexec` when asked; `/dev`, `/proc`, `/sys` and `/dev/shm` as for any container. The image's
//! tree is read-only; with it as the root, those are where a job writes besides the exec
//! root. A job holds no
//! capability, gains no privilege and writes no core dump (`hardening`, `spec`), and
//! [`Oci::verify_mounts`] reads the mounts back from the running container.
//!
//! **Ids:** inside the container, id 0 is the first subordinate id of the daemon user
//! ([`DaemonIds`]), the daemon user itself is not mapped, so
//! the inodes it owns (the cache's files, the shared trees) are `nobody`'s to the
//! job. The node needs one range of at least 65,536 subordinate ids in
//! `/etc/subuid` and `/etc/subgid`, and every directory from `/` down to the scratch
//! directory must be searchable by others (the container's ids are not the daemon
//! user's): [`Oci::new`] checks both.
//!
//! **Output:** the container's stdout and stderr are pipes the agent drains for as long as
//! the container lives, into a file a stream in the lease directory (capped) and a tail in
//! memory (`logs`). A supervisor process keeps them for a container it runs, and hands the
//! tail to whoever reads its exit record.
//!
//! **cgroups:** the container's cgroup is `<lease cgroup>/ctr`, made by `crun` in the
//! daemon's delegated subtree with the pids limit and `memory.oom.group=1`; the lease's
//! limits are the lease cgroup's (`crate::cgroup`). The container's cgroup has no
//! `memory.max`, and a `cpu.max` only to repeat an operator's CPU ceiling.

pub(crate) mod crun;
mod devices;
mod gc;
pub(crate) mod hardening;
pub mod helper;
mod host_spec;
pub mod image;
pub mod init;
mod install;
mod lease;
pub mod lock;
pub(crate) mod logs;
pub mod mounts;
mod pin;
pub(crate) mod spec;
mod start_lock;
pub mod supervise;
pub mod words;

#[cfg(test)]
mod fuse_spec_tests;
#[cfg(test)]
mod gc_tests;
#[cfg(test)]
mod host_lease_tests;
#[cfg(test)]
mod host_spec_tests;
#[cfg(test)]
mod loopback_tests;
#[cfg(test)]
mod parity_tests;
#[cfg(test)]
mod pin_fault_tests;
#[cfg(test)]
mod pin_tests;
#[cfg(test)]
mod rlimit_tests;
#[cfg(test)]
mod rootfs_spec_tests;
#[cfg(test)]
mod tests;

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use oci_spec::runtime::{LinuxIdMapping, LinuxIdMappingBuilder};

pub use crun::{EnvScrub, JobDrop, RunEnd};
pub use gc::GcReport;
pub use lease::{LeaseDirs, Owner, RESOLV_CONF, Reports};
pub use logs::{LogLimits, LogTail, StreamTail, stderr_path, stdout_path};
pub use supervise::{
    ExitRecord, Supervised, SupervisorId, end_supervisor, exit_record_path, read_exit_record,
    recorded_supervisor, supervisor_path,
};

/// The resolved seccomp section for `arch` (Go's name) and a job holding `caps`, as JSON.
/// Only the egress spike tests (`tests/egress_spike`) call this, so that they apply the
/// driver's own resolution of the pinned profile and not a copy of it.
///
/// # Errors
/// The text of the profile error (an architecture with no filter).
#[doc(hidden)]
pub fn seccomp_section(arch: &str, caps: &[&str]) -> Result<serde_json::Value, String> {
    let section = hardening::seccomp(arch, caps).map_err(|e| e.to_string())?;
    Ok(serde_json::to_value(section).expect("a seccomp section is JSON"))
}

use crate::subids::{DaemonIds, IdFiles, SubidError};

/// Where the OCI backend finds its runtime and the ids it maps.
#[derive(Clone, Debug)]
pub struct OciConfig {
    /// The OCI runtime, `crun`.
    pub runtime: PathBuf,
    /// This daemon's own binary, which a helper container runs in the modes of
    /// [`helper::HelperModes`] (descriptor-relative ownership changes that never follow a
    /// symlink, and the unpack of an image's layers). By default the running executable.
    pub daemon: PathBuf,
    /// Where the container sees its init (absolute, inside `/dev`): also its name in the
    /// process table.
    pub init_dest: String,
    /// The arguments that select those modes of `daemon`, and where it is bound.
    pub helper_modes: helper::HelperModes,
    /// Applied to every command line the backend starts (`crun` itself): the caller
    /// removes from the environment what no container runtime should inherit, such as the
    /// node's own credentials. By default it changes nothing.
    pub scrub_env: EnvScrub,
    /// The user database and subordinate id files the daemon user's ranges are read from.
    pub id_files: IdFiles,
    /// Whether to refuse a scratch directory some ancestor of which others cannot
    /// search. On by default; a test that runs a stand-in runtime as one user (so no
    /// other id needs to reach the lease) in a home directory closed to others turns it off.
    pub check_search: bool,
    /// The directories `newuidmap` and `newgidmap` are looked for in (`crun` runs them
    /// by name to map the container's ids). By default the daemon's `PATH`.
    pub id_tool_path: Option<std::ffi::OsString>,
    /// The `(uid, gid)` of the dedicated job user, when the daemon is not that user
    /// (a root daemon): the subordinate ranges the containers map are that user's, not
    /// the daemon's own. A root daemon (uid 0) must set it, to a uid and a gid that are
    /// not 0, and then every `crun` the backend starts runs as that user (`setgroups([])`,
    /// the gid, the uid, in that order, before the exec) with an environment of `PATH`
    /// (`id_tool_path`) and `HOME=/` only. By default `None`: the daemon's own user, which
    /// must not be root.
    pub job_user: Option<(u32, u32)>,
    /// How much of a job's output is kept (`logs`): by default 1 MiB of each stream in a
    /// file of the lease directory and the last 64 KiB of it in memory. The file cap is the
    /// default of a run; [`Oci::start`] and [`Oci::start_supervised`] take another for one run.
    pub logs: LogLimits,
    /// The `/etc/resolv.conf` of a container written with [`Oci::create`] (one whose network the
    /// host wires). By default [`RESOLV_CONF`]: one nameserver, loopback, which nothing listens
    /// on. A node whose jobs may have a network names the configured resolvers here, and only
    /// them. [`Oci::create_loopback`] always writes [`RESOLV_CONF`].
    pub resolv_conf: String,
    /// With `Some(limit)` the container's init does not start the job until the container's
    /// network namespace has a default route, and gives up after `limit` (whole seconds, 1 to
    /// 3600): the host wires the namespace from outside after the container is up
    /// ([`Oci::container_pid`]) and adds the route last. By default `None`: nothing is
    /// waited for (a namespace with loopback only). It applies to [`Oci::create`];
    /// [`Oci::create_loopback`] never waits.
    pub route_wait: Option<std::time::Duration>,
    /// Whether the backend must have the scratch directory alone ([`lock`]), as the
    /// `image-pull` verb does: it is refused ([`OciError::Locked`]) while any other backend
    /// uses the directory. By default `false`: agents share the directory.
    pub exclusive_scratch: bool,
    /// The directory the leases' directories are made in, when it is not the scratch
    /// directory: a lease `name` is then [`LEASE_PREFIX`] and `name` in it, a sibling of
    /// whatever else the directory holds (an agent that keeps a run's scratch directories
    /// there, and bounds a lease by the same project quota as the run's directory). The
    /// image store, the helpers' state and the lock stay in the scratch directory. By
    /// default `None`: a lease is a directory named `name` in the scratch directory.
    pub leases_in: Option<PathBuf>,
}

impl Default for OciConfig {
    fn default() -> Self {
        Self {
            runtime: PathBuf::from("/usr/bin/crun"),
            daemon: std::env::current_exe().unwrap_or_default(),
            id_files: IdFiles::system(),
            check_search: true,
            id_tool_path: std::env::var_os("PATH"),
            init_dest: init::DEFAULT_DEST.to_owned(),
            helper_modes: helper::HelperModes::default(),
            scrub_env: crun::no_scrub,
            job_user: None,
            logs: LogLimits::default(),
            resolv_conf: RESOLV_CONF.to_owned(),
            route_wait: None,
            exclusive_scratch: false,
            leases_in: None,
        }
    }
}

/// Whole seconds the init of a container with [`ContainerSpec::listen_ports`] waits for each
/// to be listening before it gives up (`js-init --wait-listen`), as long as it waits for a
/// route ([`OciConfig::route_wait`]): the daemon makes the listeners once `crun` names the
/// container's pid, which it asks for that long.
///
/// [`ContainerSpec::listen_ports`]: crate::container::ContainerSpec::listen_ports
pub const LISTEN_WAIT_SECS: u64 = 30;

/// The start of the name of a lease's directory when it is made beside other directories
/// ([`OciConfig::leases_in`]). A run id is `[A-Za-z0-9._-]` with a leading alphanumeric, so
/// no run's own directory is named like a lease's.
pub const LEASE_PREFIX: &str = ".lease-";

/// Which user namespace a container is made in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mapping {
    /// The daemon user is id 0 and the subordinate range starts at id 1
    /// ([`DaemonIds::setup_mappings`]): the namespace in which the daemon user's files
    /// are given to the job's ids and back.
    Setup,
    /// A job's: id 0 is the first subordinate id ([`DaemonIds::action_mappings`]).
    Action,
}

/// The pair of uid and gid mappings of a container.
pub type Mappings = (Vec<LinuxIdMapping>, Vec<LinuxIdMapping>);

impl DaemonIds {
    /// How many ids a job's namespace maps (a full 16-bit range).
    pub const ACTION_SIZE: u32 = 65_536;

    /// A job's namespace: ids `0..65536` to the subordinate range, the daemon user
    /// unmapped.
    pub fn action_mappings(&self) -> Mappings {
        (
            vec![range(0, self.sub_uid, Self::ACTION_SIZE)],
            vec![range(0, self.sub_gid, Self::ACTION_SIZE)],
        )
    }

    /// The setup namespace: id 0 is the daemon user, ids `1..=65536` the subordinate range
    /// (so every id of a job's namespace has one here, id `n` there being `n + 1`).
    pub fn setup_mappings(&self) -> Mappings {
        (
            vec![
                range(0, self.uid, 1),
                range(1, self.sub_uid, Self::ACTION_SIZE),
            ],
            vec![
                range(0, self.gid, 1),
                range(1, self.sub_gid, Self::ACTION_SIZE),
            ],
        )
    }

    /// The mappings of the namespace `which`.
    pub fn mappings(&self, which: Mapping) -> Mappings {
        match which {
            Mapping::Setup => self.setup_mappings(),
            Mapping::Action => self.action_mappings(),
        }
    }
}

fn range(container: u32, host: u32, size: u32) -> LinuxIdMapping {
    // All three fields are set, so the builder cannot fail.
    LinuxIdMappingBuilder::default()
        .container_id(container)
        .host_id(host)
        .size(size)
        .build()
        .unwrap_or_default()
}

/// Why the OCI backend cannot start on this node.
#[derive(Debug, thiserror::Error)]
pub enum OciError {
    /// The daemon user's subordinate id ranges are not usable.
    #[error(transparent)]
    Subids(#[from] SubidError),
    /// A directory on the way to the scratch directory is closed to others.
    #[error(
        "{0} is not searchable by others: the OCI backend's container ids are not the \
         daemon user's, and need to reach the lease directories (chmod o+x it)"
    )]
    NotSearchable(PathBuf),
    /// The OCI runtime or the daemon's own binary is not a file.
    #[error(
        "{0} is not a file: the OCI backend needs the OCI runtime and this daemon's own binary"
    )]
    NoRuntime(PathBuf),
    /// `newuidmap` or `newgidmap`, which `crun` runs to map a container's subordinate
    /// ids, is not usable.
    #[error(
        "{tool}: {why}; the OCI backend maps subordinate ids with newuidmap and newgidmap \
         (package uidmap), found on PATH and setuid root or holding file capabilities"
    )]
    IdTool {
        /// The tool that is not usable.
        tool: &'static str,
        /// Why not.
        why: String,
    },
    /// A backend that needs the scratch directory alone (`js-agent image-pull`) found it in
    /// use: another backend or pull holds the lock ([`lock::LOCK_FILE`]).
    #[error(
        "{}: {why}: is another js-agent or image-pull using this scratch directory?",
        path.display()
    )]
    Locked {
        /// The lock file.
        path: PathBuf,
        /// What the operating system said.
        why: String,
    },
    /// A directory or file of the backend's own state could not be prepared.
    #[error("{0}")]
    Prepare(String),
    /// The machine's architecture has no seccomp profile.
    #[error("this machine's architecture ({0}) has no seccomp profile")]
    Arch(String),
}

/// What went wrong with one step of a lease the OCI backend runs: a file, the
/// configuration, or `crun`. Shown as text where the lease code takes a `String`.
#[derive(Debug, thiserror::Error)]
pub enum JobError {
    /// A file operation failed.
    #[error("{}: {source}", path.display())]
    Io {
        /// The path the operation was about.
        path: PathBuf,
        /// What the operating system said.
        source: std::io::Error,
    },
    /// The bundle's configuration could not be built or written.
    #[error(transparent)]
    Spec(#[from] spec::SpecError),
    /// `crun` failed, in its own words.
    #[error("{0}")]
    Crun(String),
    /// A running container's mounts differ from its bundle ([`mounts::problems`]).
    #[error("mounts differ from the bundle: {}", .0.join("; "))]
    Mounts(Vec<String>),
}

impl From<String> for JobError {
    fn from(error: String) -> Self {
        Self::Crun(error)
    }
}

impl From<JobError> for String {
    fn from(error: JobError) -> Self {
        error.to_string()
    }
}

/// `result`, with the path it was about named in its error.
pub fn at<T>(path: &Path, result: std::io::Result<T>) -> Result<T, JobError> {
    result.map_err(|source| JobError::Io {
        path: path.to_owned(),
        source,
    })
}

/// The owner of `path`, not followed through a link, when it is a directory (`dir`) or a
/// regular file; none otherwise or when it is not there.
fn owner_of(path: &Path, dir: bool) -> Option<u32> {
    use std::os::unix::fs::MetadataExt as _;
    let meta = std::fs::symlink_metadata(path).ok()?;
    let kind = match dir {
        true => meta.is_dir(),
        false => meta.is_file(),
    };
    kind.then(|| meta.uid())
}

/// The OCI backend.
#[derive(Debug)]
pub struct Oci {
    crun: crun::Crun,
    daemon: PathBuf,
    modes: helper::HelperModes,
    init_dest: String,
    /// The container init (`init`), installed under the scratch directory.
    init: PathBuf,
    source: Arc<dyn image::ImageSource>,
    ids: DaemonIds,
    arch: &'static str,
    scratch: PathBuf,
    /// Where lease directories are made, when that is not `scratch`.
    leases_in: Option<PathBuf>,
    helper_root: PathBuf,
    images: image::Images,
    /// Held while the backend lives; released last.
    lock: lock::ScratchLock,
    helpers: AtomicU64,
    /// The cgroup helper containers are made under: the lease cgroups' parent, so what a
    /// helper uses is bounded by the node's jobs budget and `crun` makes (and kills,
    /// on its removal) no cgroup of its own choosing.
    cgroup_parent: String,
    logs: LogLimits,
    resolv_conf: String,
    /// Whole seconds the init waits for a default route; 0 for not at all.
    route_wait_secs: u64,
    /// The daemon's own uid and gid.
    own: (u32, u32),
    /// Reads a limit of the daemon's own process (`rustix::process::getrlimit` outside a
    /// test): a job's bundle is held to the daemon's hard limits (`lease::write_config`).
    getrlimit: fn(rustix::process::Resource) -> rustix::process::Rlimit,
}

/// The file a host lease's directory holds ([`Isolation::Host`]): written by the daemon with
/// the host container's bundle, into a lease directory of its own.
///
/// [`Isolation::Host`]: crate::container::Isolation::Host
pub const HOST_LEASE_MARKER: &str = "host-lease";

/// The uid `crun` runs as for a lease: the job user's (`job`) when the daemon drops to one,
/// unless the lease is a host lease, whose directory (owned by `lease_owner`) and
/// [`HOST_LEASE_MARKER`] in it (owned by `marker_owner`) are both the daemon's own (`own`);
/// the daemon's own otherwise. Each owner is none when the file is not there. The job user
/// cannot make a file in a directory the daemon owns, so it cannot have `crun` run as the
/// daemon for a lease it controls, and a contained lease's directory runs the job user's
/// `crun` whoever made it.
fn runs_as(
    job: Option<u32>,
    own: u32,
    (lease_owner, marker_owner): (Option<u32>, Option<u32>),
) -> u32 {
    match job {
        Some(_) if (lease_owner, marker_owner) == (Some(own), Some(own)) => own,
        Some(job) => job,
        None => own,
    }
}

impl Oci {
    /// The backend for the leases whose scratch directories are in `scratch`, fetching
    /// images with `source`.
    ///
    /// # Errors
    /// The daemon user has no suitable subordinate range, a directory on the way to
    /// `scratch` is closed to others, the runtime is missing, `newuidmap` or
    /// `newgidmap` is not usable, or the node's architecture has no seccomp profile.
    pub fn new(
        config: &OciConfig,
        source: Arc<dyn image::ImageSource>,
        scratch: &Path,
        cgroup_parent: &str,
    ) -> Result<Arc<Self>, OciError> {
        Self::on(
            config,
            source,
            scratch,
            cgroup_parent,
            std::env::consts::ARCH,
        )
    }

    /// [`Oci::new`] on a machine of architecture `rust_arch` (`std::env::consts::ARCH`).
    fn on(
        config: &OciConfig,
        source: Arc<dyn image::ImageSource>,
        scratch: &Path,
        cgroup_parent: &str,
        rust_arch: &str,
    ) -> Result<Arc<Self>, OciError> {
        let daemon = (
            rustix::process::getuid().as_raw(),
            rustix::process::getgid().as_raw(),
        );
        Self::on_as(config, source, scratch, cgroup_parent, rust_arch, daemon)
    }

    /// [`Oci::on`] for a daemon whose uid and gid are `(daemon_uid, daemon_gid)` (the
    /// process's own, except in a test, which cannot be root).
    fn on_as(
        config: &OciConfig,
        source: Arc<dyn image::ImageSource>,
        scratch: &Path,
        cgroup_parent: &str,
        rust_arch: &str,
        daemon: (u32, u32),
    ) -> Result<Arc<Self>, OciError> {
        let getrlimit = rustix::process::getrlimit;
        Self::on_with(
            config,
            source,
            scratch,
            cgroup_parent,
            rust_arch,
            daemon,
            getrlimit,
        )
    }

    /// [`Oci::on_as`] reading the daemon's own limits with `getrlimit` (rustix's, except in a
    /// test, which stands in for the limits of an agent the package started).
    fn on_with(
        config: &OciConfig,
        source: Arc<dyn image::ImageSource>,
        scratch: &Path,
        cgroup_parent: &str,
        rust_arch: &str,
        (daemon_uid, daemon_gid): (u32, u32),
        getrlimit: fn(rustix::process::Resource) -> rustix::process::Rlimit,
    ) -> Result<Arc<Self>, OciError> {
        let ids = run_ids(config, daemon_uid, daemon_gid)?;
        let job = crun::JobDrop::new(config.job_user, config.id_tool_path.as_deref(), daemon_uid);
        for program in [&config.runtime, &config.daemon] {
            if !program.is_file() {
                return Err(OciError::NoRuntime(program.clone()));
            }
        }
        for tool in ["newuidmap", "newgidmap"] {
            id_tool(tool, config.id_tool_path.as_deref())?;
        }
        let arch = hardening::profile_arch(rust_arch)
            .ok_or_else(|| OciError::Arch(rust_arch.to_owned()))?;
        at(scratch, std::fs::create_dir_all(scratch)).map_err(prepare)?;
        if config.check_search {
            search_check(scratch)?;
        }
        // Before anything below changes the directory, the sweep least of all.
        let how = if config.exclusive_scratch {
            lock::Use::Exclusive
        } else {
            lock::Use::Shared
        };
        let lock = lock::ScratchLock::take(scratch, how)?;
        let helper_root = scratch.join("oci-helper");
        at(
            &helper_root,
            helper::prepare_rootfs(&helper_root, &config.helper_modes.binary),
        )
        .map_err(prepare)?;
        let daemon =
            at(scratch, helper::install_daemon(scratch, &config.daemon)).map_err(prepare)?;
        let init = at(scratch, init::install(scratch)).map_err(prepare)?;
        let oci = Arc::new(Self {
            crun: crun::Crun::new(config.runtime.clone(), config.scrub_env, job),
            daemon,
            modes: config.helper_modes.clone(),
            init_dest: config.init_dest.clone(),
            init,
            source,
            ids,
            arch,
            scratch: scratch.to_owned(),
            leases_in: config.leases_in.clone(),
            helper_root,
            images: image::Images::new(scratch.join(image::IMAGES_DIR)),
            lock,
            helpers: AtomicU64::new(0),
            cgroup_parent: cgroup_parent.to_owned(),
            logs: config.logs,
            resolv_conf: config.resolv_conf.clone(),
            route_wait_secs: config
                .route_wait
                .map_or(0, |limit| limit.as_secs().clamp(1, 3600)),
            own: (daemon_uid, daemon_gid),
            getrlimit,
        });
        // The stages of an unpack under way in another agent are not leftovers: only a
        // backend that has the directory to itself sweeps them.
        if oci.lock.alone() {
            let leftovers = oci.images.sweep(&oci);
            leftovers.map_err(OciError::Prepare)?;
        } else {
            let shown = scratch.display();
            tracing::info!(%shown, "another backend is live: no stage sweep");
        }
        oci.lock.share()?;
        Ok(oci)
    }

    /// The drop to the job user that every program this backend starts gets, for a root
    /// daemon; the lease's keeper is started with it too
    /// ([`Keeper::watch_as`](crate::keeper::Keeper::watch_as)).
    #[must_use]
    pub fn job_drop(&self) -> Option<&JobDrop> {
        self.crun.job()
    }

    /// The daemon's own uid and gid: the owner of a host lease's directories
    /// ([`Isolation::Host`](crate::container::Isolation::Host)).
    #[must_use]
    pub fn own_ids(&self) -> (u32, u32) {
        self.own
    }

    /// The uid `crun` and the lease's supervisor run as for the lease directory `lease`: the
    /// job user's for a root daemon, unless `lease` is a host lease (the directory and its
    /// [`HOST_LEASE_MARKER`], a regular file, are both the daemon's own, [`Oci::own_ids`]),
    /// and then the daemon's; the daemon's for a daemon that is not root. Neither is followed
    /// through a link. Every call by a lease's name (a kill, a delete, a state ask) and the
    /// start of a host container run `crun` as this user.
    #[must_use]
    pub fn lease_user(&self, lease: &Path) -> u32 {
        runs_as(
            self.crun.job().map(JobDrop::uid),
            self.own.0,
            (
                owner_of(lease, true),
                owner_of(&lease.join(HOST_LEASE_MARKER), false),
            ),
        )
    }

    /// The driver whose commands run as [`Oci::lease_user`] for `lease`.
    pub(crate) fn crun_for(&self, lease: &Path) -> crun::Crun {
        if self.lease_user(lease) == self.own.0 {
            self.crun.as_daemon()
        } else {
            self.crun.clone()
        }
    }

    /// The source the image store fetches with.
    pub(crate) fn source(&self) -> &dyn image::ImageSource {
        &*self.source
    }

    /// The scratch directory of the lease `name`.
    fn lease(&self, name: &str) -> PathBuf {
        match &self.leases_in {
            Some(root) => root.join(format!("{LEASE_PREFIX}{name}")),
            None => self.scratch.join(name),
        }
    }

    /// Writes the helper bundle for `job`, to run as the container `id`, under `dir` and
    /// returns its path.
    fn helper_bundle(
        &self,
        dir: &Path,
        mapping: Mapping,
        id: &str,
        job: &helper::Job,
    ) -> Result<PathBuf, JobError> {
        let bundle = dir.join(format!("helper-{}", self.next()));
        at(&bundle, std::fs::create_dir_all(&bundle))?;
        let cgroup = format!("{}/{id}", self.cgroup_parent);
        let config = helper::config(&self.helper_root, &self.ids, mapping, &cgroup, job);
        let file = bundle.join("config.json");
        at(&file, std::fs::write(&file, spec::render(&config)?))?;
        Ok(bundle)
    }

    /// Makes `dir` `0700` and gives it to the account `crun` runs as (the job user of a root
    /// daemon; the daemon itself otherwise, for which this changes nothing): a helper's
    /// state and log are made in it by that account. The directory is opened without
    /// following a link and changed by its descriptor, so a path replaced by a link is
    /// refused, and what is given is what was opened.
    fn give_to_job_user(&self, dir: &Path) -> Result<(), JobError> {
        at(dir, chown_dir(dir, self.ids.uid, self.ids.gid))
    }

    /// A number unique to this node's run of the daemon.
    fn next(&self) -> u64 {
        self.helpers.fetch_add(1, Ordering::Relaxed)
    }

    /// The OCI id of a helper: unique per node and call.
    fn helper_id(&self, what: &str) -> String {
        format!("helper-{what}-{}-{}", std::process::id(), self.next())
    }

    /// Makes `dir`, where a helper's bundle, `crun` state and log go: `0700`, and the
    /// daemon's own until the bundle is written (a root daemon writes into no directory the
    /// job user owns: a job user's process could swap an entry for a link while root
    /// writes). [`Oci::give_work_dir`] hands it over afterwards. The directory above it is
    /// made searchable by others, whatever the umask. Every helper run starts here.
    fn state_dir(&self, dir: &Path) -> Result<(), JobError> {
        use std::os::unix::fs::PermissionsExt as _;
        at(dir, std::fs::create_dir_all(dir))?;
        let above = dir.parent().unwrap_or(dir);
        let search = std::fs::Permissions::from_mode(0o711);
        at(above, std::fs::set_permissions(above, search))?;
        // A directory of an earlier job of the same run is the job user's still: taken back.
        let (uid, gid) = (rustix::process::getuid(), rustix::process::getgid());
        at(dir, chown_dir(dir, uid.as_raw(), gid.as_raw()))
    }

    /// Gives `dir`, with its bundle written, to the user `crun` runs as: the job user when
    /// the daemon is root (which cannot otherwise write its state there), the daemon itself
    /// otherwise. Last, and by descriptor, `0700` ([`Oci::give_to_job_user`]).
    fn give_work_dir(&self, dir: &Path) -> Result<(), JobError> {
        self.give_to_job_user(dir)
    }

    /// A directory under the node's helper state for one job.
    fn job_dir(&self, what: &str) -> PathBuf {
        self.scratch
            .join("oci-helper-state")
            .join(self.helper_id(what))
    }

    /// Runs `job` in a helper container made in `dir` (a directory the bundle and the
    /// helper's state go in).
    async fn run_job(
        &self,
        dir: &Path,
        what: &str,
        mapping: Mapping,
        job: &helper::Job,
    ) -> Result<(), JobError> {
        self.state_dir(dir)?;
        let id = self.helper_id(what);
        let bundle = self.helper_bundle(dir, mapping, &id, job)?;
        self.give_work_dir(dir)?;
        let state = dir.join("helper-state");
        let result = self.crun.run_helper(&state, &id, &bundle).await;
        let _ = std::fs::remove_dir_all(&bundle);
        Ok(result?)
    }

    /// [`Oci::run_job`] in a directory of its own, removed after.
    async fn run_jobs(
        &self,
        what: &str,
        mapping: Mapping,
        jobs: &[helper::Job],
    ) -> Result<(), JobError> {
        let dir = self.job_dir(what);
        let mut result = Ok(());
        for job in jobs {
            result = self.run_job(&dir, what, mapping, job).await;
            if result.is_err() {
                break;
            }
        }
        let _ = tokio::fs::remove_dir_all(&dir).await;
        result
    }

    /// Unpacks the layer files `layers` of `blobs` into `stage/rootfs` in a container
    /// with a job's user namespace (`helper::unpack_job`).
    pub async fn unpack_layers(
        &self,
        stage: &Path,
        blobs: &Path,
        layers: &[String],
    ) -> Result<(), JobError> {
        let job = helper::unpack_job(&self.modes, &self.daemon, stage, blobs, layers);
        self.run_jobs("unpack", Mapping::Action, &[job]).await
    }

    /// Removes `dir` whatever ids own the files in it: the contents inside a helper
    /// container, then the (daemon-owned) directory. Blocking.
    pub fn remove_dir_blocking(&self, dir: &Path) -> Result<(), JobError> {
        let work = self.job_dir("rm");
        self.state_dir(&work)?;
        let id = self.helper_id("rm");
        let job = helper::remove_job(dir);
        let bundle = self.helper_bundle(&work, Mapping::Setup, &id, &job)?;
        self.give_work_dir(&work)?;
        let state = work.join("state");
        let ran = self.crun.run_helper_blocking(&state, &id, &bundle);
        let _ = std::fs::remove_dir_all(&work);
        ran?;
        at(dir, std::fs::remove_dir(dir))
    }

    /// [`Oci::remove_dir_blocking`] for the async threads.
    pub async fn remove_dir_async(&self, dir: &Path) -> Result<(), JobError> {
        let jobs = [helper::remove_job(dir)];
        self.run_jobs("rm", Mapping::Setup, &jobs).await?;
        at(dir, tokio::fs::remove_dir(dir).await)
    }
}

/// Makes the directory `dir` `0700` (first, so it is never open to others) and changes its
/// owner to `uid:gid`, through a descriptor opened without following a link, so the path is
/// resolved once.
pub(crate) fn chown_dir(dir: &Path, uid: u32, gid: u32) -> std::io::Result<()> {
    use rustix::fs::{Gid, Mode, Uid};
    let fd = rustix::fs::open(dir, crate::walk::DIRECTORY, Mode::empty())?;
    rustix::fs::fchmod(&fd, Mode::from_raw_mode(0o700))?;
    Ok(rustix::fs::fchown(
        &fd,
        Some(Uid::from_raw(uid)),
        Some(Gid::from_raw(gid)),
    )?)
}

fn prepare(error: JobError) -> OciError {
    OciError::Prepare(error.to_string())
}

/// Checks that every directory from `/` to `dir` can be searched by others.
fn search_check(dir: &Path) -> Result<(), OciError> {
    use std::os::unix::fs::PermissionsExt as _;
    let absolute = at(dir, std::fs::canonicalize(dir)).map_err(prepare)?;
    for ancestor in absolute.ancestors() {
        let meta = at(ancestor, std::fs::metadata(ancestor)).map_err(prepare)?;
        if meta.permissions().mode() & 0o001 == 0 {
            return Err(OciError::NotSearchable(ancestor.to_owned()));
        }
    }
    Ok(())
}

/// The ids the containers map: the job user's if `config` names one, else those of the
/// daemon `(daemon_uid, daemon_gid)`. Root is refused either way ([`SubidError::Root`]).
fn run_ids(
    config: &OciConfig,
    daemon_uid: u32,
    daemon_gid: u32,
) -> Result<crate::subids::DaemonIds, SubidError> {
    let (uid, gid) = config.job_user.unwrap_or((daemon_uid, daemon_gid));
    crate::subids::user_ids(&config.id_files, uid, gid)
}

/// Checks that `tool` is on `path`, runnable, and able to write a user namespace's id
/// maps: setuid, or holding file capabilities (as some distributions install it).
fn id_tool(tool: &'static str, path: Option<&std::ffi::OsStr>) -> Result<(), OciError> {
    use std::os::unix::fs::PermissionsExt as _;
    let refused = |why: String| OciError::IdTool { tool, why };
    let (found, meta) = std::env::split_paths(path.unwrap_or_default())
        .map(|dir| dir.join(tool))
        .find_map(|candidate| {
            let meta = std::fs::metadata(&candidate).ok()?;
            meta.is_file().then_some((candidate, meta))
        })
        .ok_or_else(|| refused("not found on PATH".to_owned()))?;
    let mode = meta.permissions().mode();
    // Both facts are read: either is enough.
    let setuid = mode & 0o4000 != 0;
    // The value is not wanted, only whether there is one: the size query answers that.
    let capable = rustix::fs::getxattr_query(&found, "security.capability").is_ok();
    if !(setuid | capable) {
        return Err(refused(format!(
            "{} is neither setuid nor holds file capabilities",
            found.display()
        )));
    }
    if mode & 0o111 == 0 {
        return Err(refused(format!("{} is not executable", found.display())));
    }
    Ok(())
}
