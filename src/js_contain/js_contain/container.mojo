# =============================================================================
# container.mojo: what the caller tells the runtime about one job's container:
# `ContainerSpec`, the `ContainerLimits` it gets, the devices and mounts it is
# given, the directories a lease hands around, and how a container `Ended`.
#
# The port of `crates/js-contain/src/container.rs` (every type and constant),
# and `DaemonIds` with its
# id mappings of `crates/js-contain/src/oci/mod.rs`.
#
# Differences from Rust:
#   - A path is a `String` (a Mojo `String` cannot hold a name that is not
#     UTF-8), an environment entry is an `EnvVar`, and `Option<PathBuf>` is an
#     `Optional[String]`.
#   - `cpu_max` is cpu_ceiling.mojo's.
#   - `ContainerLimits::DEFAULT` is `ContainerLimits()`: every keyword has the
#     default the Rust constant holds.
#   - `own_hard_limit` does not call `getrlimit`: komira's libc has no such
#     call and this package makes no FFI of its own. The caller reads the
#     hard limit and gives it (`None` for unlimited) to `limits_for`, which is
#     the pure half of what `Oci::on_with` does with it.
#   - `Ended` is a tagged value (`Ended.Exited(code)`, `Ended.NotRun(why)`).
#   - `DaemonIds.action_mappings()` is two functions, `action_uid_map()` and
#     `action_gid_map()` (and the same for `setup_mappings()`).
# =============================================================================

from oci_runtime import IdMapping

comptime ACTION_ID: UInt32 = 1000
"""The uid and gid a job runs as inside its container: a fixed unprivileged id,
subordinate id 1000 of the range the user namespace maps."""

comptime CONTAINER_OWNER: StaticString = "1001:1001"
"""The owner, in the setup namespace, of a lease's overlay directories while
its container may run: `ACTION_ID` there, which is `ACTION_ID + 1`."""

comptime DAEMON_OWNER: StaticString = "0:0"
"""The owner, in the same namespace, of the overlay directories once the
container has stopped: the daemon's own user."""

comptime NPROC_HIGH: UInt64 = 4_194_304
"""The `RLIMIT_NPROC` a job is given unless the caller says otherwise: the
kernel's largest pid, so the lease's `pids.max` is the only bound."""

comptime NOFILE_HIGH: UInt64 = 2_147_483_584
"""The `RLIMIT_NOFILE` a job is given unless the caller says otherwise: the
kernel's largest `fs.nr_open` (`i32::MAX` rounded down to a multiple of 64)."""

comptime ACTION_SIZE: UInt32 = 65536
"""How many ids the user namespace of a job maps: the subordinate range."""

comptime U64_MAX: UInt64 = 0xFFFF_FFFF_FFFF_FFFF
"""The largest `UInt64`, the hard limit of a resource that has none."""

struct ContainerLimits(Copyable, Equatable, Movable, Writable):
    """The per-container limits every job's container is created with. Each
    is written into the bundle explicitly, so no default of the runtime
    changes what a job gets. `ContainerLimits()` is the default: 8192 pids, a
    64 MiB `/dev/shm`, `NOFILE_HIGH` open files, `NPROC_HIGH` processes, a
    64 MiB `/run`, and no memory limit or CPU ceiling on the container's own
    cgroup."""

    var pids: UInt64
    """The container's `pids.max`, its tasks (threads included)."""
    var shm_mib: UInt64
    """The size of the container's `/dev/shm` tmpfs, in MiB."""
    var nofile: UInt64
    """`RLIMIT_NOFILE`, soft and hard."""
    var nproc: UInt64
    """`RLIMIT_NPROC`, soft and hard."""
    var run_mib: UInt64
    """The size of the container's `/run` tmpfs, in MiB."""
    var cpu_ceiling_millis: Optional[UInt64]
    """The operator's CPU ceiling of the lease in thousandths of a core,
    written on the container's own cgroup as `cpu.max`; `None`, or `Some(0)`,
    writes none."""

    def __init__(
        out self,
        *,
        pids: UInt64 = 8192,
        shm_mib: UInt64 = 64,
        nofile: UInt64 = NOFILE_HIGH,
        nproc: UInt64 = NPROC_HIGH,
        run_mib: UInt64 = 64,
        var cpu_ceiling_millis: Optional[UInt64] = None,
    ):
        self.pids = pids
        self.shm_mib = shm_mib
        self.nofile = nofile
        self.nproc = nproc
        self.run_mib = run_mib
        self.cpu_ceiling_millis = cpu_ceiling_millis^

    def within_nproc(self, ceiling: UInt64) -> ContainerLimits:
        """`self` with `nproc` no higher than `ceiling`."""
        var out = self.copy()
        if out.nproc > ceiling:
            out.nproc = ceiling
        return out^

    def within_nofile(self, ceiling: UInt64) -> ContainerLimits:
        """`self` with `nofile` no higher than `ceiling`."""
        var out = self.copy()
        if out.nofile > ceiling:
            out.nofile = ceiling
        return out^

    def __eq__(self, other: Self) -> Bool:
        if self.pids != other.pids or self.shm_mib != other.shm_mib:
            return False
        if self.nofile != other.nofile or self.nproc != other.nproc:
            return False
        if self.run_mib != other.run_mib:
            return False
        if Bool(self.cpu_ceiling_millis) != Bool(other.cpu_ceiling_millis):
            return False
        if Bool(self.cpu_ceiling_millis):
            return self.cpu_ceiling_millis.value() == other.cpu_ceiling_millis.value()
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes every limit, `None` ceiling as `none`."""
        writer.write(
            "ContainerLimits(pids=", self.pids,
            ", shm_mib=", self.shm_mib,
            ", nofile=", self.nofile,
            ", nproc=", self.nproc,
            ", run_mib=", self.run_mib,
            ", cpu_ceiling_millis=",
        )
        if Bool(self.cpu_ceiling_millis):
            writer.write(self.cpu_ceiling_millis.value())
        else:
            writer.write("none")
        writer.write(")")


def own_hard_limit(maximum: Optional[UInt64]) -> UInt64:
    """The hard limit of a resource as a number: what `getrlimit` read
    (`None` when the resource has no limit), or `U64_MAX` for none. The most
    a rootless daemon can give a job."""
    if maximum:
        return maximum.value()
    return U64_MAX


def limits_for(
    limits: ContainerLimits,
    nproc_hard: Optional[UInt64],
    nofile_hard: Optional[UInt64],
) -> ContainerLimits:
    """`limits` cut to the daemon's own hard limits (`None` for a resource
    with no limit): the limits of a job as the lease writes its bundle."""
    return limits.within_nproc(own_hard_limit(nproc_hard)).within_nofile(
        own_hard_limit(nofile_hard)
    )


struct Isolation(Equatable, ImplicitlyCopyable, Writable):
    """How far a job's container is set apart from the host:
    `Isolation.CONTAINED` (namespaces of its own, the image's root read-only,
    a user namespace onto the job user's subordinate range, no capability:
    every job but a host job) or `Isolation.HOST` (the host's own namespaces,
    the host's `/` as its root, root with every capability, no seccomp
    filter)."""

    var _v: Int

    comptime CONTAINED = Isolation(0)
    """A job's own sandbox."""
    comptime HOST = Isolation(1)
    """The host's own namespaces."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Contained` or `Host`."""
        if self._v == 1:
            writer.write("Host")
        else:
            writer.write("Contained")


@fieldwise_init
struct EnvVar(Copyable, Equatable, Movable, Writable):
    """One variable of the program's environment."""

    var name: String
    """The variable's name."""
    var value: String
    """The variable's value."""

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name=value`."""
        writer.write(self.name, "=", self.value)


@fieldwise_init
struct DeviceNode(Copyable, Equatable, Movable, Writable):
    """A character device of the host, given to a container at the same path,
    as the host's `stat` of it reads."""

    var path: String
    """Where it is on the host and in the container: an absolute, normalized
    path below `/dev`."""
    var major: UInt32
    """The device's major number."""
    var minor: UInt32
    """The device's minor number."""
    var uid: UInt32
    """The uid that owns the node."""
    var gid: UInt32
    """The gid that owns the node."""
    var mode: UInt32
    """The node's permission bits (`st_mode & 0o7777`). The container's node
    is given at most `0666` of them."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.path == other.path
            and self.major == other.major
            and self.minor == other.minor
            and self.uid == other.uid
            and self.gid == other.gid
            and self.mode == other.mode
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the path and the numbers."""
        writer.write(
            self.path, " ", self.major, ":", self.minor, " ", self.uid, ":",
            self.gid, " mode ", self.mode,
        )


@fieldwise_init
struct HostMount(Copyable, Equatable, Movable, Writable):
    """A host directory bound at an absolute place in the container."""

    var target: String
    """Where it appears: an absolute, normalized path."""
    var source: String
    """The directory on the host."""
    var read_only: Bool
    """Whether the job sees it read-only."""
    var recursive: Bool
    """Whether the mounts below the directory on the host are bound too
    (`rbind`); a bind that is not recursive (`bind`) shows only the
    directory's own file system."""
    var no_exec: Bool
    """Whether no file in it may be run or mapped executable (`noexec`).
    Every host mount is `nosuid` and `nodev` whatever this says."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.target == other.target
            and self.source == other.source
            and self.read_only == other.read_only
            and self.recursive == other.recursive
            and self.no_exec == other.no_exec
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the target, the source and the flags."""
        writer.write(
            self.target, " <- ", self.source,
            " ro=", self.read_only,
            " recursive=", self.recursive,
            " no_exec=", self.no_exec,
        )


@fieldwise_init
struct SharedMount(Copyable, Equatable, Movable, Writable):
    """A host directory mounted read-only inside the exec root."""

    var path: String
    """Where it appears, from the input root: `/`-separated, no leading
    slash, never empty, never containing `:` or `,`. The input root has an
    empty directory there."""
    var source: String
    """The tree on the host. Read-only to the job; it must outlive the job."""

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.source == other.source

    def write_to(self, mut writer: Some[Writer]):
        """Writes the path and the source."""
        writer.write(self.path, " <- ", self.source)


@fieldwise_init
struct Dirs(Copyable, Equatable, Movable, Writable):
    """The directories a lease hands between the host process and the job's
    root."""

    var lease: String
    """The lease's scratch directory."""
    var root: String
    """The input root (the overlay's lower layer)."""
    var upper: String
    """The overlay's upper layer."""
    var work: String
    """The overlay's work directory."""
    var helper: Optional[String]
    """With the input cache, the daemon's binary: the input root is then given
    by its directories alone, never its files."""

    def __eq__(self, other: Self) -> Bool:
        if (
            self.lease != other.lease
            or self.root != other.root
            or self.upper != other.upper
            or self.work != other.work
        ):
            return False
        if Bool(self.helper) != Bool(other.helper):
            return False
        if Bool(self.helper):
            return self.helper.value() == other.helper.value()
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes the four directories and the helper, if any."""
        writer.write(
            "Dirs(lease=", self.lease, ", root=", self.root,
            ", upper=", self.upper, ", work=", self.work,
        )
        if Bool(self.helper):
            writer.write(", helper=", self.helper.value())
        writer.write(")")


struct Ended(Copyable, Equatable, Movable, Writable):
    """How a started container ended: `Ended.Exited(code)`, it ran and exited
    with this code, or `Ended.NotRun(why)`, it did not run to an exit: `crun`
    reported an error (`exited <code>`)."""

    comptime EXITED: UInt8 = 0
    """`kind` of a container that ran and exited."""
    comptime NOT_RUN: UInt8 = 1
    """`kind` of a container `crun` could not run."""

    var kind: UInt8
    """`EXITED` or `NOT_RUN`."""
    var code: Int32
    """The exit code, for `EXITED`."""
    var why: String
    """What `crun` reported, for `NOT_RUN`."""

    def __init__(out self, kind: UInt8, code: Int32, var why: String):
        """Internal: build a value from its raw parts. Use `Exited` or
        `NotRun`."""
        self.kind = kind
        self.code = code
        self.why = why^

    @staticmethod
    def Exited(code: Int32) -> Self:
        """It ran and exited with `code`."""
        return Self(Self.EXITED, code, String())

    @staticmethod
    def NotRun(var why: String) -> Self:
        """It did not run to an exit: `crun` reported `why`."""
        return Self(Self.NOT_RUN, Int32(0), why^)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.EXITED:
            return self.code == other.code
        return self.why == other.why

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Exited(<code>)` or `NotRun(<why>)`."""
        if self.kind == Self.EXITED:
            writer.write("Exited(", self.code, ")")
        else:
            writer.write("NotRun(", self.why, ")")


@fieldwise_init
struct DaemonIds(Copyable, Equatable, Movable, Writable):
    """The daemon user's ids and the subordinate ranges a container maps to."""

    var uid: UInt32
    """The daemon user's uid."""
    var gid: UInt32
    """The daemon user's gid."""
    var sub_uid: UInt32
    """The first uid of the daemon user's subordinate range."""
    var sub_gid: UInt32
    """The first gid of the daemon user's subordinate range."""

    def action_uid_map(self) -> List[IdMapping]:
        """A job's user namespace, uids: container `0..65536` to the daemon
        user's subordinate range."""
        var out = List[IdMapping]()
        out.append(IdMapping(UInt32(0), self.sub_uid, ACTION_SIZE))
        return out^

    def action_gid_map(self) -> List[IdMapping]:
        """A job's user namespace, gids: container `0..65536` to the daemon
        user's subordinate range."""
        var out = List[IdMapping]()
        out.append(IdMapping(UInt32(0), self.sub_gid, ACTION_SIZE))
        return out^

    def setup_uid_map(self) -> List[IdMapping]:
        """The setup namespace, uids: the daemon user as 0, the subordinate
        range from 1."""
        var out = List[IdMapping]()
        out.append(IdMapping(UInt32(0), self.uid, UInt32(1)))
        out.append(IdMapping(UInt32(1), self.sub_uid, ACTION_SIZE))
        return out^

    def setup_gid_map(self) -> List[IdMapping]:
        """The setup namespace, gids: the daemon user's group as 0, the
        subordinate range from 1."""
        var out = List[IdMapping]()
        out.append(IdMapping(UInt32(0), self.gid, UInt32(1)))
        out.append(IdMapping(UInt32(1), self.sub_gid, ACTION_SIZE))
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.uid == other.uid
            and self.gid == other.gid
            and self.sub_uid == other.sub_uid
            and self.sub_gid == other.sub_gid
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the four ids."""
        writer.write(
            "DaemonIds(", self.uid, ", ", self.gid, ", ", self.sub_uid, ", ",
            self.sub_gid, ")",
        )


@fieldwise_init
struct ContainerSpec(Copyable, Movable):
    """The container to run for one job. This is the per-lease container the
    host side runs, built for a lease; it is not the job's request. Nothing is
    checked when it is made: every invariant is checked when the config is
    built (`action_config`, `host_config`)."""

    var name: String
    """The container's name, unique on the node (the lease's directory is
    named by it)."""
    var image: String
    """`<repo>@sha256:<digest>`."""
    var image_digest: String
    """`sha256:<hex>`: the image's digest alone."""
    var dir: String
    """The lease's scratch directory."""
    var mounted_root: Optional[String]
    """The job's root, when the caller mounted it: the container's root,
    writable where its modes let the job write. `None`: the image's tree in
    the store, read-only."""
    var cgroup_parent: String
    """The lease cgroup, relative to the cgroup mount."""
    var isolation: Isolation
    """Whether the container is a job's own sandbox or shares the host."""
    var exec_root: String
    """Where the input root appears inside the container: an absolute path.
    A host mount whose target is the exec root takes the place of the
    overlay. For a host container, the host directory the job starts in."""
    var input_root: String
    """The input root on the host: the overlay's read-only lower layer."""
    var upper: String
    """The overlay's upper layer."""
    var overlay_work: String
    """The overlay's work directory."""
    var working_directory: String
    """The working directory, relative to the exec root (empty: the exec root
    itself)."""
    var env: List[EnvVar]
    """The program's environment, in order: the container gets these
    variables only."""
    var argv: List[String]
    """The program and its arguments."""
    var limits: ContainerLimits
    """The limits written into the bundle."""
    var shared: List[SharedMount]
    """Host directories mounted read-only inside the exec root."""
    var mounts: List[HostMount]
    """Host directories bound at absolute places in the container, after the
    exec root and the shared trees, in order."""
    var devices: List[DeviceNode]
    """The host's character devices the container is given, each at its own
    path. Empty for none, and the bundle then has no device entry and no
    device rule."""
    var fuse: Bool
    """Whether the job is given the FUSE device and `CAP_SYS_ADMIN` in all
    five capability sets, with a seccomp filter resolved for it plus the
    three `io_uring` calls. Not allowed with `Isolation.HOST`."""
    var fuse_device: Bool
    """Whether the job is given the FUSE device alone, with no capability and
    the seccomp filter of any contained job. Not allowed with
    `Isolation.HOST`."""
    var listen_ports: List[UInt16]
    """The ports of the container's loopback whose listeners the init waits
    for before it starts the program. Empty for none. A host container has
    none."""
