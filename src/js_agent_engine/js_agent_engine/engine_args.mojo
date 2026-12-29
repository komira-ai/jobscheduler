# =============================================================================
# engine_args.mojo: the arguments of `create`, built without a shell and
# without I/O.
#
# The port of crates/js-agent/src/cli_runtime/args.rs: `limits_to_args` turns a
# job's limits and mounts into flags, `hardening_args` adds what every
# contained job gets, `label_args` the labels, `user_args` the slot's user.
# Every value is one argv entry, so nothing a job names is split, expanded or
# read as an option by anything but the engine's own flag parser; the image
# and the command line come after `--`.
#
# Not ported: `env_args` and `FILES_TARGET` (a `RunSpec` of js_agent_core has
# no environment and no run files), and the environment error of `ArgsError`.
# `scratch_volume_options` writes the JSON text (keys in order) where Rust
# builds a `serde_json::Value`.
# =============================================================================

from js_types import CpuCeiling, TextMap
from json import write_json_string

from js_agent_core.runtime import RunSpec
from js_agent_host.text import split_on

from .engine import Engine
from .logs import log_args
from .settings import Settings

comptime SCRATCH_TARGET: StaticString = "/scratch"
"""Where the run's scratch directory is mounted, read-write, inside the
container."""

comptime DEFAULT_PIDS: UInt64 = 32_768
"""The most processes (tasks, threads included) a job may hold when its limits
name no bound: room for a build on the largest nodes, far below the kernel's
`pid_max` for a fork bomb."""

comptime _NETWORK: StaticString = "none"
comptime _SHARES_LEAST: UInt64 = 2
comptime _SHARES_MOST: UInt64 = 262_144


struct ArgsErrorKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Which value cannot be given to the engine."""

    var _v: Int

    comptime MOUNT_PATH = ArgsErrorKind(0)
    """A mount path that is not safe in a `--mount` list."""
    comptime NESTED_MOUNT = ArgsErrorKind(1)
    """A read-only mount that holds another mount point."""
    comptime MOUNTINFO_UNREADABLE = ArgsErrorKind(2)
    """A read-only mount and no way to see what is mounted below it."""
    comptime LABEL_KEY = ArgsErrorKind(3)
    """A label whose key is empty or holds `=`."""
    comptime ZERO_LIMIT = ArgsErrorKind(4)
    """A CPU, memory or process limit of 0."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct ArgsError(Copyable, Movable, Writable):
    """A value that cannot be given to the engine safely, or a limit it cannot
    honour."""

    var kind: ArgsErrorKind
    """Which value."""
    var message: String
    """The text, Rust's."""

    def __init__(out self, kind: ArgsErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


@fieldwise_init
struct Bind(Copyable, Movable, Equatable):
    """A bind mount of a container: the host path, the path inside, and
    whether it is writable."""

    var host: String
    """The host path."""
    var target: String
    """The path inside."""
    var writable: Bool
    """Whether the job may write it."""

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.target == other.target and self.writable == other.writable


def _has_control(text: String) -> Bool:
    """Whether `text` holds a Unicode control character (`Cc`)."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b < 0x20 or b == 0x7F or (b == 0xC2 and i + 1 < len(bytes) and bytes[i + 1] < 0xA0 and bytes[i + 1] >= 0x80):
            return True
    return False


def _clean(text: String) -> Bool:
    """Whether `text` can be given in a `--mount` list as it is: absolute,
    with no comma, double quote, colon or control character."""
    return (
        text.startswith("/")
        and "," not in text
        and '"' not in text
        and ":" not in text
        and not _has_control(text)
    )


def _mount_path() -> ArgsError:
    return ArgsError(
        ArgsErrorKind.MOUNT_PATH,
        "a mount path must be absolute UTF-8 without a comma, a colon, a quote or a control character",
    )


def _scratch_volume(scratch: String) raises ArgsError -> String:
    """The scratch directory as Docker's `--mount` value: a volume of the
    local driver that binds the directory with `nosuid,nodev` (a bind mount
    of Docker takes neither), anonymous so that `rm --volumes` removes it
    with the container, and `volume-nocopy`. The option list holds commas, so
    that field is in double quotes: the value is read as CSV."""
    if not _clean(scratch):
        raise _mount_path()
    return (
        "type=volume,dst="
        + String(SCRATCH_TARGET)
        + ",volume-driver=local,volume-nocopy,volume-opt=type=none,volume-opt=device="
        + scratch
        + ',"volume-opt=o=bind,nosuid,nodev"'
    )


def _mount_value(
    engine: Engine, host: String, target: String, ro: Bool, recursive: Bool
) raises ArgsError -> String:
    """A bind mount as the value of `--mount`. Podman's takes `nosuid,nodev`
    for a bind; Docker's takes neither."""
    if not _clean(host) or not _clean(target):
        raise _mount_path()
    var access = String()
    if ro and recursive:
        access = ",readonly,bind-recursive=readonly,bind-propagation=rprivate"
    elif ro:
        access = ",readonly"
    var unprivileged = String()
    if engine == Engine.PODMAN:
        unprivileged = ",nosuid,nodev"
    return "type=bind,src=" + host + ",dst=" + target + access + unprivileged


def _cpu_shares(cpu_millis: UInt64) -> UInt64:
    """The `--cpu-shares` of a booking: 1024 a core, held within the range the
    engines take. A share orders CPU between containers that all want it and
    bounds none."""
    var shares = min(cpu_millis, UInt64(1_000_000)) * 1024 // 1000
    return max(_SHARES_LEAST, min(shares, _SHARES_MOST))


def _milli_text(most: UInt64) -> String:
    """`most` thousandths as `<whole>.<three digits>`."""
    var part = String(most % 1000)
    return String(most // 1000) + "." + "0" * (3 - part.byte_length()) + part


def _gpu_args(engine: Engine, indices: List[UInt32]) -> List[String]:
    var out = List[String]()
    if len(indices) == 0:
        return out^
    if engine == Engine.DOCKER:
        var list = String()
        for i in range(len(indices)):
            if i > 0:
                list += ","
            list += String(indices[i])
        out.append("--gpus")
        out.append('"device=' + list + '"')
        return out^
    for index in indices:
        out.append("--device")
        out.append("nvidia.com/gpu=" + String(index))
    return out^


def limits_to_args(
    engine: Engine, spec: RunSpec, recursive_ro: Bool, ceiling: Optional[CpuCeiling]
) raises ArgsError -> List[String]:
    """`--cpu-shares`, `--memory`, `--memory-swap`, `--pids-limit`, the GPU
    flags and `--mount` for the scratch directory and every mount of `spec`.

    The CPU booking is a share; with the operator's `ceiling` the job is also
    held to the booking times it (`--cpus`). `--memory-swap` equals
    `--memory`, `--pids-limit` is always set. GPUs are named by exact index,
    never `all`. With `recursive_ro` a read-only bind also gets
    `bind-recursive=readonly,bind-propagation=rprivate`. Raises
    `ArgsError` for a mount path that is not safe in the list and for a CPU,
    memory or process limit of 0."""
    if spec.cpu_millis == 0 or spec.memory_bytes == 0 or (Bool(spec.pids) and spec.pids.value() == 0):
        raise ArgsError(
            ArgsErrorKind.ZERO_LIMIT,
            "a limit of 0 means no limit to the engine: cpu, memory and pids must be above zero",
        )
    var memory = String(spec.memory_bytes)
    var pids = DEFAULT_PIDS
    if spec.pids:
        pids = spec.pids.value()
    var args: List[String] = [
        "--cpu-shares",
        String(_cpu_shares(spec.cpu_millis)),
        "--memory",
        memory,
        "--memory-swap",
        memory,
        "--pids-limit",
        String(pids),
    ]
    if ceiling:
        var most = ceiling.value().millis_of(spec.cpu_millis)
        if most:
            args.append("--cpus")
            args.append(_milli_text(most.value()))
    args.extend(_gpu_args(engine, spec.gpu_indices))
    args.append("--mount")
    if engine == Engine.DOCKER:
        args.append(_scratch_volume(spec.scratch))
    else:
        args.append(_mount_value(engine, spec.scratch, String(SCRATCH_TARGET), False, recursive_ro))
    for mount in spec.mounts:
        args.append("--mount")
        args.append(_mount_value(engine, mount.host, mount.target, mount.ro, recursive_ro))
    return args^


def binds_of(spec: RunSpec) -> List[Bind]:
    """The bind mounts `spec` asks for, the scratch directory first: what the
    engine must report back for the container after `create`."""
    var out = List[Bind]()
    out.append(Bind(spec.scratch, String(SCRATCH_TARGET), True))
    for mount in spec.mounts:
        out.append(Bind(mount.host, mount.target, not mount.ro))
    return out^


def _unescape(field: String) -> String:
    """`field` of a `/proc/self/mountinfo` line with every `\\NNN` octal
    escape (a space, tab, newline, `#` or backslash in a path) turned back
    into its byte; an escape that is not one byte, and a backslash that
    starts none, stay as written."""
    var bytes = field.as_bytes()
    var out = List[UInt8]()
    var at = 0
    while at < len(bytes):
        var value = -1
        if bytes[at] == 92 and at + 4 <= len(bytes):
            value = 0
            for k in range(1, 4):
                if bytes[at + k] < 48 or bytes[at + k] > 55:
                    value = -1
                    break
                value = value * 8 + Int(bytes[at + k] - 48)
        if value >= 0 and value <= 255:
            out.append(UInt8(value))
            at += 4
        else:
            out.append(bytes[at])
            at += 1
    return String(from_utf8_lossy=Span(out))


def has_submount(mountinfo: String, host: String) -> Bool:
    """Whether a mount point other than `host` itself is below it, in the text
    of a `/proc/self/mountinfo` (the mount point is the fifth field)."""
    var prefix = host
    if not host.endswith("/"):
        prefix += "/"
    for line in split_on(mountinfo, UInt8(10)):
        var fields = split_on(line, UInt8(32))
        if len(fields) > 4:
            var point = _unescape(fields[4])
            if point != host and point.startswith(prefix):
                return True
    return False


def check_submounts(spec: RunSpec, mountinfo: Optional[String]) raises ArgsError:
    """Refuses a read-only mount of `spec` that holds a mount point, for an
    engine that cannot make the mounts below it read-only too. `mountinfo` is
    the agent's `/proc/self/mountinfo`, none when it could not be read: then a
    read-only mount is refused, because the check could not look."""
    var any_ro = False
    for mount in spec.mounts:
        any_ro = any_ro or mount.ro
    if not any_ro:
        return
    if not mountinfo:
        raise ArgsError(
            ArgsErrorKind.MOUNTINFO_UNREADABLE,
            "/proc/self/mountinfo cannot be read, so a read-only mount cannot be checked for mounts below it",
        )
    for mount in spec.mounts:
        if mount.ro and has_submount(mountinfo.value(), mount.host):
            raise ArgsError(
                ArgsErrorKind.NESTED_MOUNT,
                "a read-only mount holds another mount, which this engine would leave writable: use Docker 25 or"
                " later, or mount a directory without mount points",
            )


def scratch_volume_options(scratch: String) -> String:
    """The options of the local driver that make the scratch volume a
    `nosuid,nodev` bind of the directory, as the JSON `volume inspect` must
    print as `.Options` for it (keys in order, no space)."""
    var buf = List[UInt8]()
    buf.extend(String('{"device":').as_bytes())
    write_json_string(buf, scratch)
    buf.extend(String(',"o":"bind,nosuid,nodev","type":"none"}').as_bytes())
    return String(unsafe_from_utf8=Span(buf))


def hardening_args(settings: Settings, engine: Engine, seccomp: String) -> List[String]:
    """What every contained job gets, whatever it asked for: no capability, no
    privilege gain, no network, a read-only root with a `/tmp` that is a
    tmpfs (and on Podman `/var/tmp` and `/run`), no core dumps, a private IPC
    and control group namespace, a `--add-host` for each static host entry,
    the PID namespace named private on Podman, a log of bounded size, the
    pull policy, and `--cgroup-parent` when `--actions-cgroup` is given. The
    user is not here: it is the run's slot's."""
    var size = settings.tmp_size()
    var args: List[String] = [
        "--cap-drop",
        "ALL",
        "--security-opt",
        "no-new-privileges",
        "--security-opt",
        "seccomp=" + seccomp,
        "--network",
        String(_NETWORK),
        "--read-only",
        "--tmpfs",
        "/tmp:rw,noexec,nosuid,nodev,size=" + size,
    ]
    if engine == Engine.PODMAN:
        # Podman's `--read-only` also mounts writable tmpfs at `/var/tmp` and
        # the image's run path, with neither `noexec` nor a size: a mount
        # named here replaces the default one at its destination.
        args.append("--tmpfs")
        args.append("/var/tmp:rw,noexec,nosuid,nodev,size=" + size)
        args.append("--tmpfs")
        args.append("/run:rw,noexec,nosuid,nodev,size=" + size)
    var fixed: List[String] = ["--ulimit", "core=0", "--ipc", "private", "--cgroupns", "private"]
    args.extend(fixed^)
    for entry in settings.add_hosts():
        args.append("--add-host")
        args.append(entry)
    if engine == Engine.PODMAN:
        args.append("--pid")
        args.append("private")
    args.extend(log_args(engine))
    args.append("--pull")
    args.append(String(settings.pull().as_str()))
    var parent = settings.cgroup_parent()
    if parent:
        args.append("--cgroup-parent")
        args.append(parent.value())
    return args^


def user_args(settings: Settings, slot: UInt32) -> List[String]:
    """The user of a run: `--user <uid>:<gid>` of its slot, so two runs held
    at once never share a user."""
    var out = List[String]()
    out.append("--user")
    out.append(settings.slot_user(slot))
    return out^


def label_args(labels: TextMap) raises ArgsError -> List[String]:
    """One `--label key=value` for each label, in key order. Raises
    `ArgsError` for a key that is empty or holds `=`."""
    var out = List[String]()
    var keys = labels.keys()
    var values = labels.values()
    for i in range(len(keys)):
        if keys[i] == "" or "=" in keys[i]:
            raise ArgsError(ArgsErrorKind.LABEL_KEY, "a label key must not be empty or hold '='")
        out.append("--label")
        out.append(keys[i] + "=" + values[i])
    return out^
