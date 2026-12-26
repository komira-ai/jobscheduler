//! What the caller tells the runtime about one job's container: [`ContainerSpec`], the
//! [`ContainerLimits`] it gets, and how it [`Ended`]. The OCI backend ([`crate::oci`])
//! turns the spec into a bundle for `crun`.

use std::path::{Path, PathBuf};

/// The uid and gid a job runs as inside its container: a fixed unprivileged id, as an
/// job runs on a worker that does not give it root. Rootless, the namespace maps
/// container ids `0..65536` to the daemon user's subordinate range, so this id is
/// subordinate id 1000 of that range, and permission checks are real: a mode-0 file is
/// refused, a directory the job does not own cannot be written.
pub const ACTION_ID: u32 = 1000;

/// The owner, in the setup namespace ([`crate::oci::Mapping::Setup`]), of a lease's overlay
/// directories while its container may run: [`ACTION_ID`] there, which is
/// `ACTION_ID + 1` (the setup namespace maps the daemon user to 0 and the range from 1).
/// The container cannot write under a directory whose owner it does not map, or does not
/// run as, so without this the job could write nothing under the exec root (the
/// overlay refuses with `EACCES`).
pub const CONTAINER_OWNER: &str = "1001:1001";

/// The owner, in the same namespace, of the overlay directories once the container has
/// stopped: id 0 there is the daemon's own user, so the driver reads every output (an
/// job's `0600` file or `0700` directory among them) and removes the scratch itself.
pub const DAEMON_OWNER: &str = "0:0";

/// The per-container limits every job's container is created with. Each is written
/// into the bundle explicitly, so no default of the runtime changes what a job gets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ContainerLimits {
    /// The container's `pids.max`, its tasks (threads included).
    pub pids: u64,
    /// The size of the container's `/dev/shm` tmpfs, in MiB.
    pub shm_mib: u64,
    /// `RLIMIT_NOFILE`, soft and hard ([`ContainerLimits::within_nofile`] cuts it to the
    /// daemon's own hard limit, so [`NOFILE_HIGH`], the default, gives a job the daemon's
    /// limit). Rootless, it cannot exceed the daemon's own hard limit: the job user's `crun`
    /// inherits it and cannot raise it. The limit is per process; what all of a job's open
    /// files hold is kernel memory charged to its lease's memory cgroup
    /// (docs/design/linux-job-open-files.md).
    pub nofile: u64,
    /// `RLIMIT_NPROC`, soft and hard ([`ContainerLimits::within_nproc`] cuts it to the
    /// daemon's own hard limit). Rootless, the daemon cannot raise a hard limit and the
    /// kernel counts every job's processes against the daemon user's limit, so that limit
    /// bounds all jobs together. A root daemon can raise it, and the job's processes count
    /// against the job user's limit, not the daemon's; either way the `pids` of each lease
    /// is the per-job bound.
    pub nproc: u64,
    /// The size of the container's `/run` tmpfs, in MiB. Its `/tmp` and `/var/tmp` are the
    /// caller's host mounts ([`ContainerSpec::mounts`]), on disk.
    pub run_mib: u64,
    /// The operator's CPU ceiling of the lease ([`CpuCeiling`](crate::CpuCeiling)), in
    /// thousandths of a core, written on the container's own cgroup as `cpu.max`
    /// ([`cpu_max`](crate::cpu_ceiling::cpu_max)) so that a tool that sizes itself from it
    /// reads the ceiling; the lease's own `cpu.max` is the bound. `None` (the default, no
    /// ceiling), or `Some(0)`, writes none: the CPU booking is then the lease's
    /// [`cpu_weight`](crate::cgroup::cpu_weight) alone, and the job reads `max` and sizes
    /// itself to the CPUs it may run on.
    pub cpu_ceiling_millis: Option<u64>,
}

/// The `RLIMIT_NPROC` a job is given unless the caller says otherwise: the kernel's
/// largest pid (`PID_MAX_LIMIT` on a 64-bit machine), so that the lease's `pids.max` is
/// the only bound on a job's processes. A rootless daemon cannot raise a hard limit above
/// its own (`own_hard_limit`; a root daemon, holding `CAP_SYS_RESOURCE`, can), so
/// [`ContainerLimits::within_nproc`] cuts this to what the daemon may give: a cap at the
/// agent's own hard limit, harmless for a root agent.
pub const NPROC_HIGH: u64 = 4_194_304;

/// The `RLIMIT_NOFILE` a job is given unless the caller says otherwise: the kernel's largest
/// `fs.nr_open` (`sysctl_nr_open_max`, `INT_MAX` rounded down to a multiple of 64 on a 64-bit
/// machine), above which `setrlimit` refuses any open-file limit.
/// [`ContainerLimits::within_nofile`] cuts it to the daemon's own hard limit, which the kernel
/// already holds to the host's `fs.nr_open`, so a job gets the agent's real limit (the
/// package's unit sets it, `LimitNOFILE=`) and never a number of this crate's choosing.
pub const NOFILE_HIGH: u64 = 2_147_483_584;

impl ContainerLimits {
    /// 8192 pids, a 64 MiB `/dev/shm`, [`NOFILE_HIGH`] open files, [`NPROC_HIGH`] processes,
    /// a 64 MiB `/run`, and no memory limit or CPU ceiling on the container's own cgroup.
    pub const DEFAULT: Self = Self {
        pids: 8192,
        shm_mib: 64,
        nofile: NOFILE_HIGH,
        nproc: NPROC_HIGH,
        run_mib: 64,
        cpu_ceiling_millis: None,
    };

    /// `self` with `nproc` no higher than `ceiling`.
    #[must_use]
    pub const fn within_nproc(self, ceiling: u64) -> Self {
        if self.nproc > ceiling {
            Self {
                nproc: ceiling,
                ..self
            }
        } else {
            self
        }
    }

    /// `self` with `nofile` no higher than `ceiling`.
    #[must_use]
    pub const fn within_nofile(self, ceiling: u64) -> Self {
        if self.nofile > ceiling {
            Self {
                nofile: ceiling,
                ..self
            }
        } else {
            self
        }
    }
}

/// The hard limit of `resource` that `getrlimit` reads (`rustix::process::getrlimit`: this
/// process's own), the most a rootless daemon can give a job. Raising a hard limit takes
/// `CAP_SYS_RESOURCE` in the initial user namespace (`setrlimit(2)`), which a rootless daemon
/// does not have, so a container asking for more fails to start in `crun`'s `setrlimit`.
/// `u64::MAX` when there is no limit.
#[must_use]
pub(crate) fn own_hard_limit(
    getrlimit: fn(rustix::process::Resource) -> rustix::process::Rlimit,
    resource: rustix::process::Resource,
) -> u64 {
    getrlimit(resource).maximum.unwrap_or(u64::MAX)
}

/// How far a job's container is set apart from the host.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Isolation {
    /// Namespaces of its own, the image's root read-only, a user namespace onto the job
    /// user's subordinate range, no capability: every job but a host job.
    #[default]
    Contained,
    /// The host's own namespaces (pid, network, mount, IPC, UTS, cgroup; no user namespace),
    /// the host's `/` as its root, root with every capability, no seccomp filter: a job that
    /// may change the machine. Only its cgroup is its own, `<lease cgroup>/ctr`, so its
    /// resources are accounted and limited in the lease's and the lease's `cgroup.kill` ends
    /// it whole. `crun` runs it as the daemon, which must be root
    /// ([`Oci::lease_user`](crate::oci::Oci::lease_user)).
    Host,
}

/// The container to run for one job.
///
/// This is the per-lease container the host side runs, built for a lease; it is not the
/// job's request, which is [`js_types::JobContainer`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ContainerSpec {
    /// The container's name, unique on the node (the lease's directory is named by it).
    pub name: String,
    /// `<repo>@sha256:<digest>`.
    pub image: String,
    /// `sha256:<hex>`: the image's digest alone.
    pub image_digest: String,
    /// The lease's scratch directory.
    pub dir: PathBuf,
    /// The job's root, when the caller mounted it (an overlay of the job's layers over the
    /// image's tree, with a writable upper layer: [`crate::job_fs`]): the container's root,
    /// writable where its modes let the job write. `None`: the image's tree in the store,
    /// read-only, which `image_digest` names.
    pub mounted_root: Option<PathBuf>,
    /// The lease cgroup, relative to the cgroup mount.
    pub cgroup_parent: String,
    /// Whether the container is a job's own sandbox or shares the host
    /// ([`Isolation::Host`]).
    pub isolation: Isolation,
    /// Where the input root appears inside the container: an absolute path. The
    /// overlay is mounted there, the shared trees and the working directory are under it.
    /// A host mount whose target is the exec root (a copy-on-write mount the caller made)
    /// takes the place of that overlay, which is then not mounted. For a host container,
    /// the host directory the job starts in (no overlay, no input root).
    pub exec_root: String,
    /// The input root on the host: the overlay's read-only lower layer.
    pub input_root: PathBuf,
    /// The overlay's upper layer: everything the job writes under the exec root.
    pub upper: PathBuf,
    /// The overlay's work directory (empty, on the upper layer's filesystem).
    pub overlay_work: PathBuf,
    /// The working directory, relative to the exec root.
    pub working_directory: String,
    /// The program's environment, in order: the container gets these variables only.
    pub env: Vec<(String, String)>,
    /// The program and its arguments.
    pub argv: Vec<String>,
    /// The limits written into the bundle.
    pub limits: ContainerLimits,
    /// Host directories mounted read-only inside the exec root (shared trees).
    pub shared: Vec<SharedMount>,
    /// Host directories bound at absolute places in the container, after the exec root
    /// and the shared trees, in order (a mount below another comes after it): the run's
    /// scratch directory, the job's mounts, the run's files. One whose target is the exec
    /// root is bound first, in the place of the exec root's overlay.
    pub mounts: Vec<HostMount>,
    /// The host's character devices the container is given, each at its own path: the
    /// GPUs a run booked. Empty for a container that is given none, whose bundle then has
    /// no device entry and no device rule.
    pub devices: Vec<DeviceNode>,
    /// Whether the job is given the FUSE device: `/dev/fuse` (character 10:229, mode 0666)
    /// and `CAP_SYS_ADMIN` in all five capability sets, a capability of the container's own
    /// user namespace: power over the container's own namespaces (its mounts, including the
    /// masked and read-only paths, which it can undo), none over the host's. Its seccomp
    /// filter is the pinned profile resolved for `CAP_SYS_ADMIN`, plus `io_uring_setup`,
    /// `io_uring_enter` and `io_uring_register`. The network and `noNewPrivileges` are those
    /// of any contained job.
    /// Not allowed with [`Isolation::Host`]: a host container sees the host's own devices.
    pub fuse: bool,
    /// Whether the job is given the FUSE device alone: `/dev/fuse` (character 10:229, mode
    /// 0666) and its device rule, with no capability and the seccomp filter of any contained
    /// job. The job mounts FUSE from a user and mount namespace it makes itself, as its own
    /// user, over a descriptor it opened on `/dev/fuse` inside that namespace. With
    /// [`ContainerSpec::fuse`] too, the job is given the node once and the capability of that
    /// mode. Not allowed with [`Isolation::Host`].
    pub fuse_device: bool,
    /// The ports of the container's loopback whose listeners, made by the daemon in the
    /// container's network namespace, the init waits for before it starts the program
    /// (`js-init --wait-listen`, for at most [`LISTEN_WAIT_SECS`](crate::oci::LISTEN_WAIT_SECS)):
    /// the job's host ports. Empty for none, and the init does not wait. A host container
    /// ([`Isolation::Host`]) has none.
    pub listen_ports: Vec<u16>,
}

/// A character device of the host, given to a container at the same path, as the host's
/// `stat` of it reads.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceNode {
    /// Where it is on the host and in the container: an absolute, normalized path below
    /// `/dev`.
    pub path: String,
    /// The device's major number.
    pub major: u32,
    /// The device's minor number.
    pub minor: u32,
    /// The uid that owns the node.
    pub uid: u32,
    /// The gid that owns the node.
    pub gid: u32,
    /// The node's permission bits (`st_mode & 0o7777`). The container's node is given at
    /// most `0666` of them.
    pub mode: u32,
}

/// A host directory bound at an absolute place in the container.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostMount {
    /// Where it appears: an absolute, normalized path.
    pub target: String,
    /// The directory on the host.
    pub source: PathBuf,
    /// Whether the job sees it read-only.
    pub read_only: bool,
    /// Whether the mounts below the directory on the host are bound too (`rbind`); a bind
    /// that is not recursive (`bind`) shows only the directory's own file system, so no
    /// mount below it, whatever its flags, reaches the job.
    pub recursive: bool,
    /// Whether no file in it may be run or mapped executable (`noexec`). Every host mount
    /// is `nosuid` and `nodev` whatever this says.
    pub no_exec: bool,
}

/// A host directory mounted read-only inside the exec root.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SharedMount {
    /// Where it appears, from the input root: `/`-separated, no leading slash, never
    /// empty, never containing `:` or `,`. The input root has an empty directory there.
    pub path: String,
    /// The tree on the host. Read-only to the job; it must outlive the job.
    pub source: PathBuf,
}

/// The directories a lease hands between the host process and the job's root.
pub struct Dirs<'a> {
    /// The lease's scratch directory.
    pub lease: &'a Path,
    /// The input root (the overlay's lower layer).
    pub root: &'a Path,
    /// The overlay's upper layer.
    pub upper: &'a Path,
    /// The overlay's work directory.
    pub work: &'a Path,
    /// With the input cache, the daemon's binary: the input root is then given by its
    /// directories alone (the give mode of the host binary), never its files.
    pub helper: Option<&'a Path>,
}

/// How a started container ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Ended {
    /// It ran and exited with this code.
    Exited(i32),
    /// It did not run to an exit: `crun` reported an error (`exited <code>`).
    NotRun(String),
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// Catches `CONTAINER_OWNER` drifting from the id the job runs as: a lease's
    /// directories given to another id than the process's are unwritable to the job.
    #[test]
    fn the_container_owner_is_the_action_id_in_the_setup_namespace() {
        let setup = ACTION_ID + 1;
        assert_eq!(CONTAINER_OWNER, format!("{setup}:{setup}"));
    }

    pub(crate) fn spec() -> ContainerSpec {
        ContainerSpec {
            name: "lease-1-2".to_owned(),
            image: format!("docker.io/library/busybox@sha256:{}", "a".repeat(64)),
            image_digest: format!("sha256:{}", "a".repeat(64)),
            dir: PathBuf::from("/scratch/lease-1-2"),
            mounted_root: None,
            cgroup_parent: "/js.slice/actions/lease-1-2".to_owned(),
            isolation: Isolation::Contained,
            input_root: PathBuf::from("/scratch/lease-1-2/root"),
            upper: PathBuf::from("/scratch/lease-1-2/upper"),
            overlay_work: PathBuf::from("/scratch/lease-1-2/work"),
            exec_root: "/job/root".to_owned(),
            working_directory: "pkg".to_owned(),
            env: vec![("PATH".to_owned(), "/bin".to_owned())],
            argv: vec!["tool".to_owned(), "--flag".to_owned(), "a b".to_owned()],
            limits: ContainerLimits {
                pids: 101,
                shm_mib: 102,
                nofile: 103,
                nproc: 104,
                run_mib: 106,
                cpu_ceiling_millis: None,
            },
            shared: Vec::new(),
            mounts: vec![
                HostMount {
                    target: "/scratch".to_owned(),
                    source: PathBuf::from("/scratch/lease-1-2/job"),
                    read_only: false,
                    recursive: true,
                    no_exec: false,
                },
                HostMount {
                    target: "/tmp".to_owned(),
                    source: PathBuf::from("/scratch/.tmp-lease-1-2/tmp"),
                    read_only: false,
                    recursive: false,
                    no_exec: true,
                },
                HostMount {
                    target: "/var/tmp".to_owned(),
                    source: PathBuf::from("/scratch/.tmp-lease-1-2/var-tmp"),
                    read_only: false,
                    recursive: false,
                    no_exec: true,
                },
                HostMount {
                    target: "/workspace".to_owned(),
                    source: PathBuf::from("/srv/mount-root"),
                    read_only: false,
                    recursive: true,
                    no_exec: false,
                },
                HostMount {
                    target: "/run/js-files".to_owned(),
                    source: PathBuf::from("/run/js-agent/files/1-2"),
                    read_only: true,
                    recursive: true,
                    no_exec: false,
                },
            ],
            devices: Vec::new(),
            fuse: false,
            fuse_device: false,
            listen_ports: Vec::new(),
        }
    }
}
