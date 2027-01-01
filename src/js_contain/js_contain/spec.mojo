# =============================================================================
# spec.mojo: `config.json` for one job's container: `action_config` (a
# contained job) and `host_config` (a host job) build komira's
# `oci_runtime.Spec` from a `ContainerSpec` and a `Placement`; `config_text`
# writes it as the bytes of the Rust writer; `write_config` puts it in a
# bundle.
#
# The port of `crates/js-contain/src/oci/spec.rs` (`action_config`, the
# mounts, `init_argv`, `environment`, `unified`, `normalized`, `SpecError`)
# and `crates/js-contain/src/oci/host_spec.rs` (`host_config`). The
# capability set, the masked and read-only paths and the seccomp filter are
# hardening.mojo; the device nodes and rules are devices.mojo.
#
# Differences from Rust:
#   - The result is komira's `Spec`, whose `config_json` is the Rust `render`:
#     every object's keys in byte order, each capability set sorted and
#     deduplicated, two-space indent, a newline at the end.
#   - `SpecError` is a kind and the whole text Rust's `Display` writes; the
#     seccomp error keeps Rust's text through `SeccompError`. `Json` is
#     dropped (a typed value always has a JSON form). `IO` is new: the write
#     of `write_config`, as `<path>: <errno name>` (komira's libc names the
#     errno, it does not print the OS's message).
#   - A host container's `config.json` has no `hostname` and no
#     `annotations`: komira writes a key only for a field that is given.
#   - `Placement.ids` is a `DaemonIds` of this package; the subordinate id
#     files are not part of this step.
#   - `write_config` takes the bundle directory and makes it (`create_dir_all`),
#     as `Oci::write_config` does, and writes the file with the process's
#     default mode.
# =============================================================================

from std.os import makedirs

from oci_runtime import (
    Capabilities,
    Capability,
    Device,
    DeviceRule,
    IdMapping,
    Linux,
    Mount,
    NamespaceKind,
    Process,
    Resources,
    Rlimit,
    RlimitKind,
    Root,
    Seccomp,
    Spec,
    StringMap,
    User,
    config_json,
)

from .container import (
    ACTION_ID,
    ContainerLimits,
    ContainerSpec,
    EnvVar,
    HostMount,
    Isolation,
    DaemonIds,
)
from .cpu_ceiling import cpu_max
from .devices import given, nodes, rules
from .hardening import (
    SeccompError,
    fuse_seccomp,
    masked_paths,
    readonly_paths,
    seccomp,
)
from .words import debug_quoted

comptime OCI_VERSION: StaticString = "1.0.0"
"""The OCI version the file declares (what `crun spec` writes)."""

comptime HOSTNAME: StaticString = "localhost"
"""The hostname of every job's container, the same on every node."""

comptime WRITABLE_DIR: StaticString = "rw"
"""The directory of the lease holding the writable directories (`home`)."""

comptime WRITABLE_NAME: StaticString = "home"
"""The directory of the lease, under `WRITABLE_DIR`, bound at `/root`: the
job's writable home."""

comptime WRITABLE_DESTINATION: StaticString = "/root"
"""Where the container sees `WRITABLE_NAME`."""

comptime RUN_TMPFS: StaticString = "/run"
"""The place a job gets a size-limited, `noexec` tmpfs."""

comptime LISTEN_WAIT_SECS: UInt64 = 30
"""How long the init waits for each listener of `listen_ports` (whole
seconds)."""

comptime OVERLAY_OPTIONS: StaticString = "userxattr,metacopy=off,redirect_dir=nofollow,index=off,xino=off"
"""The mount options of the exec-root overlay, pinned: no metacopy, redirects
only recorded and never followed, no index or xino, and `userxattr` because
the overlay is mounted inside a user namespace."""

comptime HOST_INIT_OPTION: StaticString = "--end-descendants"
"""The init option of a host job: it ends what the job left once the job has
ended."""

comptime _I64_MAX: UInt64 = 0x7FFF_FFFF_FFFF_FFFF


struct SpecErrorKind(Equatable, ImplicitlyCopyable, Writable):
    """Why a configuration could not be built."""

    var _v: Int

    comptime PATH = SpecErrorKind(0)
    """`exec_root`, the init's path, a mount target or a device's path is not
    an absolute, normalized path (or the init's or the device's is not inside
    `/dev`)."""
    comptime HOST_MOUNTS = SpecErrorKind(1)
    """A host container was given a mount, a shared tree or a device."""
    comptime HOST_FUSE = SpecErrorKind(2)
    """A host container was asked to be given the FUSE device."""
    comptime SECCOMP = SpecErrorKind(3)
    """The seccomp profile could not be built."""
    comptime IO = SpecErrorKind(4)
    """`config.json` could not be written."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the kind."""
        if self._v == 0:
            writer.write("PATH")
        elif self._v == 1:
            writer.write("HOST_MOUNTS")
        elif self._v == 2:
            writer.write("HOST_FUSE")
        elif self._v == 3:
            writer.write("SECCOMP")
        else:
            writer.write("IO")


struct SpecError(Copyable, Equatable, Movable, Writable):
    """Why a configuration could not be built: `kind` says which rule, and
    `message` is the text Rust's `Display` writes, which this writes."""

    var kind: SpecErrorKind
    """Which failure."""
    var message: String
    """The whole text."""

    def __init__(out self, kind: SpecErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _host_mounts() -> SpecError:
    return SpecError(
        SpecErrorKind.HOST_MOUNTS,
        "a host container is given no mount, shared tree or device",
    )


def _host_fuse() -> SpecError:
    return SpecError(
        SpecErrorKind.HOST_FUSE,
        "a host container is not given the FUSE device: it sees the host's own",
    )


def _from_seccomp(error: SeccompError) -> SpecError:
    return SpecError(SpecErrorKind.SECCOMP, String(error))


def _has_bad_part(rest: String) -> Bool:
    """Whether a `/`-separated `rest` has a part that is empty, `.` or `..`."""
    var bytes = rest.as_bytes()
    var n = len(bytes)
    var start = 0
    for i in range(n + 1):
        if i == n or bytes[i] == 0x2F:
            var length = i - start
            if length == 0:
                return True
            if length == 1 and bytes[start] == 0x2E:
                return True
            if length == 2 and bytes[start] == 0x2E and bytes[start + 1] == 0x2E:
                return True
            start = i + 1
    return False


def normalized(what: String, path: String, under: String) raises SpecError:
    """Checks that `path` starts with `under` and continues with parts that
    are not empty, `.` or `..` (so it is not `under` alone, and has no
    trailing slash): a mount destination or working directory built from it
    cannot leave the place it names. Raises `PATH` with Rust's text."""
    if path.startswith(under):
        var rest = String(path[byte = under.byte_length() :])
        if not _has_bad_part(rest):
            return
    raise SpecError(
        SpecErrorKind.PATH,
        what + " " + debug_quoted(path) + " is not an absolute path without empty, `.` or `..` parts",
    )


@fieldwise_init
struct Placement(Copyable, Movable):
    """Where a lease's container is made and what it sees of the node."""

    var rootfs: String
    """The unpacked image the container's root is (unused for a host
    container, whose root is the host's `/`)."""
    var cgroup: String
    """The lease's cgroup, as the cgroup filesystem names it
    (`/.../lease-<n>`); the container's own cgroup is a child of it."""
    var ids: DaemonIds
    """The daemon user's ids and the subordinate ranges the container maps
    to."""
    var arch: String
    """Go's name for the node's architecture, for the seccomp profile."""
    var init: String
    """The container's first process (`init`), on the node."""
    var init_dest: String
    """Where the container sees the init: an absolute path inside its `/dev`
    (a host container runs it at `init`, its path on the host)."""
    var route_wait_secs: UInt64
    """Whole seconds the init waits for a default route before it starts the
    job; 0 for not waiting."""


def _join(base: String, rest: String) -> String:
    """`base` and `rest` as `Path::join` makes them: one `/` between."""
    if base.endswith("/"):
        return base + rest
    return base + "/" + rest


def _mount(destination: String, kind: String, source: String, var options: List[String]) -> Mount:
    return Mount(destination.copy(), kind.copy(), source.copy(), options^)


def filesystem(destination: String, kind: String, var options: List[String]) -> Mount:
    """A mount of the file system `kind` at `destination`."""
    return _mount(destination, kind, kind, options^)


def bind(source: String, destination: String, var options: List[String]) -> Mount:
    """A bind mount of `source` at `destination`."""
    return _mount(destination, "bind", source, options^)


def _tmp(destination: String, size_mib: UInt64) -> Mount:
    """The job's tmpfs at `destination` (`/run`), of `size_mib`, that holds no
    program (`noexec`), no set-uid file and no device node, and that anyone
    may write to (`mode=1777`)."""
    var options: List[String] = [
        "nosuid",
        "noexec",
        "nodev",
        "mode=1777",
        String("size=", size_mib, "m"),
    ]
    return filesystem(destination, "tmpfs", options^)


def host_bind(host: HostMount) -> Mount:
    """The bind of a host mount: recursive unless it says not, read-only or
    read-write as it says, `nosuid` and `nodev`, and `noexec` when it asks."""
    var kind = String("rbind") if host.recursive else String("bind")
    var access = String("ro") if host.read_only else String("rw")
    var options: List[String] = [kind^, access^, "nosuid", "nodev"]
    if host.no_exec:
        options.append("noexec")
    return bind(host.source, host.target, options^)


def _exec_root_mount(spec: ContainerSpec) -> Optional[Int]:
    """The index of the first host mount whose target is the exec root."""
    for i in range(len(spec.mounts)):
        if spec.mounts[i].target == spec.exec_root:
            return Optional[Int](i)
    return None


def mounts(spec: ContainerSpec, init: String, init_dest: String) -> List[Mount]:
    """The mounts of a job: the standard ones of `crun spec --rootless`, the
    `hosts`, `hostname` and `resolv.conf` files, the exec-root overlay (or the
    host mount at the exec root in its place; a job with a mounted root has no
    overlay), the shared trees read-only inside it, `/run`, the home
    directory, and the host mounts last (each a bind)."""
    var out = List[Mount]()
    var open_options: List[String] = ["rbind", "ro", "nosuid", "noexec", "nodev"]
    out.append(filesystem("/proc", "proc", ["nosuid", "noexec", "nodev"]))
    out.append(filesystem("/dev", "tmpfs", ["nosuid", "strictatime", "mode=755", "size=65536k"]))
    out.append(
        filesystem(
            "/dev/pts",
            "devpts",
            ["nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620"],
        )
    )
    var shm: List[String] = ["nosuid", "noexec", "nodev", "mode=1777", String("size=", spec.limits.shm_mib, "m")]
    out.append(_mount("/dev/shm", "tmpfs", "shm", shm^))
    out.append(filesystem("/dev/mqueue", "mqueue", ["nosuid", "noexec", "nodev"]))
    out.append(filesystem("/sys", "sysfs", ["nosuid", "noexec", "nodev", "ro"]))
    out.append(filesystem("/sys/fs/cgroup", "cgroup", ["nosuid", "noexec", "nodev", "relatime", "ro"]))
    # Into the `/dev` above, a tmpfs made for this container. Executable (no
    # `noexec`): it is the container's first process.
    out.append(bind(init, init_dest, ["rbind", "ro", "nosuid", "nodev"]))
    out.append(bind(_join(spec.dir, "etc/hosts"), "/etc/hosts", open_options.copy()))
    out.append(bind(_join(spec.dir, "etc/hostname"), "/etc/hostname", open_options.copy()))
    out.append(bind(_join(spec.dir, "etc/resolv.conf"), "/etc/resolv.conf", open_options.copy()))
    # A host mount at the exec root takes the overlay's place. A job whose root
    # the caller mounted gets no overlay: an empty one over `exec_root` would
    # hide that root's own files there.
    var at_exec_root = _exec_root_mount(spec)
    if Bool(at_exec_root):
        out.append(host_bind(spec.mounts[at_exec_root.value()]))
    elif not Bool(spec.mounted_root):
        var overlay = String(
            "lowerdir=", spec.input_root,
            ",upperdir=", spec.upper,
            ",workdir=", spec.overlay_work,
            ",", OVERLAY_OPTIONS,
        )
        var overlay_options: List[String] = [overlay^, "nosuid", "nodev"]
        out.append(_mount(spec.exec_root, "overlay", "overlay", overlay_options^))
    # After the overlay, which they are mounted inside: each read-only, with
    # the flags a child user namespace cannot relax.
    for shared in spec.shared:
        var destination = spec.exec_root + "/" + shared.path
        out.append(bind(shared.source, destination, ["rbind", "ro", "nosuid", "nodev"]))
    out.append(_tmp(String(RUN_TMPFS), spec.limits.run_mib))
    var home = _join(_join(spec.dir, String(WRITABLE_DIR)), String(WRITABLE_NAME))
    out.append(bind(home, String(WRITABLE_DESTINATION), ["rbind", "rw", "nosuid", "nodev"]))
    for i in range(len(spec.mounts)):
        if Bool(at_exec_root) and at_exec_root.value() == i:
            continue
        out.append(host_bind(spec.mounts[i]))
    return out^


def init_argv(
    init_dest: String,
    route_wait_secs: UInt64,
    listen: List[UInt16],
    argv: List[String],
) -> List[String]:
    """The container's `process.args`: the init, then `--` and the job's own
    argv. The init runs the job as its child and reaps what the job leaves
    orphaned. Before it starts the job it waits `route_wait_secs` for a
    default route (none when 0), then up to `LISTEN_WAIT_SECS` for each of
    `listen` to be listening (none when empty)."""
    var args: List[String] = [init_dest.copy()]
    if route_wait_secs > 0:
        args.append("--wait-route")
        args.append(String(route_wait_secs))
    if len(listen) > 0:
        var ports = String()
        for i in range(len(listen)):
            if i > 0:
                ports += ","
            ports += String(listen[i])
        args.append("--wait-listen")
        args.append(String(LISTEN_WAIT_SECS))
        args.append(ports^)
    args.append("--")
    for a in argv:
        args.append(a.copy())
    return args^


def _has_env(env: List[EnvVar], name: String) -> Bool:
    for e in env:
        if e.name == name:
            return True
    return False


def environment(env: List[EnvVar]) -> List[String]:
    """The process environment: the command's variables, then `HOSTNAME` and
    `HOME` unless it sets them: `HOSTNAME=localhost` and `HOME=/root`, the
    writable home directory."""
    var out = List[String]()
    for e in env:
        out.append(e.name + "=" + e.value)
    if not _has_env(env, "HOSTNAME"):
        out.append("HOSTNAME=" + String(HOSTNAME))
    if not _has_env(env, "HOME"):
        out.append("HOME=/root")
    return out^


def host_environment(env: List[EnvVar]) -> List[String]:
    """The process environment of a host job: the command's variables, then
    `HOME=/root` unless it sets one. No `HOSTNAME`: the job sees the host's own
    name."""
    var out = List[String]()
    for e in env:
        out.append(e.name + "=" + e.value)
    if not _has_env(env, "HOME"):
        out.append("HOME=/root")
    return out^


def rlimits(limits: ContainerLimits) -> List[Rlimit]:
    """The `process.rlimits` of a job: open files, processes (soft and hard
    the same) and no core dump, in that order."""
    var out = List[Rlimit]()
    out.append(Rlimit(RlimitKind.NOFILE, limits.nofile, limits.nofile))
    out.append(Rlimit(RlimitKind.NPROC, limits.nproc, limits.nproc))
    out.append(Rlimit(RlimitKind.CORE, UInt64(0), UInt64(0)))
    return out^


def unified(limits: ContainerLimits) -> StringMap:
    """The `unified` cgroup files of the container's own cgroup
    (`<lease cgroup>/ctr`): `memory.oom.group` 1, so an out-of-memory kill
    takes the whole container. There is no `memory.max` and no `memory.swap.max`
    (the booking is no limit); `cpu.max` only for an operator's CPU ceiling."""
    var files = StringMap()
    files.set("memory.oom.group", "1")
    if Bool(limits.cpu_ceiling_millis):
        var cpu = cpu_max(limits.cpu_ceiling_millis.value())
        if Bool(cpu):
            files.set("cpu.max", cpu.value())
    return files^


def namespaces() -> List[NamespaceKind]:
    """The namespaces a container gets, each new (the network namespace has
    loopback only)."""
    var out: List[NamespaceKind] = [
        NamespaceKind.PID,
        NamespaceKind.NETWORK,
        NamespaceKind.IPC,
        NamespaceKind.UTS,
        NamespaceKind.USER,
        NamespaceKind.CGROUP,
        NamespaceKind.MOUNT,
    ]
    return out^


def _pids_limit(limits: ContainerLimits) -> Int64:
    """`pids` as the signed limit the kernel file takes, saturating."""
    if limits.pids > _I64_MAX:
        return Int64(0x7FFF_FFFF_FFFF_FFFF)
    return Int64(limits.pids)


def _held_in_all_five(held: List[Capability]) -> Capabilities:
    return Capabilities(held.copy(), held.copy(), held.copy(), held.copy(), held.copy())


def _cwd(spec: ContainerSpec) -> String:
    if spec.working_directory.byte_length() == 0:
        return spec.exec_root.copy()
    return spec.exec_root + "/" + spec.working_directory


def host_capabilities() -> List[Capability]:
    """The capabilities a host job holds, in all five sets: every one the
    vocabulary has (41), in name order."""
    return Capability.every()


def _filter(spec: ContainerSpec, arch: String) raises SpecError -> Seccomp:
    """The seccomp filter of a contained job: the pinned profile resolved for
    no capability, or for `CAP_SYS_ADMIN` and the `io_uring` calls when the
    job is given `fuse`."""
    try:
        if spec.fuse:
            return fuse_seccomp(arch)
        return seccomp(arch, List[String]())
    except e:
        raise _from_seccomp(e)


def action_config(spec: ContainerSpec, placement: Placement) raises SpecError -> Spec:
    """The `config.json` of the container for `spec`.

    A host container (`Isolation.HOST`) is built by `host_config`. Otherwise
    the checks run in this order, the first failure raised: `exec_root`, the
    init's path (inside `/dev`), each mount target, each device path, then the
    seccomp profile for the node's architecture.

    The container runs as uid and gid 1000 of a user namespace that maps
    `0..65536` to the daemon user's subordinate range, in new pid, network,
    ipc, uts, user, cgroup and mount namespaces, with all five capability
    sets empty (`CAP_SYS_ADMIN` alone for a job given `fuse`), no new
    privileges, the three rlimits, the lease cgroup's child `<cgroup>/ctr`
    with `pids.limit` and `memory.oom.group` (and `cpu.max` for an operator's
    ceiling; never `memory.max`), and no device section unless a device is
    given."""
    if spec.isolation == Isolation.HOST:
        return host_config(spec, placement)
    normalized("exec_root", spec.exec_root, "/")
    normalized("init path", placement.init_dest, "/dev/")
    for host in spec.mounts:
        normalized("mount target", host.target, "/")
    for node in spec.devices:
        normalized("device path", node.path, "/dev/")
    var held = List[Capability]()
    if spec.fuse:
        held.append(Capability.SYS_ADMIN)
    var process = Process(
        user=User(ACTION_ID, ACTION_ID),
        args=init_argv(placement.init_dest, placement.route_wait_secs, spec.listen_ports, spec.argv),
        env=environment(spec.env),
        cwd=_cwd(spec),
        capabilities=_held_in_all_five(held),
        rlimits=rlimits(spec.limits),
        no_new_privileges=True,
        oom_score_adj=Optional[Int32](Int32(0)),
    )
    var device_rules: Optional[List[DeviceRule]] = None
    var device_nodes: Optional[List[Device]] = None
    if len(given(spec)) > 0:
        device_rules = Optional[List[DeviceRule]](rules(spec))
        device_nodes = Optional[List[Device]](nodes(spec))
    var section = _filter(spec, placement.arch)
    var linux = Linux(
        namespaces=namespaces(),
        cgroups_path=placement.cgroup + "/ctr",
        masked_paths=masked_paths(),
        readonly_paths=readonly_paths(),
        uid_mappings=Optional[List[IdMapping]](placement.ids.action_uid_map()),
        gid_mappings=Optional[List[IdMapping]](placement.ids.action_gid_map()),
        resources=Optional[Resources](
            Resources(
                devices=device_rules^,
                pids_limit=Optional[Int64](_pids_limit(spec.limits)),
                unified=Optional[StringMap](unified(spec.limits)),
            )
        ),
        devices=device_nodes^,
        seccomp=Optional[Seccomp](section^),
    )
    # A root the caller mounted is the job's to write where its modes allow;
    # the image's tree is shared by every lease of the image, and read-only.
    var root_path = placement.rootfs.copy()
    if Bool(spec.mounted_root):
        root_path = spec.mounted_root.value().copy()
    return Spec(
        oci_version=String(OCI_VERSION),
        root=Root(root_path^, not Bool(spec.mounted_root)),
        process=process^,
        mounts=mounts(spec, placement.init, placement.init_dest),
        linux=linux^,
        hostname=Optional[String](String(HOSTNAME)),
        annotations=Optional[StringMap](StringMap()),
    )


def host_config(spec: ContainerSpec, placement: Placement) raises SpecError -> Spec:
    """The `config.json` of the host container for `spec`: the host's own
    namespaces (none listed), the host's `/` as its root, root with every
    capability, no new-privileges bit, no mount, no mask, no seccomp filter,
    no hostname and no annotations; only its cgroup is its own,
    `<lease cgroup>/ctr`, with the contained job's pids limit, `memory.oom.group`
    and rlimits. The init runs at its path on the host with
    `--end-descendants`, in the exec root.

    Checks, the first failure raised: `exec_root`, the init's path (under `/`,
    `placement.init_dest` is not used), the FUSE device (`HOST_FUSE`), then a
    mount, shared tree or device (`HOST_MOUNTS`)."""
    normalized("exec_root", spec.exec_root, "/")
    normalized("init path", placement.init, "/")
    if spec.fuse or spec.fuse_device:
        raise _host_fuse()
    if len(spec.mounts) > 0 or len(spec.shared) > 0 or len(spec.devices) > 0:
        raise _host_mounts()
    var args: List[String] = [placement.init.copy(), String(HOST_INIT_OPTION), "--"]
    for a in spec.argv:
        args.append(a.copy())
    var process = Process(
        user=User(UInt32(0), UInt32(0)),
        args=args^,
        env=host_environment(spec.env),
        cwd=spec.exec_root.copy(),
        capabilities=_held_in_all_five(host_capabilities()),
        rlimits=rlimits(spec.limits),
        no_new_privileges=False,
        oom_score_adj=Optional[Int32](Int32(0)),
    )
    # Each list written out, empty: a default would be a contained container's
    # namespaces, masked paths and read-only paths, which would mask and
    # remount the host's own `/proc` in a shared mount namespace.
    var linux = Linux(
        namespaces=List[NamespaceKind](),
        cgroups_path=placement.cgroup + "/ctr",
        masked_paths=List[String](),
        readonly_paths=List[String](),
        resources=Optional[Resources](
            Resources(
                pids_limit=Optional[Int64](_pids_limit(spec.limits)),
                unified=Optional[StringMap](unified(spec.limits)),
            )
        ),
    )
    return Spec(
        oci_version=String(OCI_VERSION),
        root=Root(String("/"), False),
        process=process^,
        mounts=List[Mount](),
        linux=linux^,
    )


def config_text(spec: ContainerSpec, placement: Placement) raises SpecError -> String:
    """The bytes of `config.json` for `spec` and `placement`: the same bytes
    for the same input."""
    return config_json(action_config(spec, placement))


def write_config(bundle: String, config: Spec) raises SpecError:
    """Writes `config` as `<bundle>/config.json`, making `bundle` (and its
    parents) first, as `Oci::write_config` does; an existing file is replaced.
    Raises `IO` with `<path>: <reason>`."""
    var path = _join(bundle, "config.json")
    try:
        makedirs(bundle, exist_ok=True)
    except e:
        raise SpecError(SpecErrorKind.IO, bundle + ": " + String(e))
    try:
        with open(path, "w") as f:
            f.write(config_json(config))
    except e:
        raise SpecError(SpecErrorKind.IO, path + ": " + String(e))
