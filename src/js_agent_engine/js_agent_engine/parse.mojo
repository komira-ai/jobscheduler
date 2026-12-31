# =============================================================================
# parse.mojo: readers of what `inspect`, `create` and the control group file
# print.
#
# The port of `parse_pid`, `parse_status`, `unified_path`, `created_id`,
# `major_of` and `remap_of` of crates/js-agent/src/cli_runtime/mod.rs. The
# Rust `(u32, u32)` of `remap_of` is a `Remap`.
# =============================================================================

from js_agent_core.runtime import Exit, RunHandle, Status
from js_agent_host.text import rust_lines, rust_trim, split_on, split_whitespace, parse_u64

from .engine import CliError
from .names import is_id


@fieldwise_init
struct PidState(Copyable, Movable):
    """The process id and whether the container has ended."""

    var pid: UInt32
    """The process id the engine reports (`State.Pid`)."""
    var ended: Bool
    """Whether the container is over (exited, stopped, dead or removing)."""


@fieldwise_init
struct Remap(Copyable, Movable):
    """The ids a Docker data root names: `<dir>/<uid>.<gid>`."""

    var uid: UInt32
    """The first host uid of the remap range."""
    var gid: UInt32
    """The first host gid of the remap range."""


def _u32(text: String) -> Optional[UInt32]:
    var n = parse_u64(text)
    if n and n.value() <= UInt64(UInt32.MAX):
        return Optional[UInt32](UInt32(n.value()))
    return None


def _i32(text: String) -> Optional[Int32]:
    """`text` as Rust's `i32::from_str` reads it."""
    if text.startswith("-"):
        var n = parse_u64(String(text[byte=1:]))
        if n and not text.startswith("-+") and n.value() <= UInt64(2147483648):
            return Optional[Int32](Int32(-Int64(n.value())))
        return None
    var n = parse_u64(text)
    if n and n.value() <= UInt64(2147483647):
        return Optional[Int32](Int32(n.value()))
    return None


def parse_pid(text: String) -> Optional[PidState]:
    """The process id and whether the container has ended, from the `inspect`
    of `{{.State.Pid}} {{.State.Status}}`; none when the text is not that.
    `removing` is a container on its way out (no process to look for);
    `initialized`, `stopping` and `paused` still exist."""
    var words = split_whitespace(text)
    if len(words) != 2:
        return None
    var pid = _u32(words[0])
    if not pid:
        return None
    var state = words[1]
    var ended = state == "exited" or state == "stopped" or state == "dead" or state == "removing"
    return Optional[PidState](PidState(pid.value(), ended))


def parse_status(text: String) -> Optional[Status]:
    """The state, exit code and OOM flag `inspect` printed, as a `Status`;
    none when the text is not that or the state is one the agent has no
    meaning for. A `dead` container (the engine failed to remove it) with
    code 0 and no OOM kill is gone, never a success."""
    var words = split_whitespace(text)
    if len(words) != 3:
        return None
    var state = words[0]
    if (
        state == "running"
        or state == "paused"
        or state == "restarting"
        or state == "removing"
        or state == "created"
        or state == "configured"
        or state == "initialized"
        or state == "stopping"
    ):
        return Optional[Status](Status.running())
    if state != "exited" and state != "stopped" and state != "dead":
        return None
    var code = _i32(words[1])
    if not code:
        return None
    var oom = words[2] == "true"
    if state == "dead" and code.value() == 0 and not oom:
        return Optional[Status](Status.gone())
    return Optional[Status](Status.exited(Exit(code.value(), oom)))


def unified_path(text: String) -> Optional[String]:
    """The path of the unified (`0::<path>`) line of a `/proc/<pid>/cgroup`,
    without its leading `/`; none when there is no such line, or its path has
    an empty, `.` or `..` component."""
    for line in rust_lines(text):
        if line.startswith("0::/"):
            var path = String(line[byte=4:])
            for part in split_on(path, UInt8(ord("/"))):
                if part == "" or part == "." or part == "..":
                    return None
            return Optional[String](path^)
    return None


def created_id(printed: String) raises CliError -> RunHandle:
    """The id `create` printed: its last line, trimmed."""
    var lines = rust_lines(printed)
    if len(lines) > 0:
        var last = rust_trim(lines[len(lines) - 1])
        if is_id(last):
            return RunHandle(last^)
    raise CliError.unreadable("create")


def major_of(text: String) -> Optional[UInt32]:
    """The major version in a `--version` text such as `Docker version
    27.3.1, build ..`."""
    var at = text.find("version ").or_else(-1)
    if at < 0:
        return None
    var rest = text.as_bytes()
    var digits = String()
    var i = at + 8
    while i < len(rest) and rest[i] >= 48 and rest[i] <= 57:
        digits += chr(Int(rest[i]))
        i += 1
    return _u32(digits)


def remap_of(root: String) -> Optional[Remap]:
    """The `(uid, gid)` a Docker data root names: `<dir>/<uid>.<gid>`, which
    the daemon makes of its data root when `userns-remap` is on."""
    var parts = split_on(root, UInt8(ord("/")))
    var ids = split_on(parts[len(parts) - 1], UInt8(ord(".")))
    if len(ids) != 2:
        return None
    var uid = _u32(ids[0])
    var gid = _u32(ids[1])
    if uid and gid:
        return Optional[Remap](Remap(uid.value(), gid.value()))
    return None
